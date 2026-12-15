#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/interactive/lists/pools.h"
#include "rhino/interactive/lists/styles.h"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_list_add(rasm_rhino_session* session, const rasm_rhino_display_list* list, rasm_rhino_display_callbacks callbacks, rasm_rhino_handle* handle);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_list_define(rasm_rhino_session* session, rasm_rhino_handle handle, const rasm_rhino_display_list* list);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_list_values_set(
    rasm_rhino_session* session, rasm_rhino_handle handle, uint32_t first, const double* _Nullable values, size_t count, rasm_rhino_transition transition);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_list_bounds_read(rasm_rhino_session* session, rasm_rhino_handle handle, rasm_rhino_bounding_box* bounds);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_list_draw(rasm_rhino_session* session, rasm_rhino_handle handle, void* pipeline);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_list_drag(rasm_rhino_session* session, rasm_rhino_handle handle, uint32_t document);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
