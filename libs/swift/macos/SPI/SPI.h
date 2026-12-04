#pragma once
#pragma clang system_header

#include <AppKit/NSAccessibilityConstants.h>
#include <AppKit/NSCursor.h>
#include <ApplicationServices/ApplicationServices.h>
#include <Foundation/Foundation.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

CF_ASSUME_NONNULL_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef CF_OPTIONS(uint32_t, SLSWindowCaptureOptions) {
    kSLSWindowCaptureBestResolution = 1U << 8,
    kSLSWindowCaptureIgnoreGlobalClipShape = 1U << 11,
};

typedef CF_OPTIONS(uint64_t, SLSWindowQueryOptions) {
    kSLSWindowQuerySpaces = 1ULL << 2,
};

typedef CF_OPTIONS(uint64_t, SLSSpaceAttributes) {
    kSLSSpaceOrderedIn = 1ULL << 0,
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

typedef const struct CF_BRIDGED_TYPE(id) SLSWindowQuery* SLSWindowQueryRef;
typedef const struct CF_BRIDGED_TYPE(id) SLSWindowIterator* SLSWindowIteratorRef;
typedef const struct CF_BRIDGED_TYPE(id) SLSSpaceIterator* SLSSpaceIteratorRef;
typedef struct SLSEventRecord SLSEventRecord;

// --- [CONSTANTS] -----------------------------------------------------------------------

#define kCGSessionScreenIsLockedKey CFSTR("CGSSessionScreenIsLocked")
#define kScreenIsLockedNotification CFSTR("com.apple.screenIsLocked")
#define kScreenIsUnlockedNotification CFSTR("com.apple.screenIsUnlocked")
#define kAXManualAccessibilityAttribute CFSTR("AXManualAccessibility")
#define kAXSelectTextWithCriteriaParameterizedAttribute CFSTR("AXSelectTextWithCriteria")
#define kAXSelectTextActivity CFSTR("AXSelectTextActivity")
#define kAXSelectTextActivityFindAndReplace CFSTR("AXSelectTextActivityFindAndReplace")
#define kAXSelectTextReplacementString CFSTR("AXSelectTextReplacementString")
#define kAXSelectTextSearchStrings CFSTR("AXSelectTextSearchStrings")
#define kNSApplicationProcessSerialNumberHighKey CFSTR("NSApplicationProcessSerialNumberHigh")
#define kNSApplicationProcessSerialNumberLowKey CFSTR("NSApplicationProcessSerialNumberLow")

extern const CFStringRef _kLSPermittedFrontASNsArrayKey;

APPKIT_EXTERN const NSAccessibilityAttributeName NSAccessibilityContentSizeAttribute NS_SWIFT_NAME(contentSize);
APPKIT_EXTERN const NSAccessibilityAttributeName NSAccessibilityFullScreenAttribute NS_SWIFT_NAME(fullScreen);
APPKIT_EXTERN const NSAccessibilityAttributeName NSAccessibilityPreferredLanguageAttribute NS_SWIFT_NAME(preferredLanguage);
APPKIT_EXTERN const NSAccessibilityAttributeName NSAccessibilitySectionsAttribute NS_SWIFT_NAME(sections);
APPKIT_EXTERN const NSAccessibilityAttributeName NSAccessibilityUserInputLabelsAttribute NS_SWIFT_NAME(userInputLabels);
APPKIT_EXTERN const NSAccessibilitySubrole NSAccessibilitySegmentSubrole NS_SWIFT_NAME(segment);
APPKIT_EXTERN const NSAccessibilityNotificationName NSAccessibilityRemoteApplicationElementsAddedNotification NS_SWIFT_NAME(remoteApplicationElementsAdded);
APPKIT_EXTERN const NSAccessibilityNotificationName NSAccessibilityRemoteApplicationElementsRemovedNotification NS_SWIFT_NAME(remoteApplicationElementsRemoved);
APPKIT_EXTERN const NSAccessibilityNotificationUserInfoKey NSAccessibilityRemoteApplicationElementsKey NS_SWIFT_NAME(remoteApplicationElements);
APPKIT_EXTERN NSString* const NSAccessibilitySectionDescriptionKey NS_SWIFT_NAME(sectionDescriptionKey);
APPKIT_EXTERN NSString* const NSAccessibilitySectionObjectKey NS_SWIFT_NAME(sectionObjectKey);

#ifdef __cplusplus
static const CGEventField kCGSEventWindowNumber CF_SWIFT_NAME(windowNumberField) = static_cast<CGEventField>(51);
static const CGEventField kCGSEventCompoundSubtype CF_SWIFT_NAME(compoundSubtypeField) = static_cast<CGEventField>(83);
#else
static const CGEventField kCGSEventWindowNumber CF_SWIFT_NAME(windowNumberField) = (CGEventField)51;
static const CGEventField kCGSEventCompoundSubtype CF_SWIFT_NAME(compoundSubtypeField) = (CGEventField)83;
#endif
static const int kLSDefaultSessionID = -2;

CF_ASSUME_NONNULL_END

#ifdef __cplusplus
}
#endif

// --- [MODELS] --------------------------------------------------------------------------

NS_ASSUME_NONNULL_BEGIN

__attribute__((objc_runtime_visible))
@interface SLSEventAuthenticationMessage : NSObject
+ (nullable instancetype)messageWithEventRecord:(const SLSEventRecord*)record pid:(pid_t)pid version:(uint32_t)version;
@end

@interface NSCursor (SPI)
- (NSInteger)_coreCursorType;
@end

NS_ASSUME_NONNULL_END

#ifdef __cplusplus
extern "C" {
#endif

CF_ASSUME_NONNULL_BEGIN

// --- [OPERATIONS] ----------------------------------------------------------------------

bool SLPSFindProcessByPID(pid_t process, ProcessSerialNumber* serial);
CGError SLPSGetFrontProcess(ProcessSerialNumber* serial);
CGError SLPSGetKeyFocusProcess(ProcessSerialNumber* serial, uint8_t* flag);
CGError SLPSAddToPermittedFrontPSNList(const ProcessSerialNumber* serial);
CGError SLPSRemoveFromPermittedFrontPSNList(const ProcessSerialNumber* serial);
CFTypeRef _Nullable _LSCopyMetaApplicationInformationItem(int session, CFStringRef key) CF_RETURNS_RETAINED;
AXError _AXUIElementGetActualPid(AXUIElementRef element, pid_t* process);
AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID* window);

int SLSMainConnectionID(void);
CGError SLSGetConnectionIDForPSN(int connection, const ProcessSerialNumber* serial, int* owner);
CGError SLSConnectionGetPID(int connection, pid_t* process);
CGError SLSConnectionGetPIDAndVersion(int connection, pid_t* process, uint32_t* version);
CGError SLSNewConnection(int zero, int* connection);
CGError SLSReleaseConnection(int connection);

CGError SLSGetEventPort(int connection, mach_port_t* port);
CGEventRef _Nullable SLEventCreateNextEvent(int connection) CF_RETURNS_RETAINED;
CGError
SLSRegisterConnectionNotifyProc(int connection, void (*callback)(uint32_t notification, void* _Nullable data, size_t length, void* _Nullable context), uint32_t notification, void* _Nullable context);
CGError SLPSPostEventRecordTo(const ProcessSerialNumber* serial, const SLSEventRecord* record);
const SLSEventRecord* SLEventRecordPointer(CGEventRef event);
CGError SLSEventAppUnresponsiveStatus(int connection, const ProcessSerialNumber* serial, double* _Nullable seconds, uint32_t* _Nullable flags);
void SLEventSetWindowLocation(CGEventRef event, CGPoint location);
void SLEventSetAuthenticationMessage(CGEventRef event, SLSEventAuthenticationMessage* message);

CGError SLSRequestNotificationsForWindows(int connection, const CGWindowID* windows, int count);
SLSWindowQueryRef _Nullable SLSWindowQueryWindows(int connection, CFArrayRef windows, SLSWindowQueryOptions options) CF_RETURNS_RETAINED;
SLSWindowIteratorRef _Nullable SLSWindowQueryResultCopyWindows(SLSWindowQueryRef query) CF_RETURNS_RETAINED;
bool SLSWindowIteratorAdvance(SLSWindowIteratorRef iterator);
CGWindowID SLSWindowIteratorGetWindowID(SLSWindowIteratorRef iterator);
CGWindowID SLSWindowIteratorGetParentID(SLSWindowIteratorRef iterator);
SLSSpaceAttributes SLSWindowIteratorGetSpaceAttributes(SLSWindowIteratorRef iterator);
SLSSpaceIteratorRef _Nullable SLSWindowIteratorCopySpaces(SLSWindowIteratorRef iterator) CF_RETURNS_RETAINED;
bool SLSSpaceIteratorAdvance(SLSSpaceIteratorRef iterator);
uint64_t SLSSpaceIteratorGetSpaceID(SLSSpaceIteratorRef iterator);
CGError SLSFindWindowAndOwner(int connection, int zero, int one, int other, CGPoint* screen, CGPoint* local, CGWindowID* window, int* owner);
CFArrayRef _Nullable SLSHWCaptureWindowList(int connection, const CGWindowID* windows, int count, SLSWindowCaptureOptions options) CF_RETURNS_RETAINED;

int SLSCurrentCursorSeed(void);
CGError SLSGetCursorScale(int connection, float* scale);
const char* _Nullable SLSCursorNameForSystemCursor(int cursor);
CGError SLSGetGlobalCursorDataSize(int connection, size_t* length);
CGError SLSGetGlobalCursorData(int connection, void* _Nullable data, size_t* length, size_t* rowBytes, CGRect* bounds, CGPoint* hotSpot, size_t* depth, size_t* components, size_t* bits);
CGError SLSGetSystemDefinedCursorDataSize(int connection, int cursor, size_t* length);
CGError
SLSGetSystemDefinedCursorData(int connection, int cursor, void* _Nullable data, size_t* length, size_t* rowBytes, CGRect* bounds, CGPoint* hotSpot, size_t* depth, size_t* components, size_t* bits);
CGError CoreCursorGetDataSize(int connection, int cursor, size_t* length);
CGError CoreCursorGetData(int connection,
                          int cursor,
                          void* _Nullable data,
                          size_t* length,
                          size_t* rowBytes,
                          CGSize* size,
                          CGPoint* hotSpot,
                          size_t* depth,
                          size_t* components,
                          size_t* bits,
                          size_t* frames,
                          size_t* duration);

CF_ASSUME_NONNULL_END

#ifdef __cplusplus
}
#endif
