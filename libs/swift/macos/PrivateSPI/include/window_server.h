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

[[clang::weak_import, gnu::nothrow]] int32_t SLSMainConnectionID(void);
[[clang::weak_import, gnu::nothrow]] CGError SLSNewConnection(int32_t options, int32_t* connection);
[[clang::weak_import, gnu::nothrow]] void SLSReleaseConnection(int32_t connection);
[[clang::weak_import, gnu::nothrow]] CGError SLSConnectionGetPIDAndVersion(int32_t connection, int32_t* pid, uint32_t* version);
[[clang::weak_import, gnu::nothrow]] CGError CGSNewRegionWithRect(const CGRect* rect, CGSRegionRef _Nullable CF_RETURNS_RETAINED* region);
[[clang::weak_import, gnu::nothrow]] CGError SLSNewWindow(int32_t connection, int32_t backing, float x, float y, CGSRegionRef region, uint32_t* window);
[[clang::weak_import, gnu::nothrow]] void SLSReleaseWindow(int32_t connection, uint32_t window);
[[clang::weak_import, gnu::nothrow]] CGError SLSSetWindowProperty(int32_t connection, uint32_t window, CFStringRef property, CFTypeRef value);

// --- [TRANSACTIONS]

[[clang::weak_import, gnu::nothrow]] SLSTransactionRef _Nullable SLSTransactionCreate(int32_t connection);
[[clang::weak_import, gnu::nothrow]] CGError SLSTransactionCommit(SLSTransactionRef transaction, int32_t synchronous);
[[clang::weak_import, gnu::nothrow]] void SLSTransactionSetWindowAlpha(SLSTransactionRef transaction, uint32_t window, float alpha);
[[clang::weak_import, gnu::nothrow]] void SLSTransactionSetWindowTransform(SLSTransactionRef transaction, uint32_t window, int32_t unused, int32_t flags, const CGAffineTransform* transform);
[[clang::weak_import, gnu::nothrow]] void SLSTransactionOrderWindow(SLSTransactionRef transaction, uint32_t window, int32_t mode, uint32_t relative);
[[clang::weak_import, gnu::nothrow]] void SLSTransactionSetWindowShape(SLSTransactionRef transaction, uint32_t window, CGSRegionRef shape);
[[clang::weak_import, gnu::nothrow]] void SLSTransactionSetWindowCornerRadius(SLSTransactionRef transaction, uint32_t window, double radius);
[[clang::weak_import, gnu::nothrow]] void SLSTransactionSetWindowLevel(SLSTransactionRef transaction, uint32_t window, int32_t level);

// --- [EVENTS]

[[clang::weak_import, gnu::nothrow]] CGError SLSRegisterConnectionNotifyProc(int32_t connection, SLSConnectionNotifyProc proc, uint32_t notification, void* _Nullable context);
[[clang::weak_import, gnu::nothrow]] CGError SLSRemoveConnectionNotifyProc(int32_t connection, SLSConnectionNotifyProc proc, uint32_t notification, void* _Nullable context);
[[clang::weak_import, gnu::nothrow]] CGError SLSRequestNotificationsForWindows(int32_t connection, const uint32_t* __counted_by(count) CF_NOESCAPE windows, int32_t count);
[[clang::weak_import, gnu::nothrow]] void SLEventSetWindowLocation(CGEventRef event, CGPoint location);
[[clang::weak_import, gnu::nothrow]] const void* _Nullable SLEventRecordPointer(CGEventRef event);
[[clang::weak_import, gnu::nothrow]] CGError SLPSPostEventRecordTo(const ProcessSerialNumber* psn, const void* record);
[[gnu::nothrow]] bool rasm_sls_event_authenticate(CGEventRef event, int32_t pid, uint32_t version);

// --- [PROCESSES]

[[clang::weak_import, gnu::nothrow]] bool SLPSFindProcessByPID(pid_t pid, ProcessSerialNumber* psn);
[[clang::weak_import, gnu::nothrow]] CGError SLPSGetFrontProcess(ProcessSerialNumber* psn);
[[clang::weak_import, gnu::nothrow]] CGError SLPSGetKeyFocusProcess(ProcessSerialNumber* psn, uint8_t* flag);
[[clang::weak_import, gnu::nothrow]] CGError _SLPSSetFrontProcessWithOptions(const ProcessSerialNumber* psn, uint32_t window_id, uint32_t options);
[[clang::weak_import, gnu::nothrow]] CGError SLPSAddToPermittedFrontPSNList(const ProcessSerialNumber* psn);
[[clang::weak_import, gnu::nothrow]] CGError SLPSRemoveFromPermittedFrontPSNList(const ProcessSerialNumber* psn);
[[clang::weak_import, gnu::nothrow]] CGError SLSGetConnectionIDForPSN(int32_t connection, const ProcessSerialNumber* psn, int32_t* owner);
[[clang::weak_import, gnu::nothrow]] CGError
SLSEventAppUnresponsiveStatus(int32_t connection, const ProcessSerialNumber* psn, double* _Nullable seconds, SLSApplicationResponsiveness* _Nullable flags);
[[clang::weak_import, gnu::nothrow]] bool CGSIsSymbolicHotKeyEnabled(uint32_t hot_key);
[[clang::weak_import, gnu::nothrow]] CGError CGSSetSymbolicHotKeyEnabled(uint32_t hot_key, bool enabled);

// --- [CURSOR]

[[clang::weak_import, gnu::nothrow]] int32_t SLSCurrentCursorSeed(void);
[[clang::weak_import, gnu::nothrow]] CGError SLSGetCurrentCursorLocation(int32_t connection, CGPoint* location);
[[clang::weak_import, gnu::nothrow]] CGError SLSWarpCursorPosition(int32_t connection, CGPoint location);
[[clang::weak_import, gnu::nothrow]] CGError SLSGetCursorScale(int32_t connection, float* scale);
[[clang::weak_import, gnu::nothrow]] const char* _Nullable SLSCursorNameForSystemCursor(int32_t cursor);
[[clang::weak_import, gnu::nothrow]] CGError SLSGetGlobalCursorDataSize(int32_t connection, int32_t* length);
[[clang::weak_import, gnu::nothrow]] CGError SLSGetGlobalCursorData(int32_t connection,
                                                                    void* _Nullable data,
                                                                    int32_t* length,
                                                                    int32_t* _Nullable row_bytes,
                                                                    CGRect* bounds,
                                                                    CGPoint* hot_spot,
                                                                    int32_t* _Nullable depth,
                                                                    int32_t* _Nullable components,
                                                                    int32_t* _Nullable bits);
[[clang::weak_import, gnu::nothrow]] CGError SLSGetSystemDefinedCursorDataSize(int32_t connection, int32_t cursor, int32_t* length);
[[clang::weak_import, gnu::nothrow]] CGError SLSGetSystemDefinedCursorData(int32_t connection,
                                                                           int32_t cursor,
                                                                           void* _Nullable data,
                                                                           int32_t* length,
                                                                           int32_t* _Nullable row_bytes,
                                                                           CGRect* bounds,
                                                                           CGPoint* hot_spot,
                                                                           int32_t* _Nullable depth,
                                                                           int32_t* _Nullable components,
                                                                           int32_t* _Nullable bits);
[[clang::weak_import, gnu::nothrow]] CGError CoreCursorGetDataSize(int32_t connection, int32_t cursor, int32_t* length);
[[clang::weak_import, gnu::nothrow]] CGError CoreCursorGetData(int32_t connection,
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

[[clang::weak_import, gnu::nothrow]] SLSWindowQueryResultRef _Nullable SLSWindowQueryWindows(int32_t connection, CFArrayRef window_ids, uint64_t options) CF_RETURNS_RETAINED;
[[clang::weak_import, gnu::nothrow]] SLSWindowIteratorRef _Nullable SLSWindowQueryResultCopyWindows(SLSWindowQueryResultRef result);
[[clang::weak_import, gnu::nothrow]] bool SLSWindowIteratorAdvance(SLSWindowIteratorRef iterator);
[[clang::weak_import, gnu::nothrow]] uint32_t SLSWindowIteratorGetWindowID(SLSWindowIteratorRef iterator);
[[clang::weak_import, gnu::nothrow]] uint32_t SLSWindowIteratorGetParentID(SLSWindowIteratorRef iterator);
[[clang::weak_import, gnu::nothrow]] int32_t SLSWindowIteratorGetPID(SLSWindowIteratorRef iterator);
[[clang::weak_import, gnu::nothrow]] int32_t SLSWindowIteratorGetOwner(SLSWindowIteratorRef iterator);
[[clang::weak_import, gnu::nothrow]] int32_t SLSWindowIteratorGetLevel(SLSWindowIteratorRef iterator);
[[clang::weak_import, gnu::nothrow]] CGRect SLSWindowIteratorGetBounds(SLSWindowIteratorRef iterator);
[[clang::weak_import, gnu::nothrow]] uint32_t SLSWindowIteratorGetAttributes(SLSWindowIteratorRef iterator);
[[clang::weak_import, gnu::nothrow]] float SLSWindowIteratorGetAlpha(SLSWindowIteratorRef iterator);
[[clang::weak_import, gnu::nothrow]] uint64_t SLSWindowIteratorGetTags(SLSWindowIteratorRef iterator);
[[clang::weak_import, gnu::nothrow]] CFStringRef _Nullable SLSWindowIteratorCopyTitle(SLSWindowIteratorRef iterator);
[[clang::weak_import, gnu::nothrow]] CFArrayRef _Nullable SLSWindowIteratorGetResolvedCornerRadii(SLSWindowIteratorRef iterator) CF_RETURNS_RETAINED;
[[clang::weak_import, gnu::nothrow]] SLSSpaceIteratorRef _Nullable SLSWindowIteratorCopySpaces(SLSWindowIteratorRef iterator);
[[clang::weak_import, gnu::nothrow]] CGError
SLSFindWindowAndOwner(int32_t connection, int32_t zero, int32_t one, int32_t other, const CGPoint* screen, CGPoint* local, uint32_t* window_id, int32_t* owner);
[[clang::weak_import, gnu::nothrow]] CGError
SLSFindWindowByGeometry(int32_t connection, int32_t zero, int32_t one, int32_t other, const CGPoint* screen, CGPoint* local, uint32_t* window_id, int32_t* _Nullable owner);
[[clang::weak_import,
  gnu::nothrow]] CFArrayRef _Nullable SLSHWCaptureWindowList(int32_t connection, const uint32_t* __counted_by(count) CF_NOESCAPE windows, int32_t count, uint32_t options) CF_RETURNS_RETAINED;
[[clang::weak_import, gnu::nothrow]] void CGImageSetCachingFlags(CGImageRef image, uint32_t flags);

// --- [SPACES]

[[clang::weak_import, gnu::nothrow]] SLSManagedDisplayIteratorRef _Nullable SLSWindowQueryResultCopyManagedDisplays(SLSWindowQueryResultRef result);
[[clang::weak_import, gnu::nothrow]] bool SLSManagedDisplayIteratorAdvance(SLSManagedDisplayIteratorRef iterator);
[[clang::weak_import, gnu::nothrow]] CFUUIDBytes SLSManagedDisplayIteratorGetUUIDBytes(SLSManagedDisplayIteratorRef iterator);
[[clang::weak_import, gnu::nothrow]] SLSSpaceIteratorRef _Nullable SLSManagedDisplayIteratorCopyManagedSpaces(SLSManagedDisplayIteratorRef iterator);
[[clang::weak_import, gnu::nothrow]] bool SLSSpaceIteratorAdvance(SLSSpaceIteratorRef iterator);
[[clang::weak_import, gnu::nothrow]] uint64_t SLSSpaceIteratorGetSpaceID(SLSSpaceIteratorRef iterator);
[[clang::weak_import, gnu::nothrow]] uint32_t SLSSpaceIteratorGetType(SLSSpaceIteratorRef iterator);
[[clang::weak_import, gnu::nothrow]] uint64_t SLSSpaceIteratorGetAttributes(SLSSpaceIteratorRef iterator);
[[gnu::nothrow]] bool rasm_sls_spaces_available_check(void);
[[gnu::nothrow]] CGError rasm_sls_unmanaged_space_create(int32_t connection, uint32_t options, int32_t level, rasm_sls_unmanaged_space* out_space);
[[gnu::nothrow]] void rasm_sls_unmanaged_space_destroy(rasm_sls_unmanaged_space space) CF_REFINED_FOR_SWIFT;
[[gnu::nothrow]] CGError rasm_sls_space_destroy(int32_t connection, uint64_t space_id);
[[gnu::nothrow]] bool rasm_sls_space_windows_add_and_remove(int32_t connection, uint64_t space_id, const uint32_t* __counted_by(count) CF_NOESCAPE window_ids, size_t count, uint32_t options);
[[gnu::nothrow]] bool rasm_sls_space_windows_move(int32_t connection, const uint32_t* __counted_by(count) CF_NOESCAPE window_ids, size_t count, uint64_t space_id);
[[gnu::nothrow]] bool rasm_sls_space_windows_remove(
    int32_t connection, const uint32_t* __counted_by(count) CF_NOESCAPE window_ids, size_t count, const uint64_t* __counted_by(space_count) CF_NOESCAPE space_ids, size_t space_count);
[[gnu::nothrow]] bool rasm_sls_managed_display_space_set(int32_t connection, CFStringRef display_uuid, uint64_t space_id);
[[gnu::nothrow]] bool rasm_sls_spaces_visibility_set(int32_t connection, const uint64_t* __counted_by(count) CF_NOESCAPE space_ids, size_t count, bool visible);
[[gnu::nothrow]] CFArrayRef _Nullable rasm_sls_window_spaces_copy(int32_t connection, const uint32_t* __counted_by(count) CF_NOESCAPE window_ids, size_t count, uint32_t options);

CF_IMPLICIT_BRIDGING_DISABLED
#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
