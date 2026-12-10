#pragma once

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreFoundation/CFUUID.h>
#include <CoreGraphics/CGEventTypes.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef const struct CF_BRIDGED_TYPE(id) rasm_sls_window_query_result_opaque* rasm_sls_window_query_result;
typedef const struct CF_BRIDGED_TYPE(id) rasm_sls_managed_display_iterator_opaque* rasm_sls_managed_display_iterator;
typedef const struct CF_BRIDGED_TYPE(id) rasm_sls_window_iterator_opaque* rasm_sls_window_iterator;
typedef const struct CF_BRIDGED_TYPE(id) rasm_sls_space_iterator_opaque* rasm_sls_space_iterator;
typedef const struct CF_BRIDGED_TYPE(id) rasm_sls_transaction_opaque* rasm_sls_transaction;

enum __attribute__((flag_enum)) rasm_sls_window_query_options : uint64_t {
    rasm_sls_window_query_option_none = 0ULL,
    rasm_sls_window_query_option_spaces = 1ULL << 2U,
    rasm_sls_window_query_option_managed_displays = 1ULL << 3U,
};

enum __attribute__((flag_enum)) rasm_sls_space_attributes : uint64_t {
    rasm_sls_space_attribute_none = 0ULL,
    rasm_sls_space_attribute_ordered_in = 1ULL << 0U,
};

enum __attribute__((flag_enum)) rasm_sls_window_tags : uint64_t {
    rasm_sls_window_tag_none = 0ULL,
    rasm_sls_window_tag_document = 1ULL << 0U,
    rasm_sls_window_tag_floating = 1ULL << 1U,
    rasm_sls_window_tag_modal = 1ULL << 3U,
    rasm_sls_window_tag_sticky = 1ULL << 11U,
    rasm_sls_window_tag_minimized = 1ULL << 60U,
};

enum rasm_sls_window_notification : uint32_t {
    rasm_sls_window_notification_application_unresponsive = 750U,
    rasm_sls_window_notification_application_responsive = 751U,
    rasm_sls_window_notification_secure_input_enabled = 752U,
    rasm_sls_window_notification_secure_input_disabled = 753U,
    rasm_sls_window_notification_window_destroyed = 804U,
    rasm_sls_window_notification_window_moved = 806U,
    rasm_sls_window_notification_window_resized = 807U,
    rasm_sls_window_notification_window_reordered = 808U,
    rasm_sls_window_notification_window_created = 811U,
    rasm_sls_window_notification_window_shown = 815U,
    rasm_sls_window_notification_window_hidden = 816U,
    rasm_sls_window_notification_window_title_changed = 1322U,
    rasm_sls_window_notification_window_added_to_space = 1325U,
    rasm_sls_window_notification_window_removed_from_space = 1326U,
    rasm_sls_window_notification_mission_control_state_changed = 1327U,
    rasm_sls_window_notification_active_space_changed = 1401U,
    rasm_sls_window_notification_frontmost_application_changed = 1508U,
};

typedef void (*rasm_sls_connection_notify_callback)(uint32_t notification, const void* _Nullable data, size_t length, void* _Nullable context, int32_t connection);

// --- [CONSTANTS] -----------------------------------------------------------------------

static const uint32_t rasm_sls_event_app_kit_defined_type = 10U;
static const uint32_t rasm_sls_event_dock_control_type = 30U;
static const uint32_t rasm_sls_event_window_number_field = 51U;
static const uint32_t rasm_sls_event_compound_subtype_field = 83U;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_sls_space_notification_payload {
    uint64_t space_id;
    uint32_t window_id;
    uint32_t reserved;
} rasm_sls_space_notification_payload;

typedef struct rasm_sls_process_notification_payload {
    uint16_t minor;
    uint16_t major;
    uint32_t length;
    int32_t connection;
    int32_t pid;
} rasm_sls_process_notification_payload;

typedef struct rasm_sls_corner_radii {
    double top_leading;
    double top_trailing;
    double bottom_trailing;
    double bottom_leading;
} rasm_sls_corner_radii;

typedef struct rasm_sls_cursor_image_info {
    CGRect bounds;
    CGPoint hot_spot;
    int32_t length;
    int32_t row_bytes;
    int32_t depth;
    int32_t components;
    int32_t bits;
    int32_t frames;
    int32_t duration;
} rasm_sls_cursor_image_info;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONNECTIONS]

[[gnu::nothrow]] int32_t rasm_sls_main_connection_get();
[[gnu::nothrow]] int32_t rasm_sls_connection_open(int32_t* out_connection);
[[gnu::nothrow]] int32_t rasm_sls_connection_release(int32_t connection);
[[gnu::nothrow]] int32_t rasm_sls_connection_pid_version_get(int32_t connection, int32_t* out_pid, uint32_t* out_version);

// --- [TRANSACTIONS]

[[gnu::nothrow]] rasm_sls_transaction _Nullable rasm_sls_transaction_create(int32_t connection) CF_RETURNS_RETAINED;
[[gnu::nothrow]] int32_t rasm_sls_transaction_commit(rasm_sls_transaction transaction, int32_t flags);
[[gnu::nothrow]] int32_t rasm_sls_transaction_window_alpha_set(rasm_sls_transaction transaction, uint32_t window_id, float alpha);
[[gnu::nothrow]] int32_t rasm_sls_transaction_window_transform_set(rasm_sls_transaction transaction, uint32_t window_id, int32_t not_used, int32_t flags, const CGAffineTransform* transform);
[[gnu::nothrow]] int32_t rasm_sls_transaction_window_order_set(rasm_sls_transaction transaction, uint32_t window_id, int32_t order, uint32_t relative_window_id);

// --- [EVENTS]

[[gnu::nothrow]] int32_t rasm_sls_event_port_get(int32_t connection, uint32_t* out_port);
[[gnu::nothrow]] CGEventRef _Nullable rasm_sls_next_event_create(int32_t connection) CF_RETURNS_RETAINED;
[[gnu::nothrow]] int32_t rasm_sls_connection_notify_register(int32_t connection, rasm_sls_connection_notify_callback callback, uint32_t notification, void* _Nullable context);
[[gnu::nothrow]] int32_t rasm_sls_connection_notify_remove(int32_t connection, rasm_sls_connection_notify_callback callback, uint32_t notification, void* _Nullable context);
[[gnu::nothrow]] int32_t rasm_sls_window_notifications_request(int32_t connection, const uint32_t* window_ids, size_t count);
[[gnu::nothrow]] void rasm_sls_event_window_location_set(CGEventRef event, CGPoint location);
[[gnu::nothrow]] bool rasm_sls_event_authenticate(CGEventRef event, int32_t pid, uint32_t version);
[[gnu::nothrow]] bool rasm_sls_space_notification_payload_decode(const void* _Nullable data, size_t length, rasm_sls_space_notification_payload* out_payload);
[[gnu::nothrow]] bool rasm_sls_process_notification_payload_decode(const void* _Nullable data, size_t length, rasm_sls_process_notification_payload* out_payload);
[[gnu::nothrow]] bool rasm_sls_uint32_notification_payload_decode(const void* _Nullable data, size_t length, uint32_t* out_value);

// --- [WINDOWS]

[[gnu::nothrow]] rasm_sls_window_query_result _Nullable rasm_sls_window_query_windows_create(int32_t connection, CFArrayRef window_ids, uint64_t options) CF_RETURNS_RETAINED;
[[gnu::nothrow]] rasm_sls_window_iterator _Nullable rasm_sls_window_query_result_windows_copy(rasm_sls_window_query_result result) CF_RETURNS_RETAINED;
[[gnu::nothrow]] bool rasm_sls_window_iterator_advance(rasm_sls_window_iterator iterator);
[[gnu::nothrow]] uint32_t rasm_sls_window_iterator_window_id_get(rasm_sls_window_iterator iterator);
[[gnu::nothrow]] uint32_t rasm_sls_window_iterator_parent_id_get(rasm_sls_window_iterator iterator);
[[gnu::nothrow]] int32_t rasm_sls_window_iterator_owner_pid_get(rasm_sls_window_iterator iterator);
[[gnu::nothrow]] int32_t rasm_sls_window_iterator_level_get(rasm_sls_window_iterator iterator);
[[gnu::nothrow]] CGRect rasm_sls_window_iterator_bounds_get(rasm_sls_window_iterator iterator);
[[gnu::nothrow]] int32_t rasm_sls_window_iterator_owner_connection_get(rasm_sls_window_iterator iterator);
[[gnu::nothrow]] CFStringRef _Nullable rasm_sls_window_iterator_title_copy(rasm_sls_window_iterator iterator) CF_RETURNS_RETAINED;
[[gnu::nothrow]] uint32_t rasm_sls_window_iterator_attributes_get(rasm_sls_window_iterator iterator);
[[gnu::nothrow]] float rasm_sls_window_iterator_alpha_get(rasm_sls_window_iterator iterator);
[[gnu::nothrow]] uint64_t rasm_sls_window_iterator_tags_get(rasm_sls_window_iterator iterator);
[[gnu::nothrow]] bool rasm_sls_window_iterator_resolved_corner_radii_get(rasm_sls_window_iterator iterator, rasm_sls_corner_radii* out_radii);
[[gnu::nothrow]] rasm_sls_space_iterator _Nullable rasm_sls_window_iterator_spaces_copy(rasm_sls_window_iterator iterator) CF_RETURNS_RETAINED;
[[gnu::nothrow]] int32_t rasm_sls_window_and_owner_find(int32_t connection, CGPoint screen_point, CGPoint* out_local_point, uint32_t* out_window_id, int32_t* out_owner_connection);
[[gnu::nothrow]] int32_t rasm_sls_geometry_window_find(int32_t connection, CGPoint screen_point, CGPoint* out_local_point, uint32_t* out_window_id, int32_t* _Nullable out_owner_connection);
[[gnu::nothrow]] int32_t rasm_sls_window_create(int32_t connection, CGRect bounds, int32_t backing_type, uint32_t* out_window_id);
[[gnu::nothrow]] int32_t rasm_sls_window_release(int32_t connection, uint32_t window_id);

// --- [SPACES]

[[gnu::nothrow]] rasm_sls_managed_display_iterator _Nullable rasm_sls_managed_display_iterator_copy(rasm_sls_window_query_result result) CF_RETURNS_RETAINED;
[[gnu::nothrow]] bool rasm_sls_managed_display_iterator_advance(rasm_sls_managed_display_iterator iterator);
[[gnu::nothrow]] CFUUIDBytes rasm_sls_managed_display_iterator_uuid_bytes_get(rasm_sls_managed_display_iterator iterator);
[[gnu::nothrow]] rasm_sls_space_iterator _Nullable rasm_sls_managed_display_iterator_spaces_copy(rasm_sls_managed_display_iterator iterator) CF_RETURNS_RETAINED;
[[gnu::nothrow]] bool rasm_sls_space_iterator_advance(rasm_sls_space_iterator iterator);
[[gnu::nothrow]] uint64_t rasm_sls_space_iterator_id_get(rasm_sls_space_iterator iterator);
[[gnu::nothrow]] uint32_t rasm_sls_space_iterator_type_get(rasm_sls_space_iterator iterator);
[[gnu::nothrow]] uint64_t rasm_sls_space_iterator_attributes_get(rasm_sls_space_iterator iterator);

// --- [CURSORS]

[[gnu::nothrow]] int32_t rasm_sls_cursor_seed_get();
[[gnu::nothrow]] int32_t rasm_sls_cursor_location_get(int32_t connection, CGPoint* out_location);
[[gnu::nothrow]] int32_t rasm_sls_cursor_warp(int32_t connection, CGPoint location);
[[gnu::nothrow]] int32_t rasm_sls_cursor_scale_get(int32_t connection, float* out_scale);
[[gnu::nothrow]] const char* _Nullable rasm_sls_system_cursor_name_get(int32_t cursor);
[[gnu::nothrow]] int32_t rasm_sls_global_cursor_data_size_get(int32_t connection, int32_t* out_length);
[[gnu::nothrow]] int32_t rasm_sls_global_cursor_data_read(int32_t connection, void* _Nullable data, int32_t* length, rasm_sls_cursor_image_info* out_info);
[[gnu::nothrow]] int32_t rasm_sls_system_cursor_data_size_get(int32_t connection, int32_t cursor, int32_t* out_length);
[[gnu::nothrow]] int32_t rasm_sls_system_cursor_data_read(int32_t connection, int32_t cursor, void* _Nullable data, int32_t* length, rasm_sls_cursor_image_info* out_info);
[[gnu::nothrow]] int32_t rasm_sls_core_cursor_data_size_get(int32_t connection, int32_t cursor, int32_t* out_length);
[[gnu::nothrow]] int32_t rasm_sls_core_cursor_data_read(int32_t connection, int32_t cursor, void* _Nullable data, int32_t* length, rasm_sls_cursor_image_info* out_info);
[[gnu::nothrow]] bool rasm_sls_cursor_core_type_get(CFTypeRef cursor, int32_t* out_type);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
