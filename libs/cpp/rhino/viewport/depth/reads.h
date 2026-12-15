#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_depth_read(
    void* pipeline, int32_t frame_height, rasm_rhino_region region, float* pixels, size_t count, float* _Nullable nearest, float* _Nullable farthest);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
