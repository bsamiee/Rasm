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

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(sizeof(CAWindowEvent) == 24U);
static_assert(sizeof(CAWSFocusedProcesses) == 36U);
static_assert(sizeof(CAWSTarget) == 24U);
static_assert(sizeof(CAWSWindowHit) == 32U);
static_assert(sizeof(CAWSUnresponsive) == 16U);

// --- [MODELS] --------------------------------------------------------------------------

namespace {

using WindowHandler = void (^)(CAWindowEvent event);

struct UnresponsivePayloadPrefix {
    std::uint16_t minor_version;
    std::uint16_t major_version;
    std::uint32_t length;
    std::int32_t connection;
};

struct NotificationLayout {
    std::optional<std::size_t> window_offset;
    std::optional<std::size_t> pid_offset;
    std::optional<std::size_t> space_offset;

    static constexpr auto for_type(SLSWindowNotification type) noexcept -> NotificationLayout {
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
};

// --- [SERVICES] ------------------------------------------------------------------------

class WindowObserverState {
public:
    WindowObserverState(int connection, ca::CfRef<CFMachPortRef> mach_port, ca::CfRef<CFRunLoopSourceRef> source, WindowHandler handler) noexcept
        : mach_port_{std::move(mach_port)}, source_{std::move(source)}, handler_{[handler copy]}, connection_{connection} {}

    WindowObserverState(const WindowObserverState&) = delete("window observer owns SkyLight connection and run loop source");
    WindowObserverState(WindowObserverState&&) = delete("window observer owns SkyLight connection and run loop source");
    auto operator=(const WindowObserverState&) -> WindowObserverState& = delete("window observer owns SkyLight connection and run loop source");
    auto operator=(WindowObserverState&&) -> WindowObserverState& = delete("window observer owns SkyLight connection and run loop source");

    ~WindowObserverState() { close_resources(); }

    auto source() const noexcept -> CFRunLoopSourceRef _Nullable { return source_.get(); }

    __attribute__((locks_excluded(mutex_))) auto active_connection() const noexcept -> std::optional<int> {
        const std::scoped_lock lock{mutex_};
        if (invalidated_ || connection_ == 0) {
            return std::nullopt;
        }
        return connection_;
    }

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
        const NotificationLayout layout = NotificationLayout::for_type(type);
        const auto bytes = ca::bytes_of(data, length);
        const auto window = layout.window_offset ? ca::read_pod<CGWindowID>(bytes, *layout.window_offset) : std::nullopt;
        const auto owner = layout.pid_offset ? ca::read_pod<pid_t>(bytes, *layout.pid_offset) : std::nullopt;
        const auto space = layout.space_offset ? ca::read_pod<std::uint64_t>(bytes, *layout.space_offset) : std::nullopt;
        CAWindowEventFields fields = 0U;
        if (window) {
            fields |= kCAWindowEventHasWindow;
        }
        if (owner) {
            fields |= kCAWindowEventHasOwner;
        }
        if (space) {
            fields |= kCAWindowEventHasSpace;
        }
        active(CAWindowEvent{
            .space = space.value_or(0U),
            .type = type,
            .window = window.value_or(kCGNullWindowID),
            .owner = owner.value_or(0),
            .fields = fields,
        });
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
        const auto _ = released;
        return was_active;
    }

    __attribute__((locks_excluded(mutex_))) auto teardown_on_main() noexcept -> void {
        if (source_) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source_.get(), kCFRunLoopCommonModes);
        }
        close_resources();
    }

private:
    __attribute__((locks_excluded(mutex_))) auto close_resources() noexcept -> void {
        if (mach_port_) {
            CFMachPortInvalidate(mach_port_.get());
        }
        const int cid = [&] __attribute__((locks_excluded(mutex_))) noexcept -> int {
            const std::scoped_lock lock{mutex_};
            return std::exchange(connection_, 0);
        }();
        if (cid != 0) {
            const CGError _ = SLSReleaseConnection(cid);
        }
    }

    ca::CfRef<CFMachPortRef> mach_port_;
    ca::CfRef<CFRunLoopSourceRef> source_;
    mutable std::mutex mutex_;
    WindowHandler _Nullable handler_ __attribute__((guarded_by(mutex_)));
    int connection_ __attribute__((guarded_by(mutex_)));
    bool invalidated_ __attribute__((guarded_by(mutex_))) = false;
};

}

@interface CAWindowObserver ()
@property (nonatomic, readonly) std::shared_ptr<WindowObserverState> state;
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
        const CGError _ = SLSReleaseConnection(connection);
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
        const CGError _ = SLSReleaseConnection(connection);
        _status = kCGErrorFailure;
        return self;
    }
    auto state = std::make_shared<WindowObserverState>(connection, std::move(mach_port), std::move(source), handler);
    const auto callback = [](std::uint32_t notification, void* _Nullable data, std::size_t length, void* _Nullable context) noexcept {
        if (context == nullptr) {
            return;
        }
        @autoreleasepool {
            static_cast<const WindowObserverState*>(context)->deliver(notification, data, length);
        }
    };
    CGError reg_error = kCGErrorSuccess;
    for (NSNumber* number in notifications) {
        reg_error = SLSRegisterConnectionNotifyProc(connection, callback, number.unsignedIntValue, state.get());
        if (reg_error != kCGErrorSuccess) {
            break;
        }
    }
    if (reg_error != kCGErrorSuccess) {
        const bool _ = state->begin_invalidate();
        _status = reg_error;
        return self;
    }
    _state = std::move(state);
    _status = kCGErrorSuccess;
    auto* const rl_source = _state->source();
    const std::shared_ptr<WindowObserverState> keep = _state;
    ca::run_on_main_async(^{
        if (!keep->is_invalidated() && rl_source != nullptr) {
            CFRunLoopAddSource(CFRunLoopGetMain(), rl_source, kCFRunLoopCommonModes);
        }
    });
    return self;
}

- (CGError)requestWindows:(NSArray<NSNumber*>*)windows {
    const std::shared_ptr<WindowObserverState> state = self.state;
    const CGError status = self.status;
    if (!state || status != kCGErrorSuccess) {
        return status == kCGErrorSuccess ? kCGErrorInvalidConnection : status;
    }
    const auto cid = state->active_connection();
    if (!cid) {
        return kCGErrorInvalidConnection;
    }
    std::vector<CGWindowID> ids;
    ids.reserve(windows.count);
    for (NSNumber* number in windows) {
        ids.push_back(number.unsignedIntValue);
    }
    return SLSRequestNotificationsForWindows(*cid, ids.data(), static_cast<int>(ids.size()));
}

- (void)invalidate {
    const std::shared_ptr<WindowObserverState> state = self.state;
    if (!state || !state->begin_invalidate()) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        state->teardown_on_main();
    });
}

- (void)dealloc {
    [self invalidate];
}

@end

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto pid_for_psn(int main_conn, const ProcessSerialNumber& serial) noexcept -> CAWSPIDResult {
    int owner_conn = 0;
    const CGError connected = SLSGetConnectionIDForPSN(main_conn, &serial, &owner_conn);
    if (connected != kCGErrorSuccess) {
        return CAWSPIDResult{.error = connected, .pid = 0};
    }
    pid_t pid = 0;
    const CGError error = SLSConnectionGetPID(owner_conn, &pid);
    return CAWSPIDResult{.error = error, .pid = pid};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" CAWSFocusedProcesses ca_ws_focused_processes(void) noexcept {
    CAWSFocusedProcesses result{
        .frontSerial = {0U, 0U},
        .keySerial = {0U, 0U},
        .frontError = kCGErrorSuccess,
        .keyError = kCGErrorSuccess,
        .frontPID = 0,
        .keyPID = 0,
        .flags = 0U,
    };
    const int main_conn = SLSMainConnectionID();
    result.frontError = SLPSGetFrontProcess(&result.frontSerial);
    if (result.frontError == kCGErrorSuccess) {
        result.flags |= kCAWSFocusHasFrontSerial;
        if (const CAWSPIDResult resolved = pid_for_psn(main_conn, result.frontSerial); resolved.error == kCGErrorSuccess) {
            result.frontPID = resolved.pid;
            result.flags |= kCAWSFocusHasFrontPID;
        }
    }
    std::uint8_t flag = 0U;
    result.keyError = SLPSGetKeyFocusProcess(&result.keySerial, &flag);
    if (result.keyError == kCGErrorSuccess) {
        result.flags |= kCAWSFocusHasKeySerial;
        if (const CAWSPIDResult resolved = pid_for_psn(main_conn, result.keySerial); resolved.error == kCGErrorSuccess) {
            result.keyPID = resolved.pid;
            result.flags |= kCAWSFocusHasKeyPID;
        }
    }
    return result;
}

extern "C" CAWSTarget ca_ws_target(pid_t pid, bool resolve_version) noexcept {
    CAWSTarget result{.serial = {0U, 0U}, .error = kCGErrorSuccess, .pid = pid, .version = 0U, .found = 0U};
    if (!SLPSFindProcessByPID(pid, &result.serial)) {
        return result;
    }
    result.found = 1U;
    if (!resolve_version) {
        return result;
    }
    int owner_conn = 0;
    result.error = SLSGetConnectionIDForPSN(SLSMainConnectionID(), &result.serial, &owner_conn);
    if (result.error != kCGErrorSuccess) {
        return result;
    }
    result.error = SLSConnectionGetPIDAndVersion(owner_conn, &result.pid, &result.version);
    return result;
}

extern "C" CAWSPIDResult ca_ws_psn_pid(ProcessSerialNumber serial) noexcept { return pid_for_psn(SLSMainConnectionID(), serial); }

extern "C" CAWSWindowHit ca_ws_find_window(CGPoint screen) noexcept {
    CGPoint point = screen;
    CGPoint local = CGPointZero;
    CGWindowID window = kCGNullWindowID;
    int owner_conn = 0;
    const CGError error = SLSFindWindowAndOwner(SLSMainConnectionID(), 0, 1, 0, &point, &local, &window, &owner_conn);
    if (error != kCGErrorSuccess) {
        return CAWSWindowHit{.local = local, .error = error, .window = window, .ownerPID = 0, .reserved = 0U};
    }
    pid_t owner_pid = 0;
    const CGError pid_error = SLSConnectionGetPID(owner_conn, &owner_pid);
    return CAWSWindowHit{.local = local, .error = pid_error, .window = window, .ownerPID = owner_pid, .reserved = 0U};
}

extern "C" CGError ca_ws_post_event_to_psn(CGEventRef event, ProcessSerialNumber serial) noexcept { return SLPSPostEventRecordTo(&serial, SLEventRecordPointer(event)); }

extern "C" void ca_ws_deliver_event(CGEventRef event, pid_t receiver, uint32_t version, CGPoint window_location, bool authenticate, bool set_window_location, bool to_system_tap) noexcept {
    @autoreleasepool {
        if (authenticate) {
            SLSEventAuthenticationMessage* const _Nullable message = [SLSEventAuthenticationMessage messageWithEventRecord:SLEventRecordPointer(event) pid:receiver version:version];
            if (message != nil) {
                SLSEventAuthenticationMessage* const nonnull_message = message;
                SLEventSetAuthenticationMessage(event, nonnull_message);
            }
        }
        if (set_window_location) {
            SLEventSetWindowLocation(event, window_location);
        }
        if (to_system_tap) {
            CGEventPost(kCGHIDEventTap, event);
        } else {
            CGEventPostToPid(receiver, event);
        }
    }
}

extern "C" CAWSUnresponsive ca_ws_unresponsive_status(ProcessSerialNumber serial) noexcept {
    double seconds = 0.0;
    std::uint32_t flags = 0U;
    const CGError error = SLSEventAppUnresponsiveStatus(SLSMainConnectionID(), &serial, &seconds, &flags);
    return CAWSUnresponsive{.seconds = seconds, .error = error, .flags = flags};
}

extern "C" CGImageRef _Nullable ca_ws_capture_window(CGWindowID window) noexcept {
    const ca::CfRef<CFArrayRef> images{SLSHWCaptureWindowList(SLSMainConnectionID(), &window, 1, kSLSWindowCaptureIgnoreGlobalClipShape | kSLSWindowCaptureBestResolution)};
    if (!images || CFArrayGetCount(images.get()) == 0) {
        return nullptr;
    }
    const auto image = (__bridge CGImageRef)(__bridge id)CFArrayGetValueAtIndex(images.get(), 0);
    return image != nullptr ? CGImageRetain(image) : nullptr;
}

extern "C" void ca_ws_query_window_spaces(NSArray<NSNumber*>* windows, void(CF_NOESCAPE ^ visitor)(CGWindowID window, CGWindowID parent, bool ordered_in, NSArray<NSNumber*>* spaces)) noexcept {
    @autoreleasepool {
        const ca::CfRef<SLSWindowQueryRef> query{SLSWindowQueryWindows(SLSMainConnectionID(), (__bridge CFArrayRef)windows, kSLSWindowQuerySpaces)};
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

extern "C" CGError ca_ws_permitted_front_add(ProcessSerialNumber serial) noexcept { return SLPSAddToPermittedFrontPSNList(&serial); }

extern "C" CGError ca_ws_permitted_front_remove(ProcessSerialNumber serial) noexcept { return SLPSRemoveFromPermittedFrontPSNList(&serial); }
