#pragma once

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreFoundation/CFString.h>
#include <CoreFoundation/CFUUID.h>
#include <CoreGraphics/CGError.h>
#include <CoreGraphics/CGEventTypes.h>
#include <CoreGraphics/CGImage.h>
#include <MacTypes.h>
#include <ptrcheck.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

#include "weak_symbol.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin
CF_IMPLICIT_BRIDGING_ENABLED

// --- [TYPES] ---------------------------------------------------------------------------

typedef const struct CF_BRIDGED_TYPE(id) SLSTransactionObject* SLSTransactionRef;
typedef const struct CF_BRIDGED_TYPE(id) CGSRegionObject* CGSRegionRef;
typedef const struct CF_BRIDGED_TYPE(id) SLSWindowQueryResultObject* SLSWindowQueryResultRef;
typedef const struct CF_BRIDGED_TYPE(id) SLSWindowIteratorObject* SLSWindowIteratorRef;
typedef const struct CF_BRIDGED_TYPE(id) SLSManagedDisplayIteratorObject* SLSManagedDisplayIteratorRef;
typedef const struct CF_BRIDGED_TYPE(id) SLSSpaceIteratorObject* SLSSpaceIteratorRef;
typedef void (*SLSConnectionNotifyProc)(uint32_t notification, const void* _Nullable data, size_t length, void* _Nullable context, int32_t connection);

typedef CF_OPTIONS(uint32_t, SLSApplicationResponsiveness) {
    kSLSApplicationResponsivenessUnresponsive = 1U << 1U,
};

// --- [MODELS] --------------------------------------------------------------------------

typedef struct __attribute__((swift_attr("~Copyable"), swift_attr("destroy:__rasm_sls_unmanaged_space_destroy"))) rasm_sls_unmanaged_space {
    uint64_t space_id;
    int32_t connection;
} rasm_sls_unmanaged_space;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONNECTIONS]

RASM_SPI(int32_t, SLSMainConnectionID, void);
RASM_SPI(CGError, SLSNewConnection, int32_t options, int32_t* connection);
RASM_SPI(void, SLSReleaseConnection, int32_t connection);
RASM_SPI(CGError, SLSConnectionGetPIDAndVersion, int32_t connection, int32_t* pid, uint32_t* version);
RASM_SPI(CGError, CGSNewRegionWithRect, const CGRect* rect, CGSRegionRef _Nullable CF_RETURNS_RETAINED* region);
RASM_SPI(CGError, SLSNewWindow, int32_t connection, int32_t backing, float x, float y, CGSRegionRef region, uint32_t* window);
RASM_SPI(void, SLSReleaseWindow, int32_t connection, uint32_t window);
RASM_SPI(CGError, SLSSetWindowProperty, int32_t connection, uint32_t window, CFStringRef property, CFTypeRef value);

// --- [TRANSACTIONS]

RASM_SPI(SLSTransactionRef _Nullable, SLSTransactionCreate, int32_t connection);
RASM_SPI(CGError, SLSTransactionCommit, SLSTransactionRef transaction, int32_t synchronous);
RASM_SPI(void, SLSTransactionSetWindowAlpha, SLSTransactionRef transaction, uint32_t window, float alpha);
RASM_SPI(void, SLSTransactionSetWindowTransform, SLSTransactionRef transaction, uint32_t window, int32_t unused, int32_t flags, const CGAffineTransform* transform);
RASM_SPI(void, SLSTransactionOrderWindow, SLSTransactionRef transaction, uint32_t window, int32_t mode, uint32_t relative);
RASM_SPI(void, SLSTransactionSetWindowShape, SLSTransactionRef transaction, uint32_t window, CGSRegionRef shape);
RASM_SPI(void, SLSTransactionSetWindowCornerRadius, SLSTransactionRef transaction, uint32_t window, double radius);
RASM_SPI(void, SLSTransactionSetWindowLevel, SLSTransactionRef transaction, uint32_t window, int32_t level);

// --- [EVENTS]

RASM_SPI(CGError, SLSRegisterConnectionNotifyProc, int32_t connection, SLSConnectionNotifyProc proc, uint32_t notification, void* _Nullable context);
RASM_SPI(CGError, SLSRemoveConnectionNotifyProc, int32_t connection, SLSConnectionNotifyProc proc, uint32_t notification, void* _Nullable context);
RASM_SPI(CGError, SLSRequestNotificationsForWindows, int32_t connection, const uint32_t* __counted_by(count) CF_NOESCAPE windows, int32_t count);
RASM_SPI(void, SLEventSetWindowLocation, CGEventRef event, CGPoint location);
RASM_SPI(const void* _Nullable, SLEventRecordPointer, CGEventRef event);
RASM_SPI(CGError, SLPSPostEventRecordTo, const ProcessSerialNumber* psn, const void* record);
[[gnu::nothrow]] bool rasm_sls_event_authenticate(CGEventRef event, int32_t pid, uint32_t version);

// --- [PROCESSES]

RASM_SPI(bool, SLPSFindProcessByPID, pid_t pid, ProcessSerialNumber* psn);
RASM_SPI(CGError, SLPSGetFrontProcess, ProcessSerialNumber* psn);
RASM_SPI(CGError, SLPSGetKeyFocusProcess, ProcessSerialNumber* psn, uint8_t* flag);
RASM_SPI(CGError, _SLPSSetFrontProcessWithOptions, const ProcessSerialNumber* psn, uint32_t window_id, uint32_t options);
RASM_SPI(CGError, SLPSAddToPermittedFrontPSNList, const ProcessSerialNumber* psn);
RASM_SPI(CGError, SLPSRemoveFromPermittedFrontPSNList, const ProcessSerialNumber* psn);
RASM_SPI(CGError, SLSGetConnectionIDForPSN, int32_t connection, const ProcessSerialNumber* psn, int32_t* owner);
RASM_SPI(CGError, SLSEventAppUnresponsiveStatus, int32_t connection, const ProcessSerialNumber* psn, double* _Nullable seconds, SLSApplicationResponsiveness* _Nullable flags);

// --- [HOT_KEYS]

[[gnu::nothrow]] bool rasm_sls_symbolic_hot_key_enabled(uint32_t hot_key);
[[gnu::nothrow]] CGError rasm_sls_symbolic_hot_key_enabled_set(uint32_t hot_key, bool enabled);

// --- [CURSOR]

RASM_SPI(int32_t, SLSCurrentCursorSeed, void);
RASM_SPI(CGError, SLSGetCurrentCursorLocation, int32_t connection, CGPoint* location);
RASM_SPI(CGError, SLSWarpCursorPosition, int32_t connection, CGPoint location);
RASM_SPI(CGError, SLSGetCursorScale, int32_t connection, float* scale);
RASM_SPI(const char* _Nullable, SLSCursorNameForSystemCursor, int32_t cursor);
RASM_SPI(CGError, SLSGetGlobalCursorDataSize, int32_t connection, int32_t* length);
RASM_SPI(CGError,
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
RASM_SPI(CGError, SLSGetSystemDefinedCursorDataSize, int32_t connection, int32_t cursor, int32_t* length);
RASM_SPI(CGError,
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
RASM_SPI(CGError, CoreCursorGetDataSize, int32_t connection, int32_t cursor, int32_t* length);
RASM_SPI(CGError,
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

RASM_SPI(CF_RETURNS_RETAINED SLSWindowQueryResultRef _Nullable, SLSWindowQueryWindows, int32_t connection, CFArrayRef window_ids, uint64_t options);
RASM_SPI(SLSWindowIteratorRef _Nullable, SLSWindowQueryResultCopyWindows, SLSWindowQueryResultRef result);
RASM_SPI(bool, SLSWindowIteratorAdvance, SLSWindowIteratorRef iterator);
RASM_SPI(uint32_t, SLSWindowIteratorGetWindowID, SLSWindowIteratorRef iterator);
RASM_SPI(uint32_t, SLSWindowIteratorGetParentID, SLSWindowIteratorRef iterator);
RASM_SPI(int32_t, SLSWindowIteratorGetPID, SLSWindowIteratorRef iterator);
RASM_SPI(int32_t, SLSWindowIteratorGetOwner, SLSWindowIteratorRef iterator);
RASM_SPI(int32_t, SLSWindowIteratorGetLevel, SLSWindowIteratorRef iterator);
RASM_SPI(CGRect, SLSWindowIteratorGetBounds, SLSWindowIteratorRef iterator);
RASM_SPI(uint32_t, SLSWindowIteratorGetAttributes, SLSWindowIteratorRef iterator);
RASM_SPI(float, SLSWindowIteratorGetAlpha, SLSWindowIteratorRef iterator);
RASM_SPI(uint64_t, SLSWindowIteratorGetTags, SLSWindowIteratorRef iterator);
RASM_SPI(CFStringRef _Nullable, SLSWindowIteratorCopyTitle, SLSWindowIteratorRef iterator);
RASM_SPI(CF_RETURNS_RETAINED CFArrayRef _Nullable, SLSWindowIteratorGetResolvedCornerRadii, SLSWindowIteratorRef iterator);
RASM_SPI(SLSSpaceIteratorRef _Nullable, SLSWindowIteratorCopySpaces, SLSWindowIteratorRef iterator);
RASM_SPI(CGError, SLSFindWindowAndOwner, int32_t connection, int32_t zero, int32_t one, int32_t other, const CGPoint* screen, CGPoint* local, uint32_t* window_id, int32_t* owner);
RASM_SPI(CGError, SLSFindWindowByGeometry, int32_t connection, int32_t zero, int32_t one, int32_t other, const CGPoint* screen, CGPoint* local, uint32_t* window_id, int32_t* _Nullable owner);
RASM_SPI(CF_RETURNS_RETAINED CFArrayRef _Nullable, SLSHWCaptureWindowList, int32_t connection, const uint32_t* __counted_by(count) CF_NOESCAPE windows, int32_t count, uint32_t options);
RASM_SPI(void, CGImageSetCachingFlags, CGImageRef image, uint32_t flags);

// --- [SPACES]

RASM_SPI(SLSManagedDisplayIteratorRef _Nullable, SLSWindowQueryResultCopyManagedDisplays, SLSWindowQueryResultRef result);
RASM_SPI(bool, SLSManagedDisplayIteratorAdvance, SLSManagedDisplayIteratorRef iterator);
RASM_SPI(CFUUIDBytes, SLSManagedDisplayIteratorGetUUIDBytes, SLSManagedDisplayIteratorRef iterator);
RASM_SPI(SLSSpaceIteratorRef _Nullable, SLSManagedDisplayIteratorCopyManagedSpaces, SLSManagedDisplayIteratorRef iterator);
RASM_SPI(bool, SLSSpaceIteratorAdvance, SLSSpaceIteratorRef iterator);
RASM_SPI(uint64_t, SLSSpaceIteratorGetSpaceID, SLSSpaceIteratorRef iterator);
RASM_SPI(uint32_t, SLSSpaceIteratorGetType, SLSSpaceIteratorRef iterator);
RASM_SPI(uint64_t, SLSSpaceIteratorGetAttributes, SLSSpaceIteratorRef iterator);
[[gnu::nothrow]] CGError rasm_sls_unmanaged_space_create(int32_t connection, uint32_t options, int32_t level, rasm_sls_unmanaged_space* out_space);
[[gnu::nothrow]] CGError rasm_sls_space_create(int32_t connection, uint32_t options, int32_t level, uint64_t* out_space_id);
[[gnu::nothrow]] void rasm_sls_unmanaged_space_destroy(rasm_sls_unmanaged_space space) CF_REFINED_FOR_SWIFT;
[[gnu::nothrow]] CGError rasm_sls_space_destroy(int32_t connection, uint64_t space_id);
[[gnu::nothrow]] bool rasm_sls_space_windows_add_and_remove(int32_t connection, uint64_t space_id, const uint32_t* __counted_by(count) CF_NOESCAPE window_ids, size_t count, uint32_t options);
[[gnu::nothrow]] bool rasm_sls_managed_display_space_set(int32_t connection, CFStringRef display_uuid, uint64_t space_id);
[[gnu::nothrow]] bool rasm_sls_spaces_visibility_set(int32_t connection, const uint64_t* __counted_by(count) CF_NOESCAPE space_ids, size_t count, bool visible);
[[gnu::nothrow]] CFArrayRef _Nullable rasm_sls_window_spaces_copy(int32_t connection, const uint32_t* __counted_by(count) CF_NOESCAPE window_ids, size_t count, uint32_t options);

CF_IMPLICIT_BRIDGING_DISABLED
#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
