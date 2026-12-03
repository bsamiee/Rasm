#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include <cstddef>
#include <cstdint>
#include <memory>
#include <mutex>
#include <optional>
#include <utility>
#include <vector>

#include "CAutomation.h"
#include "cf.hpp"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

using WindowHandler = void (^)(SLSWindowNotification type, CGWindowID window, pid_t owner, uint64_t space, uint8_t hasWindow, uint8_t hasOwner, uint8_t hasSpace);

struct NotificationLayout {
    std::optional<std::size_t> window_offset;
    std::optional<std::size_t> pid_offset;
    std::optional<std::size_t> space_offset;
};

struct UnresponsivePayloadPrefix {
    std::uint16_t minor_version;
    std::uint16_t major_version;
    std::uint32_t length;
    std::int32_t connection;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto layout_for(SLSWindowNotification type) noexcept -> NotificationLayout {
    constexpr std::size_t space_size = sizeof(std::uint64_t);
    constexpr std::size_t prefix_size = sizeof(UnresponsivePayloadPrefix);
    switch (type) {
    case kSLSNotificationWindowCreated:
    case kSLSNotificationWindowDestroyed:
    case kSLSNotificationWindowMoved:
    case kSLSNotificationWindowResized:
    case kSLSNotificationWindowReordered:
    case kSLSNotificationWindowShown:
    case kSLSNotificationWindowHidden:
        return NotificationLayout{.window_offset = 0U, .pid_offset = std::nullopt, .space_offset = std::nullopt};
    case kSLSNotificationWindowAddedToSpace:
    case kSLSNotificationWindowRemovedFromSpace:
        return NotificationLayout{.window_offset = space_size, .pid_offset = std::nullopt, .space_offset = 0U};
    case kSLSNotificationApplicationUnresponsive:
    case kSLSNotificationApplicationResponsive:
        return NotificationLayout{.window_offset = std::nullopt, .pid_offset = prefix_size, .space_offset = std::nullopt};
    case kSLSNotificationActiveSpaceChanged:
    case kSLSNotificationSecureInputEnabled:
    case kSLSNotificationSecureInputDisabled:
        return NotificationLayout{.window_offset = std::nullopt, .pid_offset = std::nullopt, .space_offset = std::nullopt};
    }
    return NotificationLayout{.window_offset = std::nullopt, .pid_offset = std::nullopt, .space_offset = std::nullopt};
}

// --- [SERVICES] ------------------------------------------------------------------------

class WindowObserverState {
public:
    WindowObserverState(int connection, ca::CfRef<CFMachPortRef> mach_port, ca::CfRef<CFRunLoopSourceRef> source, WindowHandler handler) noexcept
        : mach_port_{std::move(mach_port)}, source_{std::move(source)}, handler_{[handler copy]}, connection_{connection} {}

    WindowObserverState(const WindowObserverState&) = delete("window observer owns SkyLight connection and run loop source");
    WindowObserverState(WindowObserverState&&) = delete("window observer owns SkyLight connection and run loop source");
    auto operator=(const WindowObserverState&) -> WindowObserverState& = delete("window observer owns SkyLight connection and run loop source");
    auto operator=(WindowObserverState&&) -> WindowObserverState& = delete("window observer owns SkyLight connection and run loop source");
    ~WindowObserverState() = default;

    auto connection() const noexcept -> int { return connection_; }

    auto source() const noexcept -> CFRunLoopSourceRef _Nullable { return source_.get(); }

    __attribute__((locks_excluded(mutex_))) auto deliver(std::uint32_t raw_type, const void* _Nullable data, std::size_t length) const noexcept -> void {
        WindowHandler _Nullable active = nil;
        {
            const std::scoped_lock lock{mutex_};
            if (!invalidated_) {
                active = handler_;
            }
        }
        if (active == nil) {
            return;
        }
        const auto type = static_cast<SLSWindowNotification>(raw_type);
        const NotificationLayout layout = layout_for(type);
        const auto bytes = ca::bytes_of(data, length);
        const auto window = layout.window_offset ? ca::read_pod<CGWindowID>(bytes, *layout.window_offset) : std::nullopt;
        const auto owner = layout.pid_offset ? ca::read_pod<pid_t>(bytes, *layout.pid_offset) : std::nullopt;
        const auto space = layout.space_offset ? ca::read_pod<std::uint64_t>(bytes, *layout.space_offset) : std::nullopt;
        active(type,
               window.value_or(kCGNullWindowID),
               owner.value_or(0),
               space.value_or(0U),
               window ? static_cast<std::uint8_t>(1U) : static_cast<std::uint8_t>(0U),
               owner ? static_cast<std::uint8_t>(1U) : static_cast<std::uint8_t>(0U),
               space ? static_cast<std::uint8_t>(1U) : static_cast<std::uint8_t>(0U));
    }

    __attribute__((locks_excluded(mutex_))) auto is_invalidated() const noexcept -> bool {
        const std::scoped_lock lock{mutex_};
        return invalidated_;
    }

    __attribute__((locks_excluded(mutex_))) auto begin_invalidate() noexcept -> bool {
        WindowHandler _Nullable released = nil;
        bool was_active = false;
        {
            const std::scoped_lock lock{mutex_};
            if (!invalidated_) {
                invalidated_ = true;
                was_active = true;
                released = std::exchange(handler_, nil);
            }
        }
        (void)released;
        return was_active;
    }

    auto teardown_on_main() noexcept -> void {
        if (source_) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source_.get(), kCFRunLoopCommonModes);
        }
        if (mach_port_) {
            CFMachPortInvalidate(mach_port_.get());
        }
        if (connection_ != 0) {
            (void)SLSReleaseConnection(connection_);
            connection_ = 0;
        }
    }

private:
    ca::CfRef<CFMachPortRef> mach_port_;
    ca::CfRef<CFRunLoopSourceRef> source_;
    mutable std::mutex mutex_;
    WindowHandler _Nullable handler_ __attribute__((guarded_by(mutex_)));
    int connection_;
    bool invalidated_ __attribute__((guarded_by(mutex_))) = false;
};

}

// --- [SERVICES] ------------------------------------------------------------------------

@interface CAWindowObserver ()
@property (nonatomic, readonly) std::shared_ptr<WindowObserverState> state;
@property (nonatomic, assign, nullable) void* retainedContext;
@end

@implementation CAWindowObserver

- (instancetype)initWithNotifications:(NSArray<NSNumber*>*)notifications handler:(WindowHandler)handler {
    self = [super init];
    if (self == nil) {
        return nil;
    }
    int connection = 0;
    const CGError opened = SLSNewConnection(0, &connection);
    if (opened != kCGErrorSuccess) {
        _status = opened;
        return self;
    }
    mach_port_t port = MACH_PORT_NULL;
    const CGError port_error = SLSGetEventPort(connection, &port);
    if (port_error != kCGErrorSuccess) {
        (void)SLSReleaseConnection(connection);
        _status = port_error;
        return self;
    }
    CFMachPortContext port_context{
        .version = 0,
        .info = reinterpret_cast<void*>(static_cast<std::intptr_t>(connection)),
        .retain = nullptr,
        .release = nullptr,
        .copyDescription = nullptr,
    };
    const CFMachPortCallBack drain = [](CFMachPortRef, void*, CFIndex, void* info) noexcept {
        const int cid = static_cast<int>(reinterpret_cast<std::intptr_t>(info));
        while (const ca::CfRef<CGEventRef> next{SLEventCreateNextEvent(cid)}) {
        }
    };
    ca::CfRef<CFMachPortRef> mach_port{CFMachPortCreateWithPort(kCFAllocatorDefault, port, drain, &port_context, nullptr)};
    ca::CfRef<CFRunLoopSourceRef> source{mach_port ? CFMachPortCreateRunLoopSource(kCFAllocatorDefault, mach_port.get(), 0) : nullptr};
    if (!mach_port || !source) {
        (void)SLSReleaseConnection(connection);
        _status = kCGErrorFailure;
        return self;
    }
    auto state = std::make_shared<WindowObserverState>(connection, std::move(mach_port), std::move(source), handler);
    auto* retained = new std::shared_ptr<WindowObserverState>(state);
    const auto callback = [](std::uint32_t notification, void* _Nullable data, std::size_t length, void* _Nullable context) noexcept {
        if (context == nullptr) {
            return;
        }
        @autoreleasepool {
            const auto* holder = static_cast<const std::shared_ptr<WindowObserverState>*>(context);
            (*holder)->deliver(notification, data, length);
        }
    };
    CGError reg_error = kCGErrorSuccess;
    for (NSNumber* number in notifications) {
        reg_error = SLSRegisterConnectionNotifyProc(connection, callback, number.unsignedIntValue, retained);
        if (reg_error != kCGErrorSuccess) {
            break;
        }
    }
    if (reg_error != kCGErrorSuccess) {
        state->teardown_on_main();
        delete retained;
        _status = reg_error;
        return self;
    }
    _state = std::move(state);
    _status = kCGErrorSuccess;
    _retainedContext = retained;
    auto* const rl_source = _state->source();
    const std::shared_ptr<WindowObserverState> keep = _state;
    const auto add_source = ^{
        if (!keep->is_invalidated() && rl_source != nullptr) {
            CFRunLoopAddSource(CFRunLoopGetMain(), rl_source, kCFRunLoopCommonModes);
        }
    };
    if ([NSThread isMainThread]) {
        add_source();
    } else {
        dispatch_async(dispatch_get_main_queue(), add_source);
    }
    return self;
}

- (CGError)requestWindows:(NSArray<NSNumber*>*)windows {
    const std::shared_ptr<WindowObserverState> state = self.state;
    const CGError status = self.status;
    if (!state || status != kCGErrorSuccess) {
        return status == kCGErrorSuccess ? kCGErrorInvalidConnection : status;
    }
    std::vector<CGWindowID> ids;
    ids.reserve(windows.count);
    for (NSNumber* number in windows) {
        ids.push_back(number.unsignedIntValue);
    }
    return SLSRequestNotificationsForWindows(state->connection(), ids.data(), static_cast<int>(ids.size()));
}

- (void)invalidate {
    const std::shared_ptr<WindowObserverState> state = self.state;
    if (!state || !state->begin_invalidate()) {
        return;
    }
    auto* const context = static_cast<std::shared_ptr<WindowObserverState>*>(self.retainedContext);
    self.retainedContext = nullptr;
    const auto cleanup = ^{
        state->teardown_on_main();
        delete context;
    };
    if ([NSThread isMainThread]) {
        cleanup();
    } else {
        dispatch_async(dispatch_get_main_queue(), cleanup);
    }
}

- (void)dealloc {
    [self invalidate];
}

@end

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" CAWSPSNResult ca_ws_find_psn(pid_t pid) noexcept {
    ProcessSerialNumber serial{0U, 0U};
    const bool found = CPSFindProcessByPID(pid, &serial);
    return CAWSPSNResult{.error = kCGErrorSuccess, .serial = serial, .found = found ? static_cast<std::uint8_t>(1U) : static_cast<std::uint8_t>(0U)};
}

extern "C" CAWSPSNResult ca_ws_front_psn(void) noexcept {
    ProcessSerialNumber serial{0U, 0U};
    const CGError error = CPSGetFrontProcess(&serial);
    return CAWSPSNResult{.error = error, .serial = serial, .found = error == kCGErrorSuccess ? static_cast<std::uint8_t>(1U) : static_cast<std::uint8_t>(0U)};
}

extern "C" CAWSPSNResult ca_ws_key_focus_psn(void) noexcept {
    ProcessSerialNumber serial{0U, 0U};
    std::uint8_t flag = 0U;
    const CGError error = CPSGetKeyFocusProcess(&serial, &flag);
    return CAWSPSNResult{.error = error, .serial = serial, .found = error == kCGErrorSuccess ? static_cast<std::uint8_t>(1U) : static_cast<std::uint8_t>(0U)};
}

extern "C" CAWSPIDResult ca_ws_psn_pid(ProcessSerialNumber serial) noexcept {
    int owner_conn = 0;
    const CGError connected = CGSGetConnectionIDForPSN(CGSMainConnectionID(), &serial, &owner_conn);
    if (connected != kCGErrorSuccess) {
        return CAWSPIDResult{.error = connected, .pid = 0};
    }
    pid_t pid = 0;
    const CGError error = CGSConnectionGetPID(owner_conn, &pid);
    return CAWSPIDResult{.error = error, .pid = pid};
}

extern "C" CAWSPIDVersion ca_ws_psn_pid_version(ProcessSerialNumber serial) noexcept {
    int owner_conn = 0;
    const CGError connected = CGSGetConnectionIDForPSN(CGSMainConnectionID(), &serial, &owner_conn);
    if (connected != kCGErrorSuccess) {
        return CAWSPIDVersion{.error = connected, .pid = 0, .version = 0U};
    }
    pid_t pid = 0;
    std::uint32_t version = 0U;
    const CGError error = SLSConnectionGetPIDAndVersion(owner_conn, &pid, &version);
    return CAWSPIDVersion{.error = error, .pid = pid, .version = version};
}

extern "C" CAWSWindowHit ca_ws_find_window(CGPoint screen) noexcept {
    CGPoint point = screen;
    CGPoint local = CGPointZero;
    CGWindowID window = kCGNullWindowID;
    int owner_conn = 0;
    const CGError error = SLSFindWindowAndOwner(CGSMainConnectionID(), 0, 1, 0, &point, &local, &window, &owner_conn);
    if (error != kCGErrorSuccess) {
        return CAWSWindowHit{.error = error, .local = local, .window = window, .ownerPID = 0};
    }
    pid_t owner_pid = 0;
    const CGError pid_error = CGSConnectionGetPID(owner_conn, &owner_pid);
    return CAWSWindowHit{.error = pid_error, .local = local, .window = window, .ownerPID = owner_pid};
}

extern "C" CGError ca_ws_post_event_to_psn(CGEventRef event, ProcessSerialNumber serial) noexcept {
    return SLPSPostEventRecordTo(&serial, SLEventRecordPointer(event));
}

extern "C" bool ca_ws_authenticate_event(CGEventRef event, pid_t pid, uint32_t version) noexcept {
    @autoreleasepool {
        SLSEventAuthenticationMessage* const _Nullable message = [SLSEventAuthenticationMessage messageWithEventRecord:SLEventRecordPointer(event) pid:pid version:version];
        if (message == nil) {
            return false;
        }
        SLSEventAuthenticationMessage* const nonnull_message = message;
        SLEventSetAuthenticationMessage(event, nonnull_message);
        return true;
    }
}

extern "C" CAWSUnresponsive ca_ws_unresponsive_status(ProcessSerialNumber serial) noexcept {
    double seconds = 0.0;
    std::uint32_t flags = 0U;
    const CGError error = SLSEventAppUnresponsiveStatus(CGSMainConnectionID(), &serial, &seconds, &flags);
    return CAWSUnresponsive{.error = error, .seconds = seconds, .flags = flags};
}

extern "C" void ca_ws_set_window_location(CGEventRef event, CGPoint location) noexcept {
    CGEventSetWindowLocation(event, location);
}

extern "C" CGImageRef _Nullable ca_ws_capture_window(CGWindowID window) noexcept {
    const ca::CfRef<CFArrayRef> images{SLSHWCaptureWindowList(CGSMainConnectionID(), &window, 1, kSLSWindowCaptureIgnoreGlobalClipShape | kSLSWindowCaptureBestResolution)};
    if (!images || CFArrayGetCount(images.get()) == 0) {
        return nullptr;
    }
    const auto image = (__bridge CGImageRef)(__bridge id)CFArrayGetValueAtIndex(images.get(), 0);
    return image != nullptr ? CGImageRetain(image) : nullptr;
}

extern "C" void ca_ws_query_window_spaces(NSArray<NSNumber*>* windows, void (CF_NOESCAPE ^visitor)(CGWindowID window, CGWindowID parent, bool ordered_in, NSArray<NSNumber*>* spaces)) noexcept {
    @autoreleasepool {
        const ca::CfRef<SLSWindowQueryRef> query{SLSWindowQueryWindows(CGSMainConnectionID(), (__bridge CFArrayRef)windows, kSLSWindowQuerySpaces)};
        if (!query) {
            return;
        }
        const ca::CfRef<SLSWindowIteratorRef> iterator{SLSWindowQueryResultCopyWindows(query.get())};
        if (!iterator) {
            return;
        }
        while (SLSWindowIteratorAdvance(iterator.get())) {
            const CGWindowID window = SLSWindowIteratorGetWindowID(iterator.get());
            const CGWindowID parent = SLSWindowIteratorGetParentID(iterator.get());
            const bool ordered_in = (SLSWindowIteratorGetSpaceAttributes(iterator.get()) & kSLSSpaceOrderedIn) != 0U;
            NSMutableArray<NSNumber*>* const spaces = [[NSMutableArray alloc] init];
            if (const ca::CfRef<SLSSpaceIteratorRef> space_it{SLSWindowIteratorCopySpaces(iterator.get())}) {
                while (SLSSpaceIteratorAdvance(space_it.get())) {
                    [spaces addObject:@(SLSSpaceIteratorGetSpaceID(space_it.get()))];
                }
            }
            visitor(window, parent, ordered_in, spaces);
        }
    }
}

extern "C" int64_t ca_ws_permitted_front_count(void) noexcept {
    const ca::CfRef<CFTypeRef> value{_LSCopyMetaApplicationInformationItem(kLSDefaultSessionID, _kLSPermittedFrontASNsArrayKey)};
    if (!value || CFGetTypeID(value.get()) != CFArrayGetTypeID()) {
        return 0;
    }
    return static_cast<std::int64_t>(CFArrayGetCount(static_cast<CFArrayRef>(value.get())));
}

extern "C" CGError ca_ws_permitted_front_add(ProcessSerialNumber serial) noexcept {
    return SLPSAddToPermittedFrontPSNList(&serial);
}

extern "C" CGError ca_ws_permitted_front_remove(ProcessSerialNumber serial) noexcept {
    return SLPSRemoveFromPermittedFrontPSNList(&serial);
}
