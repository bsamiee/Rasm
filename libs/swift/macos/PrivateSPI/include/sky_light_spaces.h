#pragma once

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_sls_unmanaged_space {
    uint64_t space_id;
    int32_t connection;
    uint32_t flags;
} rasm_sls_unmanaged_space;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] bool rasm_sls_spaces_available_check();
[[gnu::nothrow]] int32_t rasm_sls_unmanaged_space_create(int32_t connection, uint32_t options, int32_t level, rasm_sls_unmanaged_space* out_space);
[[gnu::nothrow]] void rasm_sls_unmanaged_space_destroy(rasm_sls_unmanaged_space space);
[[gnu::nothrow]] int32_t rasm_sls_space_destroy(int32_t connection, uint64_t space_id);
[[gnu::nothrow]] bool rasm_sls_space_windows_add_and_remove(int32_t connection, uint64_t space_id, const uint32_t* window_ids, size_t count, uint32_t options);
[[gnu::nothrow]] bool rasm_sls_space_windows_move(int32_t connection, const uint32_t* window_ids, size_t count, uint64_t space_id);
[[gnu::nothrow]] bool rasm_sls_space_windows_remove(int32_t connection, const uint32_t* window_ids, size_t count, const uint64_t* space_ids, size_t space_count);
[[gnu::nothrow]] bool rasm_sls_managed_display_space_set(int32_t connection, CFStringRef display_uuid, uint64_t space_id);
[[gnu::nothrow]] bool rasm_sls_spaces_visibility_set(int32_t connection, const uint64_t* space_ids, size_t count, bool visible);
[[gnu::nothrow]] CFArrayRef _Nullable rasm_sls_window_spaces_copy(int32_t connection, const uint32_t* window_ids, size_t count, uint32_t options) CF_RETURNS_RETAINED;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
