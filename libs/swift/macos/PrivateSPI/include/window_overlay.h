#pragma once

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreGraphics/CGColor.h>
#include <CoreGraphics/CGColorSpace.h>
#include <CoreGraphics/CGImage.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

enum __attribute__((flag_enum)) rasm_sls_window_capture_options : uint32_t {
    rasm_sls_window_capture_option_none = 0U,
    rasm_sls_window_capture_option_best_resolution = 1U << 8U,
    rasm_sls_window_capture_option_ignore_global_clip_shape = 1U << 11U,
};

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_overlay_corner_radii {
    double top_leading;
    double top_trailing;
    double bottom_trailing;
    double bottom_leading;
} rasm_overlay_corner_radii;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SPACES]

[[gnu::nothrow]] bool rasm_space_overlay_bridge_available_check();
[[gnu::nothrow]] uint64_t rasm_space_overlay_space_create(uint32_t options);
[[gnu::nothrow]] bool rasm_space_overlay_space_destroy(uint64_t space_id);
[[gnu::nothrow]] bool rasm_space_overlay_space_level_set(uint64_t space_id, int32_t level);
[[gnu::nothrow]] bool rasm_space_overlay_windows_add_and_remove(uint64_t space_id, const uint32_t* window_ids, size_t count, uint32_t options);
[[gnu::nothrow]] bool rasm_space_overlay_windows_move(const uint32_t* window_ids, size_t count, uint64_t space_id);
[[gnu::nothrow]] bool rasm_space_overlay_windows_remove(const uint32_t* window_ids, size_t count, const uint64_t* space_ids, size_t space_count);
[[gnu::nothrow]] CFArrayRef _Nullable rasm_space_overlay_managed_display_spaces_copy() CF_RETURNS_RETAINED;
[[gnu::nothrow]] CFArrayRef _Nullable rasm_space_overlay_window_spaces_copy(const uint32_t* window_ids, size_t count, uint32_t options) CF_RETURNS_RETAINED;
[[gnu::nothrow]] uint64_t rasm_space_overlay_lock_space_create(int32_t connection, int32_t level);
[[gnu::nothrow]] int32_t rasm_space_overlay_lock_space_destroy(int32_t connection, uint64_t space_id);

// --- [LAYERS]

[[gnu::nothrow]] bool rasm_layer_rim_available_check();
[[gnu::nothrow]] bool rasm_layer_rim_set(CFTypeRef layer, rasm_overlay_corner_radii radii, CGColorRef _Nullable rim_color, double rim_width, float rim_opacity);
[[gnu::nothrow]] bool rasm_ca_context_available_check();
[[gnu::nothrow]] CFTypeRef _Nullable rasm_ca_context_create(int32_t connection, CFDictionaryRef _Nullable options) CF_RETURNS_RETAINED;
[[gnu::nothrow]] bool rasm_ca_context_layer_set(CFTypeRef context, CFTypeRef _Nullable layer);
[[gnu::nothrow]] bool rasm_ca_context_color_space_set(CFTypeRef context, CGColorSpaceRef _Nullable color_space);
[[gnu::nothrow]] void rasm_ca_context_invalidate(CFTypeRef context);
[[gnu::nothrow]] int32_t rasm_sls_window_layer_context_set(int32_t connection, uint32_t window_id, CFTypeRef context);
[[gnu::nothrow]] int32_t rasm_sls_window_capture_ignore_set(int32_t connection, uint32_t window_id, bool ignore);
[[gnu::nothrow]] bool rasm_wm_ordering_available_check();
[[gnu::nothrow]] bool rasm_wm_window_order_relative(CFTypeRef window, int32_t order, uint32_t relative_window_id);

// --- [CAPTURE]

[[gnu::nothrow]] CFArrayRef _Nullable rasm_window_capture_backing_store_copy(int32_t connection, const uint32_t* window_ids, size_t count, uint32_t options) CF_RETURNS_RETAINED;
[[gnu::nothrow]] void rasm_window_image_caching_flags_set(CGImageRef image, uint32_t flags);

// --- [FOCUS]

[[gnu::nothrow]] int32_t rasm_focus_key_window_post(uint64_t psn, uint32_t window_id);
[[gnu::nothrow]] int32_t rasm_focus_same_app_handoff_post(uint64_t psn);

// --- [GLASS]

[[gnu::nothrow]] bool rasm_glass_variant_available_check();
[[gnu::nothrow]] bool rasm_glass_variant_set(CFTypeRef glass_view, int64_t variant);
[[gnu::nothrow]] bool rasm_ca_sdf_layer_available_check();
[[gnu::nothrow]] CFTypeRef _Nullable rasm_status_item_expanded_session_begin(CFTypeRef status_item) CF_RETURNS_RETAINED;
[[gnu::nothrow]] void rasm_status_item_expanded_session_end(CFTypeRef _Nullable session);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
