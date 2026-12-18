// straTA / STRATA backend — internal header

#pragma once

#include "ggml-strata.h"
#include "ggml-backend-impl.h"

#include <atomic>
#include <mutex>
#include <string>
#include <vector>
#include <unordered_map>

// ---------------------------------------------------------------------------
// tuning parameters (set via llama params / env)
// ---------------------------------------------------------------------------

struct strata_params_internal {
    size_t pool_size       = 0;  // 0 = auto (fraction of free memory)
    int    hot_k           = 0;  // 0 = auto (2 * experts used per token)
    bool   stream_layers   = true;
    bool   pin_attn        = true;
    bool   no_host_compute = true;
};

extern strata_params_internal g_strata_params;

// ---------------------------------------------------------------------------
// slab pool: bounded, LRU-managed residency for streamed weights
// ---------------------------------------------------------------------------

struct strata_slab {
    void *   ptr        = nullptr;
    size_t   size       = 0;
    int      layer      = -1;    // transformer layer this slab belongs to (-1 = other)
    bool     pinned     = false; // never evicted
    uint64_t last_use   = 0;     // logical clock for LRU
};

struct strata_expert_record {
    uint64_t visits = 0;
    bool     hot    = false;
};

struct strata_pool {
    std::mutex m;

    size_t   capacity = 0;   // bytes
    size_t   resident = 0;   // bytes currently backed
    uint64_t clock    = 0;

    std::vector<strata_slab> slabs;

    // expert hotness tracking, flattened [layer * n_experts + expert]
    int n_layers        = 0;
    int n_experts_layer = 0;
    std::vector<strata_expert_record> experts;

    std::atomic<uint64_t> stat_visits{0};
    std::atomic<uint64_t> stat_promotes{0};
    std::atomic<uint64_t> stat_evicts{0};
    std::atomic<uint64_t> stat_layer_loads{0};
    std::atomic<uint64_t> stat_layer_evictions{0};

    static strata_pool & get();

    void configure(size_t capacity_bytes);
    void * acquire(size_t size, int layer, bool pinned);
    void   touch(void * ptr);
    void   note_shape(int n_layers_, int n_experts_);
    void   note_expert_visit(int layer, int expert);
    bool   expert_is_hot(int layer, int expert) const;
    void   release_all();
};

// ---------------------------------------------------------------------------
// buffer context
// ---------------------------------------------------------------------------

struct strata_buffer_context {
    std::vector<void *> allocs; // one per tensor in the buffer
};

GGML_ATTRIBUTE_FORMAT(1, 2)
void strata_log(const char * fmt, ...);
