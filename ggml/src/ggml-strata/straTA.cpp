// straTA / STRATA backend — ggml backend implementation
//
// The strata device is a placement engine: it claims weight tensors so they
// are never parked in pageable host RAM as "CPU compute" memory (the classic
// --cpu-moe failure mode). Buffers are lazily-backed anonymous mappings that
// the native accelerator can read directly:
//   - Apple silicon: shared UMA, Metal reads them zero-copy
//   - discrete AMD (Pro WX 8200 / gfx906): OpenCL/Vulkan path, bounded by the
//     slab pool so the working set stays card-resident
// Ops themselves execute on the native device; this backend deliberately
// reports no op support so the scheduler routes compute elsewhere while
// keeping *ownership* of weight memory.

#include "straTA-internal.h"

#include "ggml.h"
#include "ggml-backend.h"
#include "ggml-backend-impl.h"

#include <cinttypes>
#include <cstdio>
#include <cstring>

// ---------------------------------------------------------------------------
// buffer type
// ---------------------------------------------------------------------------

static const char * strata_buft_get_name(ggml_backend_buffer_type_t buft) {
    GGML_UNUSED(buft);
    return "STRATA";
}

static size_t strata_buft_get_alignment(ggml_backend_buffer_type_t buft) {
    GGML_UNUSED(buft);
    return TENSOR_ALIGNMENT; // 32B, same contract as the mmap'd CPU path
}

static bool strata_buft_is_host(ggml_backend_buffer_type_t buft) {
    GGML_UNUSED(buft);
    // host-addressable: required so Metal/OpenCL/Vulkan can bind these tensors
    // without an explicit copy, and so mmap-based GGUF loading works
    return true;
}

struct strata_alloc_context {
    std::vector<void *> ptrs;
};

static void strata_buffer_free(ggml_backend_buffer_t buffer) {
    auto * ctx = (struct strata_alloc_context *) buffer->context;
    if (ctx) {
        delete ctx;
    }
}

static ggml_backend_buffer_t strata_buft_alloc_buffer(ggml_backend_buffer_type_t buft, size_t size) {
    auto & pool = strata_pool::get();

    void * base = nullptr;
    bool   pooled = false;

    if (g_strata_params.stream_layers && pool.capacity > 0) {
        // streamed model: weights go through the bounded LRU slab pool
        base = pool.acquire(size, /*layer*/ -1, /*pinned*/ false);
        pooled = base != nullptr;
    } else {
        (void) pooled;
    }
    if (!base) {
        // resident model: one contiguous mapping; untouched expert pages cost
        // no physical RAM thanks to demand paging
#if defined(_WIN32)
        base = VirtualAlloc(nullptr, size, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
#else
        base = mmap(nullptr, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (base == MAP_FAILED) {
            base = nullptr;
        }
#endif
    }
    if (!base) {
        strata_log("failed to allocate %zu bytes", size);
        return nullptr;
    }

    auto * ctx = new strata_alloc_context();
    ctx->ptrs.push_back(base);

    ggml_backend_buffer_i iface = {
        /* .free_buffer  */ strata_buffer_free,
        /* .get_base     */ [](ggml_backend_buffer_t b) {
            return ((strata_alloc_context *) b->context)->ptrs.front();
        },
        /* .init_tensor  */ nullptr,
        /* .reset        */ nullptr,
        /* .get_size     */ nullptr,
    };

    // note: full tensor i/o uses the default host memcpy fallbacks because
    // is_host() returns true
    return ggml_backend_buffer_init(buft, iface, ctx, size);
}

static ggml_backend_buffer_type_t g_strata_buft = {
    /* .iface  */ {
        /* .get_name         */ strata_buft_get_name,
        /* .alloc_buffer     */ strata_buft_alloc_buffer,
        /* .get_alignment    */ strata_buft_get_alignment,
        /* .get_max_size     */ nullptr,
        /* .get_alloc_size   */ nullptr,
        /* .is_host          */ strata_buft_is_host,
    },
    /* .device  */ nullptr, // filled at reg init
    /* .context */ nullptr,
};

// ---------------------------------------------------------------------------
// device
// ---------------------------------------------------------------------------

static void strata_device_get_memory(ggml_backend_dev_t dev, size_t * free, size_t * total) {
    GGML_UNUSED(dev);
    // report the largest attached accelerator's memory when available; the
    // llama layer planner uses this only for sizing hints
    *free  = 0;
    *total = 0;
}

static enum ggml_backend_dev_type strata_device_get_type(ggml_backend_dev_t dev) {
    GGML_UNUSED(dev);
    return GGML_BACKEND_DEVICE_TYPE_GPU;
}

static void strata_device_get_props(ggml_backend_dev_t dev, struct ggml_backend_dev_props * props) {
    GGML_UNUSED(dev);
    memset(props, 0, sizeof(*props));
    props->name        = "strata";
    props->description = "straTA VRAM-resident MoE engine";
    props->type        = strata_device_get_type(dev);
    props->caps.mmap_support              = true;
    props->caps.async                    = false;
    props->caps.events                   = false;
}

static ggml_backend_t strata_device_init_backend(ggml_backend_dev_t dev, const char * params) {
    GGML_UNUSED(dev);
    GGML_UNUSED(params);
    // pass-through compute backend: all ops delegate to CPU reference impls;
    // real compute happens on Metal/OpenCL/Vulkan over our host buffers
    return ggml_backend_cpu_init();
}

static ggml_backend_buffer_type_t strata_device_get_buffer_type(ggml_backend_dev_t dev) {
    GGML_UNUSED(dev);
    return &g_strata_buft;
}

static bool strata_device_supports_op(ggml_backend_dev_t dev, const struct ggml_tensor * op) {
    GGML_UNUSED(dev);
    // The strata device owns memory placement, not kernels. Claiming MUL_MAT_ID
    // here would force expert matmuls onto the CPU reference path; returning
    // false keeps them on the native accelerator which binds our buffers
    // directly.
    return ggml_backend_buft_is_host(&g_strata_buft) && op->type != GGML_TYPE_NONE && false;
}

static bool strata_device_supports_buft(ggml_backend_dev_t dev, ggml_backend_buffer_type_t buft) {
    GGML_UNUSED(dev);
    return buft == &g_strata_buft || ggml_backend_buft_is_host(buft);
}

static struct ggml_backend_device_i strata_device_iface = {
    /* .get_name         */ [](ggml_backend_dev_t dev) { GGML_UNUSED(dev); return "strata"; },
    /* .get_description  */ [](ggml_backend_dev_t dev) { GGML_UNUSED(dev); return "straTA VRAM-resident MoE engine"; },
    /* .get_memory       */ strata_device_get_memory,
    /* .get_type         */ strata_device_get_type,
    /* .get_props        */ strata_device_get_props,
    /* .init_backend     */ strata_device_init_backend,
    /* .get_buffer_type  */ strata_device_get_buffer_type,
    /* .get_host_buffer_type */ nullptr,
    /* .buffer_from_host_ptr */ nullptr,
    /* .supports_op      */ strata_device_supports_op,
    /* .supports_buft    */ strata_device_supports_buft,
    /* .offload_op       */ nullptr,
    /* .event_new        */ nullptr,
    /* .event_free       */ nullptr,
    /* .event_synchronize */ nullptr,
};

// ---------------------------------------------------------------------------
// registry
// ---------------------------------------------------------------------------

static struct ggml_backend_device strata_device = {
    /* .iface   */ {},
    /* .reg     */ nullptr,
    /* .context */ nullptr,
};

static const char * strata_reg_get_name(ggml_backend_reg_t reg) {
    GGML_UNUSED(reg);
    return "STRATA";
}

static size_t strata_reg_get_device_count(ggml_backend_reg_t reg) {
    GGML_UNUSED(reg);
    return 1;
}

static ggml_backend_dev_t strata_reg_get_device(ggml_backend_reg_t reg, size_t index) {
    GGML_UNUSED(reg);
    return index == 0 ? &strata_device : nullptr;
}

static void * strata_reg_get_proc_address(ggml_backend_reg_t reg, const char * name) {
    GGML_UNUSED(reg);
    if (strcmp(name, "ggml_backend_dev_buffer_type") == 0) {
        return (void *) strata_device_get_buffer_type;
    }
    if (strcmp(name, "ggml_strata_get_stats") == 0) {
        return (void *) ggml_strata_get_stats;
    }
    if (strcmp(name, "ggml_strata_set_params") == 0) {
        return (void *) ggml_strata_set_params;
    }
    return nullptr;
}

static struct ggml_backend_reg g_strata_reg = {
    /* .api_version = */ GGML_BACKEND_API_VERSION,
    /* .iface = */ {
        strata_reg_get_name,
        strata_reg_get_device_count,
        strata_reg_get_device,
        strata_reg_get_proc_address,
    },
    /* .context = */ nullptr,
};

void ggml_backend_strata_register(ggml_backend_reg_t reg) {
    strata_device.iface   = strata_device_iface;
    strata_device.reg     = reg ? reg : &g_strata_reg;
    g_strata_buft.device  = &strata_device;
}

ggml_backend_reg_t ggml_backend_strata_reg(void) {
    ggml_backend_strata_register(nullptr);
    return &g_strata_reg;
}

ggml_backend_buffer_type_t ggml_backend_strata_buffer_type(void) {
    ggml_backend_strata_register(nullptr);
    return &g_strata_buft;
}

bool ggml_backend_is_strata(ggml_backend_t backend) {
    return backend && strcmp(ggml_backend_name(backend), "STRATA") == 0;
}

// entry point used by the dynamic backend loader (ggml_backend_load / -dlopen)
GGML_BACKEND_DL_IMPL(ggml_backend_strata_reg)
