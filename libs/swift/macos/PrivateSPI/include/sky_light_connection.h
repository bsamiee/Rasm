#pragma once

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreGraphics/CGEventTypes.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef const struct CF_BRIDGED_TYPE(id) rasm_sls_transaction_opaque* rasm_sls_transaction;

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

typedef struct rasm_sls_connection {
    int32_t connection_id;
} rasm_sls_connection;

typedef struct rasm_sls_window {
    int32_t connection_id;
    uint32_t window_id;
} rasm_sls_window;

typedef struct rasm_corner_radii {
    double top_leading;
    double top_trailing;
    double bottom_trailing;
    double bottom_leading;
} rasm_corner_radii;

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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONNECTIONS]

[[gnu::nothrow]] int32_t rasm_sls_main_connection_get();
[[gnu::nothrow]] int32_t rasm_sls_connection_open(rasm_sls_connection* out_connection);
[[gnu::nothrow]] void rasm_sls_connection_destroy(rasm_sls_connection connection);
[[gnu::nothrow]] int32_t rasm_sls_connection_pid_version_get(int32_t connection, int32_t* out_pid, uint32_t* out_version);
[[gnu::nothrow]] int32_t rasm_sls_window_create(int32_t connection, CGRect bounds, int32_t backing_type, rasm_sls_window* out_window);
[[gnu::nothrow]] void rasm_sls_window_destroy(rasm_sls_window window);

// --- [TRANSACTIONS]

[[gnu::nothrow]] rasm_sls_transaction _Nullable rasm_sls_transaction_create(int32_t connection) CF_RETURNS_RETAINED;
[[gnu::nothrow]] int32_t rasm_sls_transaction_commit(rasm_sls_transaction transaction, bool synchronous);
[[gnu::nothrow]] int32_t rasm_sls_transaction_window_alpha_set(rasm_sls_transaction transaction, float alpha, uint32_t window_id);
[[gnu::nothrow]] int32_t rasm_sls_transaction_window_transform_set(rasm_sls_transaction transaction, CGAffineTransform transform, uint32_t window_id, int32_t flags);
[[gnu::nothrow]] int32_t rasm_sls_transaction_window_order_set(rasm_sls_transaction transaction, uint32_t window_id, int32_t mode, uint32_t relative_window_id);
[[gnu::nothrow]] int32_t rasm_sls_transaction_window_shape_set(rasm_sls_transaction transaction, CGRect bounds, uint32_t window_id);
[[gnu::nothrow]] int32_t rasm_sls_transaction_window_corner_radius_set(rasm_sls_transaction transaction, double radius, uint32_t window_id);
[[gnu::nothrow]] int32_t rasm_sls_transaction_window_level_set(rasm_sls_transaction transaction, int32_t level, uint32_t window_id);

// --- [EVENTS]

[[gnu::nothrow]] int32_t rasm_sls_connection_notify_register(int32_t connection, rasm_sls_connection_notify_callback callback, uint32_t notification, void* _Nullable context);
[[gnu::nothrow]] int32_t rasm_sls_connection_notify_remove(int32_t connection, rasm_sls_connection_notify_callback callback, uint32_t notification, void* _Nullable context);
[[gnu::nothrow]] int32_t rasm_sls_window_notifications_request(int32_t connection, const uint32_t* window_ids, size_t count);
[[gnu::nothrow]] void rasm_sls_event_window_location_set(CGEventRef event, CGPoint location);
[[gnu::nothrow]] bool rasm_sls_event_authenticate(CGEventRef event, int32_t pid, uint32_t version);
[[gnu::nothrow]] bool rasm_sls_space_notification_payload_decode(const void* _Nullable data, size_t length, rasm_sls_space_notification_payload* out_payload);
[[gnu::nothrow]] bool rasm_sls_process_notification_payload_decode(const void* _Nullable data, size_t length, rasm_sls_process_notification_payload* out_payload);
[[gnu::nothrow]] bool rasm_sls_uint32_notification_payload_decode(const void* _Nullable data, size_t length, uint32_t* out_value);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
