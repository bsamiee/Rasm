#pragma once

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreGraphics/CGImage.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

enum __attribute__((flag_enum)) rasm_sls_window_capture_flags : uint32_t {
    rasm_sls_window_capture_flag_none = 0U,
    rasm_sls_window_capture_flag_best_resolution = 1U << 8U,
    rasm_sls_window_capture_flag_ignore_global_clip_shape = 1U << 11U,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] CFArrayRef _Nullable rasm_window_capture_backing_store_copy(int32_t connection, const uint32_t* window_ids, size_t count, enum rasm_sls_window_capture_flags options)
    CF_RETURNS_RETAINED;
[[gnu::nothrow]] void rasm_window_image_caching_flags_set(CGImageRef image, uint32_t flags);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
