#pragma once

#include <stddef.h>
#include <stdint.h>

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFAvailability.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFUUID.h>
#include <CoreGraphics/CGError.h>
#include <CoreGraphics/CGEventTypes.h>
#include <CoreGraphics/CGImage.h>
#include <CoreGraphics/CGWindow.h>
#include <MacTypes.h>
#include <os/overflow.h>
#include <ptrcheck.h>

#ifdef __OBJC__
#import <AppKit/NSCursor.h>
#import <Foundation/NSObjCRuntime.h>
#endif

#include "weak_symbol.h"

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN
CF_IMPLICIT_BRIDGING_ENABLED

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { skylight_space_desktop = 0, skylight_space_fullscreen = 1, skylight_space_system = 2, skylight_space_unmanaged = 3, skylight_space_tiled = 4 };

enum : uint32_t { skylight_managed_space_fullscreen = 4 };

enum : uint32_t {
    skylight_space_scope_current = 1U << 0U,
    skylight_space_scope_other = 1U << 1U,
    skylight_space_scope_user = 1U << 2U,
    skylight_space_scope_system = 1U << 3U,
    skylight_space_scope_visible = 1U << 16U,
    skylight_space_scope_all = skylight_space_scope_current | skylight_space_scope_other | skylight_space_scope_user | skylight_space_scope_system
};

SPI_WEAK_VALUE(CFStringRef _Nullable, skylight_main_display_identifier, kCGSPackagesMainDisplayIdentifier, nullptr)
SPI_WEAK_VALUE(int32_t, sls_space_default_absolute_level, kSLSSpaceAbsoluteLevelDefault, 0)
SPI_WEAK_VALUE(int32_t, sls_space_notification_center_at_screen_lock_absolute_level, kSLSSpaceAbsoluteLevelNotificationCenterAtScreenLock, 400)

// --- [TYPES] ---------------------------------------------------------------------------

typedef const struct CF_BRIDGED_TYPE(id) sls_transaction* sls_transaction_ref CF_SWIFT_NAME(SLSTransaction);
typedef const struct CF_BRIDGED_TYPE(id) cgs_region* cgs_region_ref CF_SWIFT_NAME(CGSRegion);
typedef const struct CF_BRIDGED_TYPE(id) sls_window_query_result* sls_window_query_result_ref CF_SWIFT_NAME(SLSWindowQueryResult);
typedef const struct CF_BRIDGED_TYPE(id) sls_window_iterator* sls_window_iterator_ref CF_SWIFT_NAME(SLSWindowIterator);
typedef const struct CF_BRIDGED_TYPE(id) sls_managed_display_iterator* sls_managed_display_iterator_ref CF_SWIFT_NAME(SLSManagedDisplayIterator);
typedef const struct CF_BRIDGED_TYPE(id) sls_space_iterator* sls_space_iterator_ref CF_SWIFT_NAME(SLSSpaceIterator);

typedef void (*sls_connection_notify_proc)(uint32_t notification, const void* _Nullable CF_NOESCAPE data, size_t length, void* _Nullable context, int32_t connection);

#define SLS_NOTIFICATION_PARAMETERS int32_t connection, sls_connection_notify_proc proc, uint32_t notification, void *_Nullable context
typedef CGError (*sls_connection_notify_proc_registration)(SLS_NOTIFICATION_PARAMETERS);

typedef enum [[clang::flag_enum, clang::enum_extensibility(open)]] sls_application_responsiveness : uint32_t { sls_application_responsiveness_unresponsive = 1U << 1U } sls_application_responsiveness;

typedef CF_CLOSED_ENUM(uint8_t, skylight_space_backend) { skylight_space_backend_native, skylight_space_backend_fallback, skylight_space_backend_preferred };

typedef CF_CLOSED_ENUM(uint8_t, skylight_space_membership) {
    skylight_space_membership_adding,
    skylight_space_membership_replacing,
    skylight_space_membership_moving,
    skylight_space_membership_removing
};

typedef struct skylight_space_request {
    uint32_t type;
    bool is_native;
    bool requires_binding;
    int32_t level;
    pid_t dock;
} skylight_space_request;

typedef struct __attribute__((swift_attr("~Copyable"), swift_attr("destroy:__skylight_owned_space_destroy"))) skylight_owned_space {
    uint64_t space_id;
    int32_t connection;
    skylight_space_backend backend;
} skylight_owned_space;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONNECTIONS]

SPI_WEAK_SYMBOL(int32_t, sls_main_connection_id, SLSMainConnectionID, void);
SPI_WEAK_SYMBOL(CGError, sls_new_connection, SLSNewConnection, int32_t options, int32_t* connection);
SPI_WEAK_SYMBOL(void, sls_release_connection, SLSReleaseConnection, int32_t connection);
SPI_WEAK_SYMBOL(CGError, sls_connection_get_pid_and_version, SLSConnectionGetPIDAndVersion, int32_t connection, pid_t* pid, uint32_t* version);

// --- [TRANSACTIONS]

SPI_WEAK_SYMBOL(CF_RETURNS_RETAINED sls_transaction_ref _Nullable, sls_transaction_create, SLSTransactionCreate, int32_t connection);
SPI_WEAK_SYMBOL(CGError, sls_transaction_commit, SLSTransactionCommit, sls_transaction_ref transaction, int32_t synchronous);

#define SLS_WINDOW_TRANSACTION(name, symbol, ...) SPI_WEAK_SYMBOL(void, sls_transaction_##name, SLSTransaction##symbol, sls_transaction_ref transaction, CGWindowID window, __VA_ARGS__)

SLS_WINDOW_TRANSACTION(set_window_alpha, SetWindowAlpha, float alpha);
SLS_WINDOW_TRANSACTION(set_window_transform, SetWindowTransform, int32_t unused, int32_t flags, const CGAffineTransform* transform);
SLS_WINDOW_TRANSACTION(order_window, OrderWindow, int32_t mode, CGWindowID relative);
SLS_WINDOW_TRANSACTION(move_window_with_group, MoveWindowWithGroup, CGPoint origin);
SLS_WINDOW_TRANSACTION(set_window_shape, SetWindowShape, cgs_region_ref shape);
SLS_WINDOW_TRANSACTION(set_window_corner_radius, SetWindowCornerRadius, double radius);
SLS_WINDOW_TRANSACTION(set_window_level, SetWindowLevel, int32_t level);

#undef SLS_WINDOW_TRANSACTION

// --- [EVENTS]

SPI_WEAK_SYMBOL(CGError, sls_register_connection_notify_proc, SLSRegisterConnectionNotifyProc, SLS_NOTIFICATION_PARAMETERS);
SPI_WEAK_SYMBOL(CGError, sls_remove_connection_notify_proc, SLSRemoveConnectionNotifyProc, SLS_NOTIFICATION_PARAMETERS);

#undef SLS_NOTIFICATION_PARAMETERS

SPI_WEAK_SYMBOL(void, sl_event_set_window_location, SLEventSetWindowLocation, CGEventRef event, CGPoint location);
SPI_WEAK_SYMBOL(const void* _Nullable, sl_event_record_pointer, SLEventRecordPointer, CGEventRef event);
SPI_WEAK_SYMBOL(CGError, slps_post_event_record_to, SLPSPostEventRecordTo, const ProcessSerialNumber* psn, const void* record);

[[gnu::nothrow]] bool skylight_event_authenticate(CGEventRef event, pid_t pid, uint32_t version) CF_SWIFT_NAME(authenticateSkyLightEvent(_:pid:version:));

// --- [PROCESSES]

SPI_WEAK_SYMBOL(bool, slps_find_process_by_pid, SLPSFindProcessByPID, pid_t pid, ProcessSerialNumber* psn);
SPI_WEAK_SYMBOL(CGError, slps_get_front_process, SLPSGetFrontProcess, ProcessSerialNumber* psn);
SPI_WEAK_SYMBOL(CGError, slps_get_key_focus_process, SLPSGetKeyFocusProcess, ProcessSerialNumber* psn, uint8_t* flag);
SPI_WEAK_SYMBOL(CGError, slps_set_front_process_with_options, _SLPSSetFrontProcessWithOptions, const ProcessSerialNumber* psn, CGWindowID window_id, uint32_t options);
SPI_WEAK_SYMBOL(CGError, slps_add_to_permitted_front_psn_list, SLPSAddToPermittedFrontPSNList, const ProcessSerialNumber* psn);
SPI_WEAK_SYMBOL(CGError, slps_remove_from_permitted_front_psn_list, SLPSRemoveFromPermittedFrontPSNList, const ProcessSerialNumber* psn);
SPI_WEAK_SYMBOL(CGError, sls_get_connection_id_for_psn, SLSGetConnectionIDForPSN, int32_t connection, const ProcessSerialNumber* psn, int32_t* owner);

SPI_WEAK_SYMBOL(CGError,
    sls_event_app_unresponsive_status,
    SLSEventAppUnresponsiveStatus,
    int32_t connection,
    const ProcessSerialNumber* psn,
    double* _Nullable seconds,
    sls_application_responsiveness* _Nullable flags);

// --- [HOT_KEYS]

SPI_WEAK_SYMBOL(CGError, cgs_get_symbolic_hot_key_value, CGSGetSymbolicHotKeyValue, uint32_t hot_key, uint16_t* key_equivalent, uint16_t* key_code, uint64_t* modifiers);
SPI_WEAK_SYMBOL(bool, cgs_is_symbolic_hot_key_enabled, CGSIsSymbolicHotKeyEnabled, uint32_t hot_key);
SPI_WEAK_SYMBOL(CGError, cgs_set_symbolic_hot_key_enabled, CGSSetSymbolicHotKeyEnabled, uint32_t hot_key, bool enabled);

// --- [CURSORS]

SPI_WEAK_SYMBOL(int32_t, sls_current_cursor_seed, SLSCurrentCursorSeed, void);
SPI_WEAK_SYMBOL(CGError, sls_get_cursor_scale, SLSGetCursorScale, int32_t connection, float* scale);
SPI_WEAK_SYMBOL(const char* _Nullable, sls_cursor_name_for_system_cursor, SLSCursorNameForSystemCursor, int32_t cursor);

#define SLS_CURSOR_DATA void *__sized_by_or_null(*length) _Nullable CF_NOESCAPE data, int32_t *length, int32_t *_Nullable row_bytes
#define SLS_CURSOR_FORMAT int32_t* _Nullable depth, int32_t* _Nullable components, int32_t* _Nullable bits
#define SLS_CURSOR_BOUNDS SLS_CURSOR_DATA, CGRect *bounds, CGPoint *hot_spot, SLS_CURSOR_FORMAT

SPI_WEAK_SYMBOL(CGError, sls_get_global_cursor_data_size, SLSGetGlobalCursorDataSize, int32_t connection, int32_t* length);
SPI_WEAK_SYMBOL(CGError, sls_get_global_cursor_data, SLSGetGlobalCursorData, int32_t connection, SLS_CURSOR_BOUNDS);
SPI_WEAK_SYMBOL(CGError, sls_get_system_defined_cursor_data_size, SLSGetSystemDefinedCursorDataSize, int32_t connection, int32_t cursor, int32_t* length);
SPI_WEAK_SYMBOL(CGError, sls_get_system_defined_cursor_data, SLSGetSystemDefinedCursorData, int32_t connection, int32_t cursor, SLS_CURSOR_BOUNDS);
SPI_WEAK_SYMBOL(CGError, core_cursor_get_data_size, CoreCursorGetDataSize, int32_t connection, int32_t cursor, int32_t* length);

SPI_WEAK_SYMBOL(CGError,
    core_cursor_get_data,
    CoreCursorGetData,
    int32_t connection,
    int32_t cursor,
    SLS_CURSOR_DATA,
    CGSize* size,
    CGPoint* _Nullable hot_spot,
    SLS_CURSOR_FORMAT,
    int32_t* frames,
    int32_t* duration);

#undef SLS_CURSOR_BOUNDS
#undef SLS_CURSOR_FORMAT
#undef SLS_CURSOR_DATA

#ifdef __OBJC__
[[gnu::nothrow]] NS_SWIFT_MAIN_ACTOR bool core_cursor_type(NSCursor* cursor, NSInteger* CF_NOESCAPE result) NS_SWIFT_NAME(coreCursorType(of:into:));
#endif

// --- [WINDOWS]

CF_RETURNS_RETAINED static inline CFArrayRef _Nullable cg_window_list_create(CGWindowListOption option, CGWindowID relative_to) { return CGWindowListCreate(option, relative_to); }

SPI_WEAK_SYMBOL(CGError, cgs_new_region_with_rect, CGSNewRegionWithRect, const CGRect* rect, cgs_region_ref _Nullable CF_RETURNS_RETAINED* region);
SPI_WEAK_SYMBOL(CGError, sls_new_window, SLSNewWindow, int32_t connection, int32_t backing, float origin_x, float origin_y, cgs_region_ref region, CGWindowID* window);
SPI_WEAK_SYMBOL(void, sls_release_window, SLSReleaseWindow, int32_t connection, CGWindowID window);
SPI_WEAK_SYMBOL(CGError, sls_get_window_owner, SLSGetWindowOwner, int32_t connection, CGWindowID window, int32_t* owner);
SPI_WEAK_SYMBOL(CGError, sls_get_window_alpha, SLSGetWindowAlpha, int32_t connection, CGWindowID window, float* alpha);
SPI_WEAK_SYMBOL(CGError, sls_get_window_opacity, SLSGetWindowOpacity, int32_t connection, CGWindowID window, bool* opaque);
SPI_WEAK_SYMBOL(CGError, sls_set_window_opacity, SLSSetWindowOpacity, int32_t connection, CGWindowID window, bool opaque);
SPI_WEAK_SYMBOL(CGError, sls_set_window_tags, SLSSetWindowTags, int32_t connection, CGWindowID window, const uint64_t* tags, int32_t bits);
SPI_WEAK_SYMBOL(CGError, sls_set_window_property, SLSSetWindowProperty, int32_t connection, CGWindowID window, CFStringRef property, CFTypeRef value);

SPI_WEAK_SYMBOL(CF_RETURNS_RETAINED sls_window_query_result_ref _Nullable, sls_window_query_windows, SLSWindowQueryWindows, int32_t connection, CFArrayRef window_ids, uint64_t options);

#define SLS_WINDOW_LOCATION int32_t connection, int32_t zero, int32_t one, int32_t other, const CGPoint *screen, CGPoint *local, CGWindowID *window_id

SPI_WEAK_SYMBOL(CGError, sls_find_window_and_owner, SLSFindWindowAndOwner, SLS_WINDOW_LOCATION, int32_t* owner);
SPI_WEAK_SYMBOL(CGError, sls_find_window_by_geometry, SLSFindWindowByGeometry, SLS_WINDOW_LOCATION, int32_t* _Nullable owner);

#undef SLS_WINDOW_LOCATION

#define SLS_WINDOW_LIST int32_t connection, const CGWindowID *__counted_by(count) _Nullable CF_NOESCAPE windows

[[gnu::nothrow]] CF_SWIFT_NAME(requestSkyLightWindowNotifications(connection:windows:count:)) static inline CGError skylight_window_notifications_request(SLS_WINDOW_LIST, size_t count) {
    SPI_WEAK_IMPORT(CGError, sls_request_notifications_for_windows, SLSRequestNotificationsForWindows, SLS_WINDOW_LIST, int32_t count);
    int32_t window_count = {};
    return os_convert_overflow(count, &window_count)           ? kCGErrorIllegalArgument
           : &sls_request_notifications_for_windows == nullptr ? kCGErrorNotImplemented
                                                               : sls_request_notifications_for_windows(connection, windows, window_count);
}

[[gnu::nothrow]] CF_RETURNS_RETAINED CF_SWIFT_NAME(copySkyLightWindowImages(connection:windows:count:options:)) static inline CFArrayRef
    _Nullable skylight_window_images_copy(SLS_WINDOW_LIST, size_t count, uint32_t options) {
    SPI_WEAK_IMPORT(CF_RETURNS_RETAINED CFArrayRef _Nullable, sls_hw_capture_window_list, SLSHWCaptureWindowList, SLS_WINDOW_LIST, int32_t count, uint32_t options);
    int32_t window_count = {};
    return windows != nullptr && count != 0 && &sls_hw_capture_window_list != nullptr && !os_convert_overflow(count, &window_count)
               ? sls_hw_capture_window_list(connection, windows, window_count, options)
               : nullptr;
}

#undef SLS_WINDOW_LIST

SPI_WEAK_SYMBOL(void, cg_image_set_caching_flags, CGImageSetCachingFlags, CGImageRef image, uint32_t flags);

// --- [ITERATORS]

SPI_WEAK_SYMBOL(CF_RETURNS_RETAINED sls_window_iterator_ref _Nullable, sls_window_query_result_copy_windows, SLSWindowQueryResultCopyWindows, sls_window_query_result_ref result);
SPI_WEAK_SYMBOL(
    CF_RETURNS_RETAINED sls_managed_display_iterator_ref _Nullable, sls_window_query_result_copy_managed_displays, SLSWindowQueryResultCopyManagedDisplays, sls_window_query_result_ref result);

#define SLS_ITERATOR(kind, stem, result, name, symbol) SPI_WEAK_SYMBOL(result, sls_##kind##_iterator_##name, SLS##stem##Iterator##symbol, sls_##kind##_iterator_ref iterator)

SLS_ITERATOR(window, Window, bool, advance, Advance);
SLS_ITERATOR(window, Window, CGWindowID, get_window_id, GetWindowID);
SLS_ITERATOR(window, Window, CGWindowID, get_parent_id, GetParentID);
SLS_ITERATOR(window, Window, pid_t, get_pid, GetPID);
SLS_ITERATOR(window, Window, int32_t, get_owner, GetOwner);
SLS_ITERATOR(window, Window, int32_t, get_level, GetLevel);
SLS_ITERATOR(window, Window, CGRect, get_bounds, GetBounds);
SLS_ITERATOR(window, Window, uint64_t, get_attributes, GetAttributes);
SLS_ITERATOR(window, Window, float, get_alpha, GetAlpha);
SLS_ITERATOR(window, Window, uint64_t, get_tags, GetTags);
SLS_ITERATOR(window, Window, CF_RETURNS_RETAINED CFStringRef _Nullable, copy_title, CopyTitle);
SLS_ITERATOR(window, Window, CF_RETURNS_RETAINED CFArrayRef _Nullable, get_resolved_corner_radii, GetResolvedCornerRadii);
SLS_ITERATOR(window, Window, CF_RETURNS_RETAINED sls_space_iterator_ref _Nullable, copy_spaces, CopySpaces);

SLS_ITERATOR(managed_display, ManagedDisplay, bool, advance, Advance);
SLS_ITERATOR(managed_display, ManagedDisplay, CFUUIDBytes, get_uuid_bytes, GetUUIDBytes);
SLS_ITERATOR(managed_display, ManagedDisplay, CF_RETURNS_RETAINED sls_space_iterator_ref _Nullable, copy_managed_spaces, CopyManagedSpaces);

SLS_ITERATOR(space, Space, bool, advance, Advance);
SLS_ITERATOR(space, Space, uint64_t, get_space_id, GetSpaceID);
SLS_ITERATOR(space, Space, uint32_t, get_type, GetType);
SLS_ITERATOR(space, Space, uint64_t, get_attributes, GetAttributes);

#undef SLS_ITERATOR

// --- [SPACES]

SPI_WEAK_SYMBOL(uint64_t, sls_managed_display_get_current_space, SLSManagedDisplayGetCurrentSpace, int32_t connection, CFStringRef display_identifier);
SPI_WEAK_SYMBOL(CF_RETURNS_RETAINED CFArrayRef _Nullable, sls_copy_managed_display_spaces, SLSCopyManagedDisplaySpaces, int32_t connection);
SPI_WEAK_SYMBOL(bool, sls_managed_display_is_animating, SLSManagedDisplayIsAnimating, int32_t connection, CFStringRef display_identifier);

SPI_WEAK_SYMBOL(uint64_t, sls_get_active_space, SLSGetActiveSpace, int32_t connection);
SPI_WEAK_SYMBOL(uint32_t, sls_space_get_type, SLSSpaceGetType, int32_t connection, uint64_t space);
SPI_WEAK_SYMBOL(void, sls_space_set_type, SLSSpaceSetType, int32_t connection, uint64_t space, uint32_t type);

SPI_WEAK_SYMBOL(void, sls_space_set_absolute_level, SLSSpaceSetAbsoluteLevel, int32_t connection, uint64_t space, int32_t level);
SPI_WEAK_SYMBOL(int32_t, sls_space_get_compat_id, SLSSpaceGetCompatID, int32_t connection, uint64_t space);
SPI_WEAK_SYMBOL(CF_RETURNS_RETAINED CFDictionaryRef _Nullable, sls_space_copy_values, SLSSpaceCopyValues, int32_t connection, uint64_t space);
SPI_WEAK_SYMBOL(CGError, sls_space_set_values, SLSSpaceSetValues, int32_t connection, uint64_t space, CFDictionaryRef values);
SPI_WEAK_SYMBOL(CGError, sls_space_remove_values_for_keys, SLSSpaceRemoveValuesForKeys, int32_t connection, uint64_t space, CFArrayRef keys);
SPI_WEAK_SYMBOL(CF_RETURNS_RETAINED CFArrayRef _Nullable, sls_space_copy_owners, SLSSpaceCopyOwners, int32_t connection, uint64_t space);
SPI_WEAK_SYMBOL(CF_RETURNS_RETAINED CFStringRef _Nullable, sls_copy_managed_display_for_space, SLSCopyManagedDisplayForSpace, int32_t connection, uint64_t space);

[[gnu::nothrow]] bool skylight_unmanaged_space_is_available(int32_t connection) CF_SWIFT_NAME(skylight_owned_space.unmanagedIsAvailable(on:));

[[gnu::nothrow]] CGError skylight_space_create(
    int32_t connection, skylight_space_request request, CFDictionaryRef values, CFStringRef _Nullable recovery_name, skylight_owned_space* CF_NOESCAPE out_space)
    CF_SWIFT_NAME(createSkyLightSpace(connection:request:values:recoveryName:space:));

[[gnu::nothrow]] void skylight_owned_space_destroy(skylight_owned_space space) CF_REFINED_FOR_SWIFT;

[[gnu::nothrow]] CGError skylight_space_remove(int32_t connection, uint64_t space_id, skylight_space_backend backend, CFStringRef _Nullable recovery_name)
    CF_SWIFT_NAME(removeSkyLightSpace(connection:space:backend:recoveryName:));

[[gnu::nothrow]] CF_RETURNS_RETAINED CFArrayRef _Nullable skylight_spaces_copy(int32_t connection, uint32_t options, skylight_space_backend backend)
    CF_SWIFT_NAME(copySkyLightSpaces(connection:options:backend:));

[[gnu::nothrow]] CF_RETURNS_RETAINED CFArrayRef _Nullable skylight_window_spaces_copy(
    int32_t connection, const CGWindowID* __counted_by(window_count) _Nullable CF_NOESCAPE window_ids, size_t window_count, uint32_t options, skylight_space_backend backend)
    CF_SWIFT_NAME(copySkyLightSpaces(connection:windows:windowCount:options:backend:));

[[gnu::nothrow]] CF_RETURNS_RETAINED CFStringRef _Nullable skylight_space_name_copy(int32_t connection, uint64_t space_id, skylight_space_backend backend)
    CF_SWIFT_NAME(copySkyLightSpaceName(connection:space:backend:));

[[gnu::nothrow]] bool skylight_space_level(int32_t connection, uint64_t space_id, skylight_space_backend backend, int32_t* CF_NOESCAPE out_level)
    CF_SWIFT_NAME(skyLightSpaceLevel(connection:space:backend:level:));

[[gnu::nothrow]] CGError skylight_membership_change(int32_t connection,
    const CGWindowID* __counted_by(window_count) _Nullable CF_NOESCAPE window_ids,
    size_t window_count,
    const uint64_t* __counted_by(space_count) _Nullable CF_NOESCAPE space_ids,
    size_t space_count,
    skylight_space_membership membership,
    skylight_space_backend backend) CF_SWIFT_NAME(changeSkyLightMembership(connection:windows:windowCount:spaces:spaceCount:membership:backend:));

[[gnu::nothrow]] CGError skylight_display_space_set(int32_t connection, CFStringRef display_identifier, uint64_t space_id) CF_SWIFT_NAME(setSkyLightCurrentSpace(connection:display:space:));

[[gnu::nothrow]] CGError skylight_spaces_visibility_set(int32_t connection, const uint64_t* __counted_by(count) _Nullable CF_NOESCAPE space_ids, size_t count, bool visible)
    CF_SWIFT_NAME(setSkyLightSpacesVisibility(connection:spaces:count:visible:));

CF_IMPLICIT_BRIDGING_DISABLED
CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
