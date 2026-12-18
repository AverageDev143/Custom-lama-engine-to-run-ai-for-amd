// straTA / STRATA backend — public API
//
// Strata-inspired weight placement engine for llama.cpp: keeps all model
// weights resident on the accelerator path (never in pageable host RAM used
// as compute memory), and streams MoE experts / whole layers through a bounded
// slab pool when the model exceeds VRAM.
//
// Targets: Apple-silicon Macs (Metal, shared UMA) and AMD RDNA cards such as
// the Pro WX 8200 (gfx906, no usable ROCm on Windows -> OpenCL/Vulkan paths).

#pragma once

#include "ggml-backend.h"

#ifdef  __cplusplus
extern "C" {
#endif

#define GGML_STRATA_API_VERSION 1

// default slab pool ceiling (fraction of device free memory)
#define GGML_STRATA_POOL_FRACTION_DEFAULT 0.75

// tuning parameters for the straTA scheduler; zero-init == defaults
typedef struct ggml_strata_params {
    int   api_version;      // set to GGML_STRATA_API_VERSION
    size_t pool_size;       // slab pool ceiling in bytes (0 = auto)
    int    hot_k;           // experts kept hot per MoE layer (0 = auto)
    bool   stream_layers;   // whole-layer LRU streaming (default true)
    bool   pin_attn;        // never evict attention/shared tensors (default true)
    bool   no_host_compute; // assert if a weight would be placed on CPU (default true)
} ggml_strata_params;

// register the strata backend into an explicit registry (used by tests);
// normally registration happens via ggml_backend_registry at load time
GGML_API void ggml_backend_strata_register(ggml_backend_reg_t reg);

// runtime statistics of the active strata context
typedef struct ggml_strata_stats {
    size_t pool_bytes;        // slab pool capacity
    size_t pool_used;         // bytes currently resident in the pool
    size_t mapped_bytes;      // address space backed by mmap'd GGUF data
    size_t physical_bytes;    // estimated physical RAM backing mapped tensors
    uint64_t expert_visits;   // MUL_MAT_ID expert invocations seen
    uint64_t expert_promotes; // experts promoted into the hot slab
    uint64_t expert_evicts;   // cold experts released back to the OS
    uint64_t layer_loads;     // streamed layer loads from file
    uint64_t layer_evictions; // streamed layer evictions
} ggml_strata_stats;

GGML_API ggml_backend_t                ggml_backend_strata_init(const char * params);
GGML_API ggml_backend_buffer_type_t    ggml_backend_strata_buffer_type(void);
GGML_API ggml_backend_reg_t            ggml_backend_strata_reg(void);
GGML_API bool                          ggml_backend_is_strata(ggml_backend_t backend);
GGML_API void                          ggml_strata_get_stats(ggml_strata_stats * stats);
GGML_API void                          ggml_strata_set_params(const ggml_strata_params * params);

#ifdef  __cplusplus
}
#endif
