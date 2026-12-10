#pragma once

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreFoundation/CFUUID.h>
#include <stdint.h>

#include "sky_light_connection.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef const struct CF_BRIDGED_TYPE(id) rasm_sls_window_query_result_opaque* rasm_sls_window_query_result;
typedef const struct CF_BRIDGED_TYPE(id) rasm_sls_managed_display_iterator_opaque* rasm_sls_managed_display_iterator;
typedef const struct CF_BRIDGED_TYPE(id) rasm_sls_window_iterator_opaque* rasm_sls_window_iterator;
typedef const struct CF_BRIDGED_TYPE(id) rasm_sls_space_iterator_opaque* rasm_sls_space_iterator;

enum __attribute__((flag_enum)) rasm_sls_window_query_flags : uint64_t {
    rasm_sls_window_query_flag_none = 0ULL,
    rasm_sls_window_query_flag_spaces = 1ULL << 2U,
    rasm_sls_window_query_flag_managed_displays = 1ULL << 3U,
};

enum __attribute__((flag_enum)) rasm_sls_space_attribute_flags : uint64_t {
    rasm_sls_space_attribute_flag_none = 0ULL,
    rasm_sls_space_attribute_flag_ordered_in = 1ULL << 0U,
};

enum __attribute__((flag_enum)) rasm_sls_window_tag_flags : uint64_t {
    rasm_sls_window_tag_flag_none = 0ULL,
    rasm_sls_window_tag_flag_document = 1ULL << 0U,
    rasm_sls_window_tag_flag_floating = 1ULL << 1U,
    rasm_sls_window_tag_flag_no_dock_badge = 1ULL << 2U,
    rasm_sls_window_tag_flag_disable_shadow = 1ULL << 3U,
    rasm_sls_window_tag_flag_attached = 1ULL << 7U,
    rasm_sls_window_tag_flag_ignore_events = 1ULL << 9U,
    rasm_sls_window_tag_flag_sticky = 1ULL << 11U,
    rasm_sls_window_tag_flag_hide_on_deactivate = 1ULL << 14U,
    rasm_sls_window_tag_flag_avoids_activation = 1ULL << 15U,
    rasm_sls_window_tag_flag_prevents_activation = 1ULL << 16U,
    rasm_sls_window_tag_flag_ignores_cycle = 1ULL << 18U,
    rasm_sls_window_tag_flag_ignore_as_front = 1ULL << 21U,
    rasm_sls_window_tag_flag_permitted_before_login = 1ULL << 30U,
    rasm_sls_window_tag_flag_modal = 1ULL << 31U,
    rasm_sls_window_tag_flag_avoids_capture = 1ULL << 38U,
    rasm_sls_window_tag_flag_ignore_for_expose = 1ULL << 39U,
    rasm_sls_window_tag_flag_hidden = 1ULL << 40U,
    rasm_sls_window_tag_flag_include_in_cycle = 1ULL << 41U,
    rasm_sls_window_tag_flag_fullscreen = 1ULL << 43U,
    rasm_sls_window_tag_flag_super_sticky = 1ULL << 45U,
    rasm_sls_window_tag_flag_attaches_to_menu_bar = 1ULL << 46U,
    rasm_sls_window_tag_flag_merges_with_menu_bar = 1ULL << 47U,
    rasm_sls_window_tag_flag_desktop_picture = 1ULL << 49U,
    rasm_sls_window_tag_flag_never_flatten_during_swipes = 1ULL << 52U,
    rasm_sls_window_tag_flag_fullscreen_capable = 1ULL << 53U,
    rasm_sls_window_tag_flag_fullscreen_tile_capable = 1ULL << 54U,
    rasm_sls_window_tag_flag_minimized = 1ULL << 60U,
};

enum __attribute__((flag_enum)) rasm_sls_window_snapshot_flags : uint32_t {
    rasm_sls_window_snapshot_flag_none = 0U,
    rasm_sls_window_snapshot_flag_corner_radii = 1U << 0U,
};

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_sls_window_snapshot {
    CGRect bounds;
    rasm_corner_radii corner_radii;
    uint64_t tags;
    uint32_t window_id;
    uint32_t parent_id;
    int32_t owner_pid;
    int32_t owner_connection;
    int32_t level;
    uint32_t attributes;
    float alpha;
    uint32_t has_corner_radii;
} rasm_sls_window_snapshot;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WINDOWS]

[[gnu::nothrow]] rasm_sls_window_query_result _Nullable rasm_sls_window_query_windows_create(int32_t connection, CFArrayRef window_ids, enum rasm_sls_window_query_flags options) CF_RETURNS_RETAINED;
[[gnu::nothrow]] rasm_sls_window_iterator _Nullable rasm_sls_window_query_result_windows_copy(rasm_sls_window_query_result result) CF_RETURNS_RETAINED;
[[gnu::nothrow]] bool rasm_sls_window_iterator_next(rasm_sls_window_iterator iterator, enum rasm_sls_window_snapshot_flags flags, rasm_sls_window_snapshot* out_snapshot);
[[gnu::nothrow]] CFStringRef _Nullable rasm_sls_window_iterator_title_copy(rasm_sls_window_iterator iterator) CF_RETURNS_RETAINED;
[[gnu::nothrow]] rasm_sls_space_iterator _Nullable rasm_sls_window_iterator_spaces_copy(rasm_sls_window_iterator iterator) CF_RETURNS_RETAINED;
[[gnu::nothrow]] int32_t rasm_sls_window_and_owner_find(int32_t connection, CGPoint screen_point, CGPoint* out_local_point, uint32_t* out_window_id, int32_t* out_owner_connection);
[[gnu::nothrow]] int32_t rasm_sls_geometry_window_find(int32_t connection, CGPoint screen_point, CGPoint* out_local_point, uint32_t* out_window_id, int32_t* _Nullable out_owner_connection);

// --- [SPACES]

[[gnu::nothrow]] rasm_sls_managed_display_iterator _Nullable rasm_sls_managed_display_iterator_copy(rasm_sls_window_query_result result) CF_RETURNS_RETAINED;
[[gnu::nothrow]] bool rasm_sls_managed_display_iterator_advance(rasm_sls_managed_display_iterator iterator);
[[gnu::nothrow]] CFUUIDBytes rasm_sls_managed_display_iterator_uuid_bytes_get(rasm_sls_managed_display_iterator iterator);
[[gnu::nothrow]] rasm_sls_space_iterator _Nullable rasm_sls_managed_display_iterator_spaces_copy(rasm_sls_managed_display_iterator iterator) CF_RETURNS_RETAINED;
[[gnu::nothrow]] bool rasm_sls_space_iterator_advance(rasm_sls_space_iterator iterator);
[[gnu::nothrow]] uint64_t rasm_sls_space_iterator_id_get(rasm_sls_space_iterator iterator);
[[gnu::nothrow]] uint32_t rasm_sls_space_iterator_type_get(rasm_sls_space_iterator iterator);
[[gnu::nothrow]] uint64_t rasm_sls_space_iterator_attributes_get(rasm_sls_space_iterator iterator);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
