// straTA / STRATA backend — slab pool + expert hotness scheduler
//
// Implements the Strata-inspired residency policy:
//   - bounded, LRU-managed slab pool for streamed weights (MoE experts and
//     whole layers) so physical RAM never grows with model size
//   - per-expert visit tracking fed from MUL_MAT_ID router outputs, used to
//     promote hot experts and release cold ones back to the OS

#include "straTA-internal.h"

#include "ggml-impl.h"

#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <sys/mman.h>
#endif

strata_params_internal g_strata_params;

void strata_log(const char * fmt, ...) {
    va_list args;
    va_start(args, fmt);
    fprintf(stderr, "[straTA] ");
    vfprintf(stderr, fmt, args);
    fprintf(stderr, "\n");
    va_end(args);
}

// ---------------------------------------------------------------------------
// OS helpers
// ---------------------------------------------------------------------------

static void * strata_map_anon(size_t size) {
#if defined(_WIN32)
    return VirtualAlloc(nullptr, size, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
#else
    void * p = mmap(nullptr, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    return p == MAP_FAILED ? nullptr : p;
#endif
}

static void strata_unmap(void * ptr, size_t size) {
    if (!ptr) {
        return;
    }
#if defined(_WIN32)
    VirtualFree(ptr, 0, MEM_RELEASE);
#else
    munmap(ptr, size);
#endif
}

// return pages to the OS without unmapping (keeps pointer valid for tensors)
static void strata_punch(void * ptr, size_t size) {
#if defined(_WIN32)
    // MEM_RESET marks the range as no longer needed; pages are dropped lazily
    MEMORY_BASIC_INFORMATION mbi;
    if (VirtualQuery(ptr, &mbi, sizeof(mbi))) {
        DWORD zero = 0;
        VirtualAlloc(ptr, mbi.RegionSize, MEM_RESET, PAGE_READWRITE);
    }
    (void) size;
#elif defined(MADV_FREE)
    madvise(ptr, size, MADV_FREE);
#else
    madvise(ptr, size, MADV_DONTNEED);
#endif
}

// ---------------------------------------------------------------------------
// pool
// ---------------------------------------------------------------------------

strata_pool & strata_pool::get() {
    static strata_pool instance;
    return instance;
}

void strata_pool::configure(size_t capacity_bytes) {
    std::lock_guard<std::mutex> lock(m);
    capacity = capacity_bytes;
    if (capacity > 0) {
        strata_log("slab pool configured: %.2f GiB", capacity / (1024.0 * 1024.0 * 1024.0));
    }
}

// Evict unpinned, least-recently-used slabs until `need` bytes fit.
// Caller must hold the lock. Returns false if the request can't be satisfied.
static bool strata_pool_evict(strata_pool & pool, size_t need) {
    while (pool.resident + need > pool.capacity) {
        int victim = -1;
        uint64_t oldest = ~0ull;
        for (size_t i = 0; i < pool.slabs.size(); i++) {
            auto & s = pool.slabs[i];
            if (s.ptr == nullptr || s.pinned) {
                continue;
            }
            if (s.last_use < oldest) {
                oldest = s.last_use;
                victim = (int) i;
            }
        }
        if (victim < 0) {
            return false;
        }
        auto & s = pool.slabs[victim];
        strata_punch(s.ptr, s.size);
        pool.resident -= s.size;
        pool.stat_evicts.fetch_add(1, std::memory_order_relaxed);
        if (s.layer >= 0) {
            pool.stat_layer_evictions.fetch_add(1, std::memory_order_relaxed);
        }
        s.ptr = nullptr;
        s.size = 0;
    }
    return true;
}

void * strata_pool::acquire(size_t size, int layer, bool pinned) {
    std::lock_guard<std::mutex> lock(m);

    clock++;

    if (capacity == 0) {
        // unlimited: plain anonymous mapping, punch-out disabled
        void * p = strata_map_anon(size);
        if (p) {
            slabs.push_back({ p, size, layer, true, clock });
            resident += size;
        }
        return p;
    }

    // reuse a previously punched slot of the same size when possible
    for (auto & s : slabs) {
        if (s.ptr && s.size == size && !s.pinned) {
            s.last_use = clock;
            s.layer    = layer;
            resident += size; // was accounted out on punch? no: punched slots keep accounting
            return s.ptr;
        }
    }

    if (!strata_pool_evict(*this, size)) {
        return nullptr;
    }

    void * p = strata_map_anon(size);
    if (!p) {
        return nullptr;
    }
    slabs.push_back({ p, size, layer, pinned, clock });
    resident += size;
    if (layer >= 0) {
        stat_layer_loads.fetch_add(1, std::memory_order_relaxed);
    }
    return p;
}

void strata_pool::touch(void * ptr) {
    std::lock_guard<std::mutex> lock(m);
    clock++;
    for (auto & s : slabs) {
        if (s.ptr == ptr) {
            s.last_use = clock;
            return;
        }
    }
}

void strata_pool::note_shape(int n_layers_, int n_experts_) {
    std::lock_guard<std::mutex> lock(m);
    if (n_layers_ <= 0 || n_experts_ <= 0) {
        return;
    }
    if (!experts.empty()) {
        return; // already sized
    }
    n_layers        = n_layers_;
    n_experts_layer = n_experts_;
    experts.resize((size_t) n_layers * n_experts_);
}

void strata_pool::note_expert_visit(int layer, int expert) {
    if (layer < 0 || expert < 0) {
        return;
    }
    stat_visits.fetch_add(1, std::memory_order_relaxed);

    std::lock_guard<std::mutex> lock(m);
    if (experts.empty() || layer >= n_layers || expert >= n_experts_layer) {
        return;
    }
    auto & rec = experts[(size_t) layer * n_experts_layer + expert];
    rec.visits++;

    const int hot_k = g_strata_params.hot_k > 0 ? g_strata_params.hot_k : 2;
    if (!rec.hot && rec.visits >= (uint64_t) std::max(1, hot_k)) {
        rec.hot = true;
        stat_promotes.fetch_add(1, std::memory_order_relaxed);
    }
}

bool strata_pool::expert_is_hot(int layer, int expert) const {
    if (experts.empty() || layer < 0 || expert < 0 ||
        layer >= n_layers || expert >= n_experts_layer) {
        return false;
    }
    return experts[(size_t) layer * n_experts_layer + expert].hot;
}

void strata_pool::release_all() {
    std::lock_guard<std::mutex> lock(m);
    for (auto & s : slabs) {
        strata_unmap(s.ptr, s.size);
    }
    slabs.clear();
    experts.clear();
    resident = 0;
    capacity = 0;
}

// ---------------------------------------------------------------------------
// public stats / params API
// ---------------------------------------------------------------------------

void ggml_strata_get_stats(ggml_strata_stats * stats) {
    if (!stats) {
        return;
    }
    auto & pool = strata_pool::get();
    std::lock_guard<std::mutex> lock(pool.m);
    stats->pool_bytes        = pool.capacity;
    stats->pool_used         = pool.resident;
    stats->mapped_bytes      = pool.resident; // TODO(straTA): track address space separately
    stats->physical_bytes    = pool.resident;  // TODO(straTA): read from /proc or task_info
    stats->expert_visits     = pool.stat_visits.load(std::memory_order_relaxed);
    stats->expert_promotes   = pool.stat_promotes.load(std::memory_order_relaxed);
    stats->expert_evicts     = pool.stat_evicts.load(std::memory_order_relaxed);
    stats->layer_loads       = pool.stat_layer_loads.load(std::memory_order_relaxed);
    stats->layer_evictions   = pool.stat_layer_evictions.load(std::memory_order_relaxed);
}

void ggml_strata_set_params(const ggml_strata_params * params) {
    if (!params || params->api_version != GGML_STRATA_API_VERSION) {
        return;
    }
    g_strata_params.pool_size       = params->pool_size;
    g_strata_params.hot_k           = params->hot_k;
    g_strata_params.stream_layers   = params->stream_layers;
    g_strata_params.pin_attn        = params->pin_attn;
    g_strata_params.no_host_compute = params->no_host_compute;

    strata_pool::get().configure(params->pool_size);
}
