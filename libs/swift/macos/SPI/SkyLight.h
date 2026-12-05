#pragma once

#import <ApplicationServices/ApplicationServices.h>
#import <Foundation/Foundation.h>
#include <IOKit/hidsystem/IOLLEvent.h>
#include <mach/mach.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef CF_OPTIONS(uint32_t, SLSWindowCaptureOptions) {
    kSLSWindowCaptureBestResolution = 1U << 8,
    kSLSWindowCaptureIgnoreGlobalClipShape = 1U << 11,
};

typedef CF_OPTIONS(uint64_t, SLSWindowQueryOptions) {
    kSLSWindowQuerySpaces CF_SWIFT_NAME(spaces) = 1ULL << 2,
    kSLSWindowQueryManagedDisplays CF_SWIFT_NAME(managedDisplays) = 1ULL << 3,
};

typedef CF_OPTIONS(uint64_t, SLSWindowTags) {
    kSLSWindowTagMinimized CF_SWIFT_NAME(minimized) = 1ULL << 60,
};

typedef CF_OPTIONS(uint64_t, SLSSpaceAttributes) {
    kSLSSpaceOrderedIn CF_SWIFT_NAME(orderedIn) = 1ULL << 0,
};

typedef CF_OPTIONS(uint32_t, SLSApplicationResponsiveness) {
    kSLSApplicationUnresponsive CF_SWIFT_NAME(unresponsive) = 1U << 1,
};

typedef CF_ENUM(uint32_t, SLSWindowNotification) {
    kSLSNotificationWindowCreated CF_SWIFT_NAME(windowCreated) = 811,
    kSLSNotificationWindowDestroyed CF_SWIFT_NAME(windowDestroyed) = 804,
    kSLSNotificationWindowMoved CF_SWIFT_NAME(windowMoved) = 806,
    kSLSNotificationWindowResized CF_SWIFT_NAME(windowResized) = 807,
    kSLSNotificationWindowReordered CF_SWIFT_NAME(windowReordered) = 808,
    kSLSNotificationWindowShown CF_SWIFT_NAME(windowShown) = 815,
    kSLSNotificationWindowHidden CF_SWIFT_NAME(windowHidden) = 816,
    kSLSNotificationWindowAddedToSpace CF_SWIFT_NAME(windowAddedToSpace) = 1325,
    kSLSNotificationWindowRemovedFromSpace CF_SWIFT_NAME(windowRemovedFromSpace) = 1326,
    kSLSNotificationActiveSpaceChanged CF_SWIFT_NAME(activeSpaceChanged) = 1401,
    kSLSNotificationApplicationUnresponsive CF_SWIFT_NAME(applicationUnresponsive) = 750,
    kSLSNotificationApplicationResponsive CF_SWIFT_NAME(applicationResponsive) = 751,
    kSLSNotificationSecureInputEnabled CF_SWIFT_NAME(secureInputEnabled) = 752,
    kSLSNotificationSecureInputDisabled CF_SWIFT_NAME(secureInputDisabled) = 753,
} CF_SWIFT_NAME(SLSWindowNotification);

typedef int SLSConnectionID;
typedef const struct CF_BRIDGED_TYPE(id) SLSWindowQuery* SLSWindowQueryRef;
typedef const struct CF_BRIDGED_TYPE(id) SLSWindowQueryResult* SLSWindowQueryResultRef;
typedef const struct CF_BRIDGED_TYPE(id) SLSWindowIterator* SLSWindowIteratorRef;
typedef const struct CF_BRIDGED_TYPE(id) SLSSpaceIterator* SLSSpaceIteratorRef;
typedef const struct CF_BRIDGED_TYPE(id) SLSManagedDisplayIterator* SLSManagedDisplayIteratorRef;
typedef struct SLSEventRecord SLSEventRecord;
typedef void (*SLSConnectionNotifyProc)(uint32_t notification, void* _Nullable data, size_t length, void* _Nullable context, SLSConnectionID connection);

// --- [CONSTANTS] -----------------------------------------------------------------------

// --- [SESSION]

#define kCGSessionScreenIsLockedKey CFSTR("CGSSessionScreenIsLocked")
#define kScreenIsLockedNotification CFSTR("com.apple.screenIsLocked")
#define kScreenIsUnlockedNotification CFSTR("com.apple.screenIsUnlocked")

// --- [EVENTS]

static const CGEventType kCGSEventAppKitDefined CF_SWIFT_NAME(appKitDefinedEventType) = (CGEventType)NX_KITDEFINED;
static const CGEventField kCGSEventWindowNumber CF_SWIFT_NAME(windowNumberField) = (CGEventField)51;
static const CGEventField kCGSEventCompoundSubtype CF_SWIFT_NAME(compoundSubtypeField) = (CGEventField)83;

// --- [WINDOWS]

extern const CFStringRef SLSWindowQueryKeyOwner;
extern const CFStringRef SLSWindowQueryKeySpaces;
extern const CFStringRef SLSWindowQueryKeyWorkspaceWindowListOptions;

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END

// --- [MODELS] --------------------------------------------------------------------------

typedef struct SLSSpaceNotificationPayload {
    uint64_t space;
    CGWindowID window;
} SLSSpaceNotificationPayload;

typedef struct SLSProcessNotificationPayload {
    uint16_t minor;
    uint16_t major;
    uint32_t length;
    SLSConnectionID connection;
    pid_t process;
} SLSProcessNotificationPayload;

NS_ASSUME_NONNULL_BEGIN

__attribute__((objc_runtime_visible))
@interface SLSEventAuthenticationMessage : NSObject
+ (nullable instancetype)messageWithEventRecord:(const SLSEventRecord*)record pid:(pid_t)pid version:(uint32_t)version;
@end

NS_ASSUME_NONNULL_END

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROCESSES]

bool SLPSFindProcessByPID(pid_t process, ProcessSerialNumber* serial);
CGError SLPSGetFrontProcess(ProcessSerialNumber* serial);
CGError SLPSGetKeyFocusProcess(ProcessSerialNumber* serial, uint8_t* flag);
CGError SLPSAddToPermittedFrontPSNList(const ProcessSerialNumber* serial);
CGError SLPSRemoveFromPermittedFrontPSNList(const ProcessSerialNumber* serial);

// --- [CONNECTIONS]

SLSConnectionID SLSMainConnectionID(void);
CGError SLSGetConnectionIDForPSN(SLSConnectionID connection, const ProcessSerialNumber* serial, SLSConnectionID* owner);
CGError SLSConnectionGetPIDAndVersion(SLSConnectionID connection, pid_t* process, uint32_t* version);
CGError SLSNewConnection(int zero, SLSConnectionID* connection);
CGError SLSReleaseConnection(SLSConnectionID connection);

// --- [EVENTS]

CGError SLSGetEventPort(SLSConnectionID connection, mach_port_t* port);
CGEventRef _Nullable SLEventCreateNextEvent(SLSConnectionID connection) CF_RETURNS_RETAINED;
CGError SLSRegisterConnectionNotifyProc(SLSConnectionID connection, SLSConnectionNotifyProc callback, uint32_t notification, void* _Nullable context);
CGError SLSRemoveConnectionNotifyProc(SLSConnectionID connection, SLSConnectionNotifyProc callback, uint32_t notification, void* _Nullable context);
CGError SLPSPostEventRecordTo(const ProcessSerialNumber* serial, const SLSEventRecord* record);
const SLSEventRecord* SLEventRecordPointer(CGEventRef event);
CGError SLSEventAppUnresponsiveStatus(SLSConnectionID connection, const ProcessSerialNumber* serial, double* _Nullable seconds, SLSApplicationResponsiveness* _Nullable flags);
void SLEventSetWindowLocation(CGEventRef event, CGPoint location);
void SLEventSetAuthenticationMessage(CGEventRef event, SLSEventAuthenticationMessage* message);

// --- [WINDOWS]

CGError SLSRequestNotificationsForWindows(SLSConnectionID connection, const CGWindowID* windows, int count);
SLSWindowQueryRef _Nullable SLSWindowQueryCreate(SLSConnectionID connection, CFArrayRef _Nullable windows) CF_RETURNS_RETAINED;
void SLSWindowQuerySetValue(SLSWindowQueryRef query, CFStringRef key, CFTypeRef value);
SLSWindowQueryResultRef _Nullable SLSWindowQueryRun(SLSWindowQueryRef query) CF_RETURNS_RETAINED;
SLSWindowQueryResultRef _Nullable SLSWindowQueryWindows(SLSConnectionID connection, CFArrayRef windows, SLSWindowQueryOptions options) CF_RETURNS_RETAINED;
SLSWindowIteratorRef _Nullable SLSWindowQueryResultCopyWindows(SLSWindowQueryResultRef result) CF_RETURNS_RETAINED;
bool SLSWindowIteratorAdvance(SLSWindowIteratorRef iterator);
CGWindowID SLSWindowIteratorGetWindowID(SLSWindowIteratorRef iterator);
CGWindowID SLSWindowIteratorGetParentID(SLSWindowIteratorRef iterator);
pid_t SLSWindowIteratorGetPID(SLSWindowIteratorRef iterator);
int32_t SLSWindowIteratorGetLevel(SLSWindowIteratorRef iterator);
CGRect SLSWindowIteratorGetBounds(SLSWindowIteratorRef iterator);
SLSConnectionID SLSWindowIteratorGetOwner(SLSWindowIteratorRef iterator);
CFStringRef _Nullable SLSWindowIteratorCopyTitle(SLSWindowIteratorRef iterator) CF_RETURNS_RETAINED;
uint32_t SLSWindowIteratorGetAttributes(SLSWindowIteratorRef iterator);
float SLSWindowIteratorGetAlpha(SLSWindowIteratorRef iterator);
SLSWindowTags SLSWindowIteratorGetTags(SLSWindowIteratorRef iterator);
SLSSpaceIteratorRef _Nullable SLSWindowIteratorCopySpaces(SLSWindowIteratorRef iterator) CF_RETURNS_RETAINED;
CGError SLSFindWindowAndOwner(SLSConnectionID connection, int zero, int one, int other, CGPoint* screen, CGPoint* local, CGWindowID* window, SLSConnectionID* owner);
CFArrayRef _Nullable SLSHWCaptureWindowList(SLSConnectionID connection, const CGWindowID* windows, int count, SLSWindowCaptureOptions options) CF_RETURNS_RETAINED;

// --- [SPACES]

SLSManagedDisplayIteratorRef _Nullable SLSWindowQueryResultCopyManagedDisplays(SLSWindowQueryResultRef result) CF_RETURNS_RETAINED;
bool SLSManagedDisplayIteratorAdvance(SLSManagedDisplayIteratorRef iterator);
CFUUIDBytes SLSManagedDisplayIteratorGetUUIDBytes(SLSManagedDisplayIteratorRef iterator);
SLSSpaceIteratorRef _Nullable SLSManagedDisplayIteratorCopyManagedSpaces(SLSManagedDisplayIteratorRef iterator) CF_RETURNS_RETAINED;
bool SLSSpaceIteratorAdvance(SLSSpaceIteratorRef iterator);
uint64_t SLSSpaceIteratorGetSpaceID(SLSSpaceIteratorRef iterator);
uint32_t SLSSpaceIteratorGetType(SLSSpaceIteratorRef iterator);
SLSSpaceAttributes SLSSpaceIteratorGetAttributes(SLSSpaceIteratorRef iterator);

// --- [CURSORS]

int SLSCurrentCursorSeed(void);
CGError SLSGetCurrentCursorLocation(SLSConnectionID connection, CGPoint* location);
CGError SLSWarpCursorPosition(SLSConnectionID connection, CGPoint location);
CGError SLSGetCursorScale(SLSConnectionID connection, float* scale);
const char* _Nullable SLSCursorNameForSystemCursor(int cursor);
CGError SLSGetGlobalCursorDataSize(SLSConnectionID connection, int* length);
CGError SLSGetGlobalCursorData(
    SLSConnectionID connection, void* _Nullable data, int* length, int* _Nullable rowBytes, CGRect* bounds, CGPoint* hotSpot, int* _Nullable depth, int* _Nullable components, int* _Nullable bits);
CGError SLSGetSystemDefinedCursorDataSize(SLSConnectionID connection, int cursor, int* length);
CGError SLSGetSystemDefinedCursorData(SLSConnectionID connection,
                                      int cursor,
                                      void* _Nullable data,
                                      int* length,
                                      int* _Nullable rowBytes,
                                      CGRect* bounds,
                                      CGPoint* hotSpot,
                                      int* _Nullable depth,
                                      int* _Nullable components,
                                      int* _Nullable bits);

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
