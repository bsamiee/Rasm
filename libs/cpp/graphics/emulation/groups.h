#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum emulation_scope : uint32_t { emulation_scope_quadgroup, emulation_scope_simdgroup, emulation_scope_threadgroup } emulation_scope;

typedef enum emulation_dispatch : uint32_t { emulation_dispatch_complete, emulation_dispatch_unavailable, emulation_dispatch_divergent } emulation_dispatch;

typedef struct emulation_lane {
    uint32_t index;
    uint32_t count;
    uint32_t simdgroup;
    uint32_t simdgroups;
    uint32_t lane;
    uint32_t lanes;
} emulation_lane;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] const emulation_lane* _Nullable emulation_lane_current(void);

[[gnu::nothrow, clang::convergent]] uint64_t emulation_lanes_exchange(emulation_scope scope, const void* value, size_t size, void* gathered);

[[gnu::nothrow, clang::convergent]] void emulation_lanes_wait(emulation_scope scope);

[[gnu::nothrow]] void* emulation_group_memory(const void* key, size_t size);

[[noreturn, gnu::nothrow]] void emulation_lane_absent(const char* function, uint32_t lane);

[[gnu::nothrow]] void emulation_rows_dispatch(uint32_t rows, uint32_t layers, uint32_t workers, void (*form)(const void* kernel, uint32_t row, uint32_t layer), const void* kernel);

[[nodiscard, gnu::nothrow]] emulation_dispatch emulation_groups_dispatch(uint64_t groups,
    uint32_t most,
    uint32_t lanes,
    uint32_t workers,
    uint32_t (*counted)(const void* kernel, uint64_t group),
    void (*form)(const void* kernel, uint64_t group, uint32_t index),
    const void* kernel);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
