#pragma once

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_print_tile_draw(const void* print_info, const void* _Nullable attributes, rasm_rhino_region tile, rasm_rhino_rows pixels);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
