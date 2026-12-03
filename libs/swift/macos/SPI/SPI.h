#include <AppKit/NSAccessibilityConstants.h>
#include <AppKit/NSCursor.h>
#include <ApplicationServices/ApplicationServices.h>
#include <Foundation/Foundation.h>
#include <spawn.h>
#include <stdbool.h>
#include <stddef.h>

CF_ASSUME_NONNULL_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef CF_OPTIONS(uint32_t, SLSWindowCaptureOptions) {
    kSLSWindowCaptureBestResolution = 1U << 8,
    kSLSWindowCaptureIgnoreGlobalClipShape = 1U << 11,
} CF_SWIFT_NAME(WindowCaptureOptions);

typedef CF_OPTIONS(uint64_t, SLSWindowQueryOptions) {
    kSLSWindowQuerySpaces CF_SWIFT_NAME(spaces) = 1ULL << 2,
} CF_SWIFT_NAME(WindowQueryOptions);

typedef CF_OPTIONS(uint64_t, SLSSpaceAttributes) {
    kSLSSpaceOrderedIn CF_SWIFT_NAME(orderedIn) = 1ULL << 0,
} CF_SWIFT_NAME(SpaceAttributes);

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

typedef CF_ENUM(int32_t, SPICursorSourceKind) {
    kSPICursorSourceGlobal CF_SWIFT_NAME(global) = 0,
    kSPICursorSourceSystem CF_SWIFT_NAME(system) = 1,
    kSPICursorSourceCore CF_SWIFT_NAME(core) = 2,
} CF_SWIFT_NAME(CursorSourceKind);

typedef const struct CF_BRIDGED_TYPE(id) SLSWindowQuery* SLSWindowQueryRef CF_SWIFT_NAME(WindowQuery);
typedef const struct CF_BRIDGED_TYPE(id) SLSWindowIterator* SLSWindowIteratorRef CF_SWIFT_NAME(WindowIterator);
typedef const struct CF_BRIDGED_TYPE(id) SLSSpaceIterator* SLSSpaceIteratorRef CF_SWIFT_NAME(SpaceIterator);
typedef struct SLSEventRecord SLSEventRecord;

typedef struct {
    CGError error;
    int connection;
} SPIConnectionResult CF_SWIFT_NAME(ConnectionResult);

typedef struct {
    CGError error;
    mach_port_t port;
} SPIEventPortResult CF_SWIFT_NAME(EventPortResult);

typedef struct {
    CGError error;
    pid_t pid;
} SPIPIDResult CF_SWIFT_NAME(PIDResult);

typedef struct {
    CGError error;
    pid_t pid;
    uint32_t version;
} SPIPIDVersionResult CF_SWIFT_NAME(PIDVersionResult);

typedef struct {
    bool found;
    ProcessSerialNumber serial;
} SPIProcessSerialResult CF_SWIFT_NAME(ProcessSerialResult);

typedef struct {
    CGError error;
    ProcessSerialNumber serial;
} SPIFocusSerialResult CF_SWIFT_NAME(FocusSerialResult);

typedef struct {
    CGError error;
    double seconds;
    uint32_t flags;
} SPIUnresponsiveResult CF_SWIFT_NAME(UnresponsiveResult);

typedef struct {
    CGError error;
    CGPoint local;
    CGWindowID window;
    int ownerConnection;
} SPIWindowHitResult CF_SWIFT_NAME(WindowHitResult);

typedef struct {
    CGError error;
    float scale;
} SPICursorScaleResult CF_SWIFT_NAME(CursorScaleResult);

typedef struct {
    AXError error;
    pid_t pid;
} SPIAXPIDResult CF_SWIFT_NAME(AXPIDResult);

typedef struct {
    AXError error;
    CGWindowID window;
} SPIAXWindowResult CF_SWIFT_NAME(AXWindowResult);

// --- [CONSTANTS] -----------------------------------------------------------------------

#define kCGSessionScreenIsLockedKey CFSTR("CGSSessionScreenIsLocked")
#define kScreenIsLockedNotification CFSTR("com.apple.screenIsLocked")
#define kScreenIsUnlockedNotification CFSTR("com.apple.screenIsUnlocked")
#define kAXSelectTextActivity CFSTR("AXSelectTextActivity")
#define kAXSelectTextActivityFindAndReplace CFSTR("AXSelectTextActivityFindAndReplace")
#define kAXSelectTextReplacementString CFSTR("AXSelectTextReplacementString")
#define kAXSelectTextSearchStrings CFSTR("AXSelectTextSearchStrings")
#define kNSApplicationProcessSerialNumberHighKey CFSTR("NSApplicationProcessSerialNumberHigh")
#define kNSApplicationProcessSerialNumberLowKey CFSTR("NSApplicationProcessSerialNumberLow")
#define kPasteboardServerPath "/usr/libexec/pboard"

extern const CFStringRef _kLSPermittedFrontASNsArrayKey CF_SWIFT_NAME(permittedFrontKey);
static const NSAccessibilityAttributeName kSPIAXManualAccessibilityAttribute NS_SWIFT_NAME(manualAccessibility) = @"AXManualAccessibility";
static const NSAccessibilityParameterizedAttributeName kSPIAXSelectTextWithCriteriaParameterizedAttribute NS_SWIFT_NAME(selectTextWithCriteria) = @"AXSelectTextWithCriteria";
APPKIT_EXTERN const NSAccessibilityAttributeName NSAccessibilityContentSizeAttribute NS_SWIFT_NAME(contentSize);
APPKIT_EXTERN const NSAccessibilityAttributeName NSAccessibilityFullScreenAttribute NS_SWIFT_NAME(fullScreen);
APPKIT_EXTERN const NSAccessibilityAttributeName NSAccessibilityPreferredLanguageAttribute NS_SWIFT_NAME(preferredLanguage);
APPKIT_EXTERN const NSAccessibilityAttributeName NSAccessibilitySectionsAttribute NS_SWIFT_NAME(sections);
APPKIT_EXTERN const NSAccessibilityAttributeName NSAccessibilityUserInputLabelsAttribute NS_SWIFT_NAME(userInputLabels);
APPKIT_EXTERN const NSAccessibilitySubrole NSAccessibilitySegmentSubrole NS_SWIFT_NAME(segment);
APPKIT_EXTERN const NSAccessibilityNotificationName NSAccessibilityRemoteApplicationElementsAddedNotification NS_SWIFT_NAME(remoteApplicationElementsAdded);
APPKIT_EXTERN const NSAccessibilityNotificationName NSAccessibilityRemoteApplicationElementsRemovedNotification NS_SWIFT_NAME(remoteApplicationElementsRemoved);
APPKIT_EXTERN NSAccessibilityNotificationUserInfoKey const NSAccessibilityRemoteApplicationElementsKey NS_SWIFT_NAME(remoteApplicationElements);
APPKIT_EXTERN NSString* const NSAccessibilitySectionDescriptionKey NS_SWIFT_NAME(sectionDescriptionKey);
APPKIT_EXTERN NSString* const NSAccessibilitySectionObjectKey NS_SWIFT_NAME(sectionObjectKey);
static const CGEventType kCGSEventAppKitDefined CF_SWIFT_NAME(appKitDefinedEventType) = (CGEventType)NX_KITDEFINED;
static const CGEventField kCGSEventWindowNumber CF_SWIFT_NAME(windowNumberField) = (CGEventField)51;
static const CGEventField kCGSEventCompoundSubtype CF_SWIFT_NAME(compoundSubtypeField) = (CGEventField)83;
static const AXMenuItemModifiers kAXMenuItemModifierFunction CF_SWIFT_NAME(functionModifier) = (AXMenuItemModifiers)(1U << 4);
static const int kLSDefaultSessionID CF_SWIFT_NAME(defaultSession) = -2;
static const AEEventID kASGetScriptingDefinitionEvent CF_SWIFT_NAME(getScriptingDefinitionEvent) = 'gsdf';

// --- [MODELS] --------------------------------------------------------------------------

__attribute__((objc_runtime_visible)) CF_SWIFT_NAME(EventAuthenticationMessage) @interface SLSEventAuthenticationMessage : NSObject
+ (nullable instancetype)messageWithEventRecord:(const SLSEventRecord*)record pid:(pid_t)pid version:(uint32_t)version;
@end

@interface NSCursor (SPI)
- (NSInteger)_coreCursorType CF_SWIFT_NAME(coreCursorType());
@end

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RESPONSIBILITY]

pid_t responsibility_get_pid_responsible_for_pid(pid_t process) CF_SWIFT_NAME(responsiblePID(_:));
int responsibility_spawnattrs_setdisclaim(posix_spawnattr_t _Nullable* _Nonnull attributes, bool disclaim) CF_SWIFT_NAME(disclaim(_:_:));

// --- [PROCESSES]

bool CPSFindProcessByPID(pid_t process, ProcessSerialNumber* serial) CF_SWIFT_UNAVAILABLE("Use findProcessSerial(pid:)");
CGError CPSGetFrontProcess(ProcessSerialNumber* serial) CF_SWIFT_UNAVAILABLE("Use frontProcessSerial()");
CGError CPSGetKeyFocusProcess(ProcessSerialNumber* serial, uint8_t* flag) CF_SWIFT_UNAVAILABLE("Use keyFocusProcessSerial()");
CGError SLPSAddToPermittedFrontPSNList(const ProcessSerialNumber* serial) CF_SWIFT_UNAVAILABLE("Use addPermittedFront(_:)");
CGError SLPSRemoveFromPermittedFrontPSNList(const ProcessSerialNumber* serial) CF_SWIFT_UNAVAILABLE("Use removePermittedFront(_:)");
CFTypeRef _Nullable _LSCopyMetaApplicationInformationItem(int session, CFStringRef key) CF_RETURNS_RETAINED CF_SWIFT_NAME(metaInformation(_:_:));
AXError _AXUIElementGetActualPid(AXUIElementRef element, pid_t* process) CF_SWIFT_UNAVAILABLE("Use actualPID(of:)");

static inline SPIProcessSerialResult SPIFindProcessByPID(pid_t process) CF_SWIFT_NAME(findProcessSerial(pid:)) {
    ProcessSerialNumber serial = {0, 0};
    bool found = CPSFindProcessByPID(process, &serial);
    return (SPIProcessSerialResult){ .found = found, .serial = serial };
}

static inline SPIFocusSerialResult SPIGetFrontProcess(void) CF_SWIFT_NAME(frontProcessSerial()) {
    ProcessSerialNumber serial = {0, 0};
    CGError error = CPSGetFrontProcess(&serial);
    return (SPIFocusSerialResult){ .error = error, .serial = serial };
}

static inline SPIFocusSerialResult SPIGetKeyFocusProcess(void) CF_SWIFT_NAME(keyFocusProcessSerial()) {
    ProcessSerialNumber serial = {0, 0};
    uint8_t flag = 0;
    CGError error = CPSGetKeyFocusProcess(&serial, &flag);
    return (SPIFocusSerialResult){ .error = error, .serial = serial };
}

static inline CGError SPIAddPermittedFront(ProcessSerialNumber serial) CF_SWIFT_NAME(addPermittedFront(_:)) {
    return SLPSAddToPermittedFrontPSNList(&serial);
}

static inline CGError SPIRemovePermittedFront(ProcessSerialNumber serial) CF_SWIFT_NAME(removePermittedFront(_:)) {
    return SLPSRemoveFromPermittedFrontPSNList(&serial);
}

static inline SPIAXPIDResult SPIActualPID(AXUIElementRef element) CF_SWIFT_NAME(actualPID(of:)) {
    pid_t pid = 0;
    AXError error = _AXUIElementGetActualPid(element, &pid);
    return (SPIAXPIDResult){ .error = error, .pid = pid };
}

// --- [CONNECTIONS]

int CGSMainConnectionID(void) CF_SWIFT_NAME(mainConnection());
CGError CGSGetConnectionIDForPSN(int connection, const ProcessSerialNumber* serial, int* owner) CF_SWIFT_UNAVAILABLE("Use connection(on:for:)");
CGError CGSConnectionGetPID(int connection, pid_t* process) CF_SWIFT_UNAVAILABLE("Use pid(of:)");
CGError SLSConnectionGetPIDAndVersion(int connection, pid_t* process, uint32_t* version) CF_SWIFT_UNAVAILABLE("Use pidAndVersion(of:)");
CGError SLSNewConnection(int zero, int* connection) CF_SWIFT_UNAVAILABLE("Use createConnection()");
CGError SLSReleaseConnection(int connection) CF_SWIFT_NAME(releaseConnection(_:));

static inline SPIConnectionResult SPICreateConnection(void) CF_SWIFT_NAME(createConnection()) {
    int connection = 0;
    CGError error = SLSNewConnection(0, &connection);
    return (SPIConnectionResult){ .error = error, .connection = connection };
}

static inline SPIConnectionResult SPIConnectionForPSN(int connection, ProcessSerialNumber serial) CF_SWIFT_NAME(connection(on:for:)) {
    int owner = 0;
    CGError error = CGSGetConnectionIDForPSN(connection, &serial, &owner);
    return (SPIConnectionResult){ .error = error, .connection = owner };
}

static inline SPIPIDResult SPIConnectionPID(int connection) CF_SWIFT_NAME(pid(of:)) {
    pid_t pid = 0;
    CGError error = CGSConnectionGetPID(connection, &pid);
    return (SPIPIDResult){ .error = error, .pid = pid };
}

static inline SPIPIDVersionResult SPIConnectionPIDAndVersion(int connection) CF_SWIFT_NAME(pidAndVersion(of:)) {
    pid_t pid = 0;
    uint32_t version = 0;
    CGError error = SLSConnectionGetPIDAndVersion(connection, &pid, &version);
    return (SPIPIDVersionResult){ .error = error, .pid = pid, .version = version };
}

// --- [EVENTS]

CGError SLSGetEventPort(int connection, mach_port_t* port) CF_SWIFT_UNAVAILABLE("Use eventPort(of:)");
CGEventRef _Nullable SLEventCreateNextEvent(int connection) CF_RETURNS_RETAINED CF_SWIFT_NAME(nextEvent(_:));
CGError
SLSRegisterConnectionNotifyProc(int connection, void (*callback)(uint32_t notification, void* _Nullable data, size_t length, void* _Nullable context), uint32_t notification, void* _Nullable context)
    CF_SWIFT_NAME(registerNotifyProc(_:_:_:_:));
CGError SLPSPostEventRecordTo(const ProcessSerialNumber* serial, const SLSEventRecord* record) CF_SWIFT_UNAVAILABLE("Use postEvent(_:to:)");
const SLSEventRecord* SLEventRecordPointer(CGEventRef event) CF_SWIFT_UNAVAILABLE("Use postEvent(_:to:) or authenticateEvent(_:pid:version:)");
CGError SLSEventAppUnresponsiveStatus(int connection, const ProcessSerialNumber* serial, double* _Nullable seconds, uint32_t* _Nullable flags) CF_SWIFT_UNAVAILABLE("Use unresponsiveStatus(on:for:)");
void SLEventSetAuthenticationMessage(CGEventRef event, SLSEventAuthenticationMessage* message) CF_SWIFT_UNAVAILABLE("Use authenticateEvent(_:pid:version:)");
void CGEventSetWindowLocation(CGEventRef event, CGPoint location) CF_SWIFT_NAME(setWindowLocation(_:_:));

static inline SPIEventPortResult SPIGetEventPort(int connection) CF_SWIFT_NAME(eventPort(of:)) {
    mach_port_t port = 0;
    CGError error = SLSGetEventPort(connection, &port);
    return (SPIEventPortResult){ .error = error, .port = port };
}

static inline CGError SPIPostEventToPSN(CGEventRef event, ProcessSerialNumber serial) CF_SWIFT_NAME(postEvent(_:to:)) {
    return SLPSPostEventRecordTo(&serial, SLEventRecordPointer(event));
}

static inline bool SPIAuthenticateEvent(CGEventRef event, pid_t pid, uint32_t version) CF_SWIFT_NAME(authenticateEvent(_:pid:version:)) {
    SLSEventAuthenticationMessage* message = [SLSEventAuthenticationMessage messageWithEventRecord:SLEventRecordPointer(event) pid:pid version:version];
    if (!message) { return false; }
    SLEventSetAuthenticationMessage(event, message);
    return true;
}

static inline SPIUnresponsiveResult SPIUnresponsiveStatus(int connection, ProcessSerialNumber serial) CF_SWIFT_NAME(unresponsiveStatus(on:for:)) {
    double seconds = 0;
    uint32_t flags = 0;
    CGError error = SLSEventAppUnresponsiveStatus(connection, &serial, &seconds, &flags);
    return (SPIUnresponsiveResult){ .error = error, .seconds = seconds, .flags = flags };
}

// --- [WINDOWS]

AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID* window) CF_SWIFT_UNAVAILABLE("Use windowNumber(of:)");
CGError SLSRequestNotificationsForWindows(int connection, CF_NOESCAPE const CGWindowID* __counted_by(count) windows, int count) CF_SWIFT_NAME(requestNotifications(_:_:_:));
SLSWindowQueryRef _Nullable SLSWindowQueryWindows(int connection, CFArrayRef windows, SLSWindowQueryOptions options) CF_RETURNS_RETAINED CF_SWIFT_NAME(queryWindows(_:_:_:));
SLSWindowIteratorRef _Nullable SLSWindowQueryResultCopyWindows(SLSWindowQueryRef query) CF_RETURNS_RETAINED CF_SWIFT_NAME(WindowIterator.init(_:));
bool SLSWindowIteratorAdvance(SLSWindowIteratorRef iterator) CF_SWIFT_NAME(WindowIterator.advance(self:));
CGWindowID SLSWindowIteratorGetWindowID(SLSWindowIteratorRef iterator) CF_SWIFT_NAME(getter:WindowIterator.window(self:));
CGWindowID SLSWindowIteratorGetParentID(SLSWindowIteratorRef iterator) CF_SWIFT_NAME(getter:WindowIterator.parent(self:));
SLSSpaceAttributes SLSWindowIteratorGetSpaceAttributes(SLSWindowIteratorRef iterator) CF_SWIFT_NAME(getter:WindowIterator.spaceAttributes(self:));
SLSSpaceIteratorRef _Nullable SLSWindowIteratorCopySpaces(SLSWindowIteratorRef iterator) CF_RETURNS_RETAINED CF_SWIFT_NAME(getter:WindowIterator.spaces(self:));
bool SLSSpaceIteratorAdvance(SLSSpaceIteratorRef iterator) CF_SWIFT_NAME(SpaceIterator.advance(self:));
uint64_t SLSSpaceIteratorGetSpaceID(SLSSpaceIteratorRef iterator) CF_SWIFT_NAME(getter:SpaceIterator.space(self:));
CGError SLSFindWindowAndOwner(int connection, int zero, int one, int other, CGPoint* screen, CGPoint* local, CGWindowID* window, int* owner) CF_SWIFT_UNAVAILABLE("Use findWindow(on:at:)");
CFArrayRef _Nullable SLSHWCaptureWindowList(int connection, CF_NOESCAPE const CGWindowID* __counted_by(count) windows, int count, SLSWindowCaptureOptions options) CF_RETURNS_RETAINED
    CF_SWIFT_NAME(captureWindowList(_:_:_:_:));

static inline SPIAXWindowResult SPIWindowNumber(AXUIElementRef element) CF_SWIFT_NAME(windowNumber(of:)) {
    CGWindowID window = kCGNullWindowID;
    AXError error = _AXUIElementGetWindow(element, &window);
    return (SPIAXWindowResult){ .error = error, .window = window };
}

static inline SPIWindowHitResult SPIFindWindowAtPoint(int connection, CGPoint screen) CF_SWIFT_NAME(findWindow(on:at:)) {
    CGPoint point = screen;
    CGPoint local = CGPointZero;
    CGWindowID window = kCGNullWindowID;
    int owner = 0;
    CGError error = SLSFindWindowAndOwner(connection, 0, 1, 0, &point, &local, &window, &owner);
    return (SPIWindowHitResult){ .error = error, .local = local, .window = window, .ownerConnection = owner };
}

// --- [CURSOR]

int CGSCurrentCursorSeed(void) CF_SWIFT_NAME(currentCursorSeed());
CGError CGSGetCursorScale(int connection, float* scale) CF_SWIFT_UNAVAILABLE("Use cursorScale(on:)");
const char* _Nullable CGSCursorNameForSystemCursor(int cursor) CF_SWIFT_UNAVAILABLE("Use systemCursorName(for:)");
CGError CGSGetGlobalCursorDataSize(int connection, size_t* length) CF_SWIFT_UNAVAILABLE("Use readCursorData(on:kind:identifier:handler:)");
CGError CGSGetGlobalCursorData(int connection, void* _Nullable data, size_t* length, size_t* rowBytes, CGRect* bounds, CGPoint* hotSpot, size_t* depth, size_t* components, size_t* bits)
    CF_SWIFT_UNAVAILABLE("Use readCursorData(on:kind:identifier:handler:)");
CGError CGSGetSystemDefinedCursorDataSize(int connection, int cursor, size_t* length) CF_SWIFT_UNAVAILABLE("Use readCursorData(on:kind:identifier:handler:)");
CGError
CGSGetSystemDefinedCursorData(int connection, int cursor, void* _Nullable data, size_t* length, size_t* rowBytes, CGRect* bounds, CGPoint* hotSpot, size_t* depth, size_t* components, size_t* bits)
    CF_SWIFT_UNAVAILABLE("Use readCursorData(on:kind:identifier:handler:)");
CGError CoreCursorGetDataSize(int connection, int cursor, size_t* length) CF_SWIFT_UNAVAILABLE("Use readCursorData(on:kind:identifier:handler:)");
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
                          size_t* duration) CF_SWIFT_UNAVAILABLE("Use readCursorData(on:kind:identifier:handler:)");

static inline SPICursorScaleResult SPICursorScale(int connection) CF_SWIFT_NAME(cursorScale(on:)) {
    float scale = 0;
    CGError error = CGSGetCursorScale(connection, &scale);
    return (SPICursorScaleResult){ .error = error, .scale = scale };
}

static inline NSString* _Nullable SPISystemCursorName(int cursor) CF_SWIFT_NAME(systemCursorName(for:)) {
    const char* name = CGSCursorNameForSystemCursor(cursor);
    return name ? [NSString stringWithUTF8String:name] : nil;
}

static inline bool SPIReadCursorData(int connection,
                                     SPICursorSourceKind kind,
                                     int32_t identifier,
                                     void (CF_NOESCAPE ^handler)(NSData* _Nonnull data, CGPoint hotSpot, CGSize size)) CF_SWIFT_NAME(readCursorData(on:kind:identifier:handler:)) {
    size_t length = 0;
    CGError sized = kCGErrorFailure;
    switch (kind) {
        case kSPICursorSourceGlobal: sized = CGSGetGlobalCursorDataSize(connection, &length); break;
        case kSPICursorSourceSystem: sized = CGSGetSystemDefinedCursorDataSize(connection, identifier, &length); break;
        case kSPICursorSourceCore: sized = CoreCursorGetDataSize(connection, identifier, &length); break;
    }
    if (sized != kCGErrorSuccess || length == 0) { return false; }
    NSMutableData* buffer = [NSMutableData dataWithLength:length];
    if (!buffer) { return false; }
    size_t rowBytes = 0;
    size_t depth = 0;
    size_t components = 0;
    size_t bits = 0;
    size_t frames = 0;
    size_t duration = 0;
    CGRect bounds = CGRectZero;
    CGPoint hotSpot = CGPointZero;
    CGError read = kCGErrorFailure;
    switch (kind) {
        case kSPICursorSourceGlobal:
            read = CGSGetGlobalCursorData(connection, buffer.mutableBytes, &length, &rowBytes, &bounds, &hotSpot, &depth, &components, &bits);
            break;
        case kSPICursorSourceSystem:
            read = CGSGetSystemDefinedCursorData(connection, identifier, buffer.mutableBytes, &length, &rowBytes, &bounds, &hotSpot, &depth, &components, &bits);
            break;
        case kSPICursorSourceCore:
            read = CoreCursorGetData(connection, identifier, buffer.mutableBytes, &length, &rowBytes, &bounds.size, &hotSpot, &depth, &components, &bits, &frames, &duration);
            break;
    }
    if (read != kCGErrorSuccess) { return false; }
    if (length < buffer.length) { buffer.length = length; }
    handler(buffer, hotSpot, bounds.size);
    return true;
}

CF_ASSUME_NONNULL_END
