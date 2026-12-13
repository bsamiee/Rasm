#pragma once

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreFoundation/CFUUID.h>
#include <CoreGraphics/CGError.h>
#include <CoreGraphics/CGEventTypes.h>
#include <CoreGraphics/CGImage.h>
#include <MacTypes.h>
#include <ptrcheck.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "weak_symbol.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin
CF_IMPLICIT_BRIDGING_ENABLED

// --- [TYPES] ---------------------------------------------------------------------------

typedef const struct CF_BRIDGED_TYPE(id) sls_transaction* sls_transaction_ref CF_SWIFT_NAME(SLSTransaction);
typedef const struct CF_BRIDGED_TYPE(id) cgs_region* cgs_region_ref CF_SWIFT_NAME(CGSRegion);
typedef const struct CF_BRIDGED_TYPE(id) sls_window_query_result* sls_window_query_result_ref CF_SWIFT_NAME(SLSWindowQueryResult);
typedef const struct CF_BRIDGED_TYPE(id) sls_window_iterator* sls_window_iterator_ref CF_SWIFT_NAME(SLSWindowIterator);
typedef const struct CF_BRIDGED_TYPE(id) sls_managed_display_iterator* sls_managed_display_iterator_ref CF_SWIFT_NAME(SLSManagedDisplayIterator);
typedef const struct CF_BRIDGED_TYPE(id) sls_space_iterator* sls_space_iterator_ref CF_SWIFT_NAME(SLSSpaceIterator);
typedef void (*sls_connection_notify_proc)(uint32_t notification, const void* __sized_by_or_null(length) _Nullable CF_NOESCAPE data, size_t length, void* _Nullable context, int32_t connection)
    CF_SWIFT_NAME(SLSConnectionNotifyProc);
typedef CGError (*sls_connection_notify_proc_registration)(int32_t connection, sls_connection_notify_proc proc, uint32_t notification, void* _Nullable context)
    CF_SWIFT_NAME(SLSConnectionNotifyProcRegistration);

typedef enum [[clang::flag_enum, clang::enum_extensibility(open)]] CF_SWIFT_NAME(SLSApplicationResponsiveness) sls_application_responsiveness : uint32_t {
    sls_application_responsiveness_unresponsive CF_SWIFT_NAME(unresponsive) = 1U << 1U,
} sls_application_responsiveness;

typedef enum __attribute__((enum_extensibility(open), swift_name("SkyLightSpaceBackend"))) skylight_space_backend : uint8_t {
    skylight_space_backend_native,
    skylight_space_backend_fallback,
    skylight_space_backend_preferred,
} skylight_space_backend;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct __attribute__((swift_attr("~Copyable"), swift_attr("destroy:__skylight_unmanaged_space_destroy"))) CF_SWIFT_NAME(SkyLightUnmanagedSpace) skylight_unmanaged_space {
    uint64_t space_id CF_SWIFT_NAME(id);
    int32_t connection;
    bool bridged;
} skylight_unmanaged_space;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONNECTIONS]

SPI_WEAK_FUNCTION(int32_t, SLSMainConnectionID, void);
SPI_WEAK_FUNCTION(CGError, SLSNewConnection, int32_t options, int32_t* connection);
SPI_WEAK_FUNCTION(void, SLSReleaseConnection, int32_t connection);
SPI_WEAK_FUNCTION(CGError, SLSConnectionGetPIDAndVersion, int32_t connection, int32_t* pid, uint32_t* version);
SPI_WEAK_FUNCTION(CGError, CGSNewRegionWithRect, const CGRect* rect, cgs_region_ref _Nullable CF_RETURNS_RETAINED* region);
SPI_WEAK_FUNCTION(CGError, SLSNewWindow, int32_t connection, int32_t backing, float origin_x, float origin_y, cgs_region_ref region, uint32_t* window);
SPI_WEAK_FUNCTION(void, SLSReleaseWindow, int32_t connection, uint32_t window);
SPI_WEAK_FUNCTION(CGError, SLSSetWindowProperty, int32_t connection, uint32_t window, CFStringRef property, CFTypeRef value);

// --- [TRANSACTIONS]

SPI_WEAK_FUNCTION(CF_RETURNS_RETAINED sls_transaction_ref _Nullable, SLSTransactionCreate, int32_t connection);
SPI_WEAK_FUNCTION(CGError, SLSTransactionCommit, sls_transaction_ref transaction, int32_t synchronous);
SPI_WEAK_FUNCTION(void, SLSTransactionSetWindowAlpha, sls_transaction_ref transaction, uint32_t window, float alpha);
SPI_WEAK_FUNCTION(void, SLSTransactionSetWindowTransform, sls_transaction_ref transaction, uint32_t window, int32_t unused, int32_t flags, const CGAffineTransform* transform);
SPI_WEAK_FUNCTION(void, SLSTransactionOrderWindow, sls_transaction_ref transaction, uint32_t window, int32_t mode, uint32_t relative);
SPI_WEAK_FUNCTION(void, SLSTransactionSetWindowShape, sls_transaction_ref transaction, uint32_t window, cgs_region_ref shape);
SPI_WEAK_FUNCTION(void, SLSTransactionSetWindowCornerRadius, sls_transaction_ref transaction, uint32_t window, double radius);
SPI_WEAK_FUNCTION(void, SLSTransactionSetWindowLevel, sls_transaction_ref transaction, uint32_t window, int32_t level);

// --- [EVENTS]

SPI_WEAK_FUNCTION(CGError, SLSRegisterConnectionNotifyProc, int32_t connection, sls_connection_notify_proc proc, uint32_t notification, void* _Nullable context);
SPI_WEAK_FUNCTION(CGError, SLSRemoveConnectionNotifyProc, int32_t connection, sls_connection_notify_proc proc, uint32_t notification, void* _Nullable context);
SPI_WEAK_FUNCTION(CGError, SLSRequestNotificationsForWindows, int32_t connection, const uint32_t* __counted_by(count) CF_NOESCAPE windows, int32_t count);
SPI_WEAK_FUNCTION(void, SLEventSetWindowLocation, CGEventRef event, CGPoint location);
SPI_WEAK_FUNCTION(const void* _Nullable, SLEventRecordPointer, CGEventRef event);
SPI_WEAK_FUNCTION(CGError, SLPSPostEventRecordTo, const ProcessSerialNumber* psn, const void* record);
[[gnu::nothrow]] bool skylight_event_authenticate(CGEventRef event, int32_t pid, uint32_t version) CF_SWIFT_NAME(authenticateSkyLightEvent(_:pid:version:));

// --- [PROCESSES]

SPI_WEAK_FUNCTION(bool, SLPSFindProcessByPID, pid_t pid, ProcessSerialNumber* psn);
SPI_WEAK_FUNCTION(CGError, SLPSGetFrontProcess, ProcessSerialNumber* psn);
SPI_WEAK_FUNCTION(CGError, SLPSGetKeyFocusProcess, ProcessSerialNumber* psn, uint8_t* flag);
[[clang::weak_import, gnu::nothrow]] CF_REFINED_FOR_SWIFT CGError slps_set_front_process_with_options(const ProcessSerialNumber* psn, uint32_t window_id, uint32_t options) __asm__(
    "__SLPSSetFrontProcessWithOptions");
static __typeof__(&slps_set_front_process_with_options) _Nullable const spi_weak_slps_set_front_process_with_options CF_SWIFT_NAME(_SLPSSetFrontProcessWithOptions) = &slps_set_front_process_with_options;
SPI_WEAK_FUNCTION(CGError, SLPSAddToPermittedFrontPSNList, const ProcessSerialNumber* psn);
SPI_WEAK_FUNCTION(CGError, SLPSRemoveFromPermittedFrontPSNList, const ProcessSerialNumber* psn);
SPI_WEAK_FUNCTION(CGError, SLSGetConnectionIDForPSN, int32_t connection, const ProcessSerialNumber* psn, int32_t* owner);
SPI_WEAK_FUNCTION(CGError, SLSEventAppUnresponsiveStatus, int32_t connection, const ProcessSerialNumber* psn, double* _Nullable seconds, sls_application_responsiveness* _Nullable flags);

// --- [HOT_KEYS]

SPI_WEAK_FUNCTION(bool, CGSIsSymbolicHotKeyEnabled, uint32_t hot_key);
SPI_WEAK_FUNCTION(CGError, CGSSetSymbolicHotKeyEnabled, uint32_t hot_key, bool enabled);

// --- [CURSOR]

SPI_WEAK_FUNCTION(int32_t, SLSCurrentCursorSeed, void);
SPI_WEAK_FUNCTION(CGError, SLSGetCurrentCursorLocation, int32_t connection, CGPoint* location);
SPI_WEAK_FUNCTION(CGError, SLSWarpCursorPosition, int32_t connection, CGPoint location);
SPI_WEAK_FUNCTION(CGError, SLSGetCursorScale, int32_t connection, float* scale);
SPI_WEAK_FUNCTION(const char* _Nullable, SLSCursorNameForSystemCursor, int32_t cursor);
SPI_WEAK_FUNCTION(CGError, SLSGetGlobalCursorDataSize, int32_t connection, int32_t* length);
SPI_WEAK_FUNCTION(CGError,
    SLSGetGlobalCursorData,
    int32_t connection,
    void* _Nullable data,
    int32_t* length,
    int32_t* _Nullable row_bytes,
    CGRect* bounds,
    CGPoint* hot_spot,
    int32_t* _Nullable depth,
    int32_t* _Nullable components,
    int32_t* _Nullable bits);
SPI_WEAK_FUNCTION(CGError, SLSGetSystemDefinedCursorDataSize, int32_t connection, int32_t cursor, int32_t* length);
SPI_WEAK_FUNCTION(CGError,
    SLSGetSystemDefinedCursorData,
    int32_t connection,
    int32_t cursor,
    void* _Nullable data,
    int32_t* length,
    int32_t* _Nullable row_bytes,
    CGRect* bounds,
    CGPoint* hot_spot,
    int32_t* _Nullable depth,
    int32_t* _Nullable components,
    int32_t* _Nullable bits);
SPI_WEAK_FUNCTION(CGError, CoreCursorGetDataSize, int32_t connection, int32_t cursor, int32_t* length);
SPI_WEAK_FUNCTION(CGError,
    CoreCursorGetData,
    int32_t connection,
    int32_t cursor,
    void* _Nullable data,
    int32_t* length,
    int32_t* _Nullable row_bytes,
    CGSize* size,
    CGPoint* _Nullable hot_spot,
    int32_t* _Nullable depth,
    int32_t* _Nullable components,
    int32_t* _Nullable bits,
    int32_t* frames,
    int32_t* duration);

// --- [WINDOWS]

SPI_WEAK_FUNCTION(CF_RETURNS_RETAINED sls_window_query_result_ref _Nullable, SLSWindowQueryWindows, int32_t connection, CFArrayRef window_ids, uint64_t options);
SPI_WEAK_FUNCTION(CF_RETURNS_RETAINED sls_window_iterator_ref _Nullable, SLSWindowQueryResultCopyWindows, sls_window_query_result_ref result);
SPI_WEAK_FUNCTION(bool, SLSWindowIteratorAdvance, sls_window_iterator_ref iterator);
SPI_WEAK_FUNCTION(uint32_t, SLSWindowIteratorGetWindowID, sls_window_iterator_ref iterator);
SPI_WEAK_FUNCTION(uint32_t, SLSWindowIteratorGetParentID, sls_window_iterator_ref iterator);
SPI_WEAK_FUNCTION(int32_t, SLSWindowIteratorGetPID, sls_window_iterator_ref iterator);
SPI_WEAK_FUNCTION(int32_t, SLSWindowIteratorGetOwner, sls_window_iterator_ref iterator);
SPI_WEAK_FUNCTION(int32_t, SLSWindowIteratorGetLevel, sls_window_iterator_ref iterator);
SPI_WEAK_FUNCTION(CGRect, SLSWindowIteratorGetBounds, sls_window_iterator_ref iterator);
SPI_WEAK_FUNCTION(uint32_t, SLSWindowIteratorGetAttributes, sls_window_iterator_ref iterator);
SPI_WEAK_FUNCTION(float, SLSWindowIteratorGetAlpha, sls_window_iterator_ref iterator);
SPI_WEAK_FUNCTION(uint64_t, SLSWindowIteratorGetTags, sls_window_iterator_ref iterator);
SPI_WEAK_FUNCTION(CF_RETURNS_RETAINED CFStringRef _Nullable, SLSWindowIteratorCopyTitle, sls_window_iterator_ref iterator);
SPI_WEAK_FUNCTION(CF_RETURNS_RETAINED CFArrayRef _Nullable, SLSWindowIteratorGetResolvedCornerRadii, sls_window_iterator_ref iterator);
SPI_WEAK_FUNCTION(CF_RETURNS_RETAINED sls_space_iterator_ref _Nullable, SLSWindowIteratorCopySpaces, sls_window_iterator_ref iterator);
SPI_WEAK_FUNCTION(CGError, SLSFindWindowAndOwner, int32_t connection, int32_t zero, int32_t one, int32_t other, const CGPoint* screen, CGPoint* local, uint32_t* window_id, int32_t* owner);
SPI_WEAK_FUNCTION(CGError, SLSFindWindowByGeometry, int32_t connection, int32_t zero, int32_t one, int32_t other, const CGPoint* screen, CGPoint* local, uint32_t* window_id, int32_t* _Nullable owner);
SPI_WEAK_FUNCTION(CF_RETURNS_RETAINED CFArrayRef _Nullable, SLSHWCaptureWindowList, int32_t connection, const uint32_t* __counted_by(count) CF_NOESCAPE windows, int32_t count, uint32_t options);
SPI_WEAK_FUNCTION(void, CGImageSetCachingFlags, CGImageRef image, uint32_t flags);

// --- [SPACES]

SPI_WEAK_FUNCTION(CF_RETURNS_RETAINED sls_managed_display_iterator_ref _Nullable, SLSWindowQueryResultCopyManagedDisplays, sls_window_query_result_ref result);
SPI_WEAK_FUNCTION(bool, SLSManagedDisplayIteratorAdvance, sls_managed_display_iterator_ref iterator);
SPI_WEAK_FUNCTION(CFUUIDBytes, SLSManagedDisplayIteratorGetUUIDBytes, sls_managed_display_iterator_ref iterator);
SPI_WEAK_FUNCTION(CF_RETURNS_RETAINED sls_space_iterator_ref _Nullable, SLSManagedDisplayIteratorCopyManagedSpaces, sls_managed_display_iterator_ref iterator);
SPI_WEAK_FUNCTION(bool, SLSSpaceIteratorAdvance, sls_space_iterator_ref iterator);
SPI_WEAK_FUNCTION(uint64_t, SLSSpaceIteratorGetSpaceID, sls_space_iterator_ref iterator);
SPI_WEAK_FUNCTION(uint32_t, SLSSpaceIteratorGetType, sls_space_iterator_ref iterator);
SPI_WEAK_FUNCTION(uint64_t, SLSSpaceIteratorGetAttributes, sls_space_iterator_ref iterator);
SPI_WEAK_FUNCTION(uint64_t, SLSManagedDisplayGetCurrentSpace, int32_t connection, CFStringRef display_identifier);
SPI_WEAK_FUNCTION(bool, SLSManagedDisplayIsAnimating, int32_t connection, CFStringRef display_identifier);
[[gnu::nothrow]] bool skylight_unmanaged_space_is_available(int32_t connection) CF_SWIFT_NAME(SkyLightUnmanagedSpace.isAvailable(on:));
[[gnu::nothrow]] CGError skylight_unmanaged_space_create(int32_t connection, uint32_t options, int32_t level, CFStringRef _Nullable recovery_name, skylight_unmanaged_space* out_space)
    CF_SWIFT_NAME(SkyLightUnmanagedSpace.create(connection:options:level:recoveryName:space:));
[[gnu::nothrow]] void skylight_unmanaged_space_destroy(skylight_unmanaged_space space) CF_REFINED_FOR_SWIFT;
[[gnu::nothrow]] CGError skylight_park_space_destroy(int32_t connection, uint64_t space_id, skylight_space_backend backend, CFStringRef recovery_name)
    CF_SWIFT_NAME(destroySkyLightParkingSpace(connection:space:backend:recoveryName:));
[[gnu::nothrow]] CF_RETURNS_RETAINED CFStringRef _Nullable skylight_space_name_copy(int32_t connection, uint64_t space_id, skylight_space_backend backend)
    CF_SWIFT_NAME(copySkyLightSpaceName(connection:space:backend:));
[[gnu::nothrow]] CGError skylight_space_exists(int32_t connection, uint64_t space_id, skylight_space_backend backend, bool* out_exists) CF_SWIFT_NAME(skyLightSpaceExists(on:space:backend:exists:));
[[gnu::nothrow]] bool skylight_space_add_windows(
    int32_t connection, uint64_t space_id, const uint32_t* __counted_by(count) CF_NOESCAPE window_ids, size_t count, uint32_t options, skylight_space_backend backend)
    CF_SWIFT_NAME(moveSkyLightWindows(connection:to:windows:count:options:backend:));
[[gnu::nothrow]] bool skylight_spaces_remove_windows(int32_t connection,
    const uint32_t* __counted_by(window_count) CF_NOESCAPE window_ids,
    size_t window_count,
    const uint64_t* __counted_by(space_count) CF_NOESCAPE space_ids,
    size_t space_count,
    skylight_space_backend backend) CF_SWIFT_NAME(removeSkyLightWindows(connection:windows:windowCount:from:spaceCount:backend:));
[[gnu::nothrow]] bool skylight_display_space_set(int32_t connection, CFStringRef display_uuid, uint64_t space_id) CF_SWIFT_NAME(setSkyLightCurrentSpace(connection:display:space:));
[[gnu::nothrow]] bool skylight_spaces_visibility_set(int32_t connection, const uint64_t* __counted_by(count) CF_NOESCAPE space_ids, size_t count, bool visible)
    CF_SWIFT_NAME(setSkyLightSpacesVisibility(connection:spaces:count:visible:));
[[gnu::nothrow]] CFArrayRef _Nullable skylight_window_spaces_copy(
    int32_t connection, const uint32_t* __counted_by(count) CF_NOESCAPE window_ids, size_t count, uint32_t options, skylight_space_backend backend) CF_RETURNS_RETAINED
    CF_SWIFT_NAME(copySkyLightWindowSpaces(connection:windows:count:options:backend:));

CF_IMPLICIT_BRIDGING_DISABLED
#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
