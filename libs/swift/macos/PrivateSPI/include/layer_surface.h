#pragma once

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreGraphics/CGColor.h>
#include <CoreGraphics/CGColorSpace.h>
#include <stdint.h>

#include "sky_light_connection.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct rasm_ca_context rasm_ca_context;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAYERS]

[[gnu::nothrow]] bool rasm_layer_rim_available_check();
[[gnu::nothrow]] bool rasm_layer_rim_set(CFTypeRef layer, rasm_corner_radii radii, CGColorRef _Nullable rim_color, double rim_width, float rim_opacity, bool soft_rim);
[[gnu::nothrow]] bool rasm_ca_sdf_layer_available_check();

// --- [CONTEXTS]

[[gnu::nothrow]] bool rasm_ca_context_available_check();
[[gnu::nothrow]] rasm_ca_context* _Nullable rasm_ca_context_create(int32_t connection, CFDictionaryRef _Nullable options);
[[gnu::nothrow]] void rasm_ca_context_retain(rasm_ca_context* context);
[[gnu::nothrow]] void rasm_ca_context_release(rasm_ca_context* context);
[[gnu::nothrow]] bool rasm_ca_context_layer_set(rasm_ca_context* context, CFTypeRef _Nullable layer);
[[gnu::nothrow]] bool rasm_ca_context_color_space_set(rasm_ca_context* context, CGColorSpaceRef _Nullable color_space);
[[gnu::nothrow]] void rasm_ca_context_invalidate(rasm_ca_context* context);
[[gnu::nothrow]] int32_t rasm_sls_window_layer_context_set(int32_t connection, uint32_t window_id, rasm_ca_context* context);
[[gnu::nothrow]] int32_t rasm_sls_window_capture_ignore_set(int32_t connection, uint32_t window_id, bool ignore);

// --- [GLASS]

[[gnu::nothrow]] bool rasm_glass_variant_available_check();
[[gnu::nothrow]] bool rasm_glass_variant_set(CFTypeRef glass_view, int64_t variant);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
