#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <mutex>
#include <optional>
#include <span>
#include <utility>
#include <vector>

#include "CAutomation.h"
#include "cf.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

using WindowHandler = void (^)(CAWindowEvent event);

}

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(sizeof(CAWindowEvent) == 24U);
static_assert(sizeof(CAWSFocusedProcesses) == 36U);
static_assert(sizeof(CAWSTarget) == 24U);
static_assert(sizeof(CAWSWindowHit) == 32U);
static_assert(sizeof(CAWSUnresponsive) == 16U);

// --- [MODELS] --------------------------------------------------------------------------

namespace {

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
    WindowObserverState(int connection, WindowHandler handler) noexcept
        : handler_{[handler copy]}, connection_{connection} {}

    WindowObserverState(const WindowObserverState&) = delete("window observer owns SkyLight connection and run loop source");
    WindowObserverState(WindowObserverState&&) = delete("window observer owns SkyLight connection and run loop source");
    auto operator=(const WindowObserverState&) -> WindowObserverState& = delete("window observer owns SkyLight connection and run loop source");
    auto operator=(WindowObserverState&&) -> WindowObserverState& = delete("window observer owns SkyLight connection and run loop source");

    ~WindowObserverState() { close_resources(); }

    static auto open(NSArray<NSNumber*>* notifications, WindowHandler handler) noexcept -> std::expected<std::shared_ptr<WindowObserverState>, CGError> {
        int connection = 0;
        const CGError opened = SLSNewConnection(0, &connection);
        if (opened != kCGErrorSuccess) {
            return std::unexpected{opened};
        }
        auto state = std::make_shared<WindowObserverState>(connection, handler);
        mach_port_t port = MACH_PORT_NULL;
        const CGError port_error = SLSGetEventPort(connection, &port);
        if (port_error != kCGErrorSuccess) {
            return std::unexpected{port_error};
        }
        const CFMachPortCallBack drain = [](CFMachPortRef, void*, CFIndex, void* info) noexcept {
            if (const auto active = static_cast<const WindowObserverState*>(info)->active_connection()) {
                while (const ca::CfRef<CGEventRef> next{SLEventCreateNextEvent(*active)}) {
                }
            }
        };
        CFMachPortContext context{.version = 0, .info = state.get(), .retain = nullptr, .release = nullptr, .copyDescription = nullptr};
        state->mach_port_.reset(CFMachPortCreateWithPort(kCFAllocatorDefault, port, drain, &context, nullptr));
        state->source_.reset(state->mach_port_ ? CFMachPortCreateRunLoopSource(kCFAllocatorDefault, state->mach_port_.get(), 0) : nullptr);
        if (!state->source_) {
            return std::unexpected{kCGErrorFailure};
        }
        const auto callback = [](std::uint32_t notification, void* _Nullable data, std::size_t length, void* _Nullable context_state) noexcept {
            @autoreleasepool {
                static_cast<const WindowObserverState*>(context_state)->deliver(notification, ca::bytes_of(data, length));
            }
        };
        for (NSNumber* number in notifications) {
            const CGError refused = SLSRegisterConnectionNotifyProc(connection, callback, number.unsignedIntValue, state.get());
            if (refused != kCGErrorSuccess) {
                return std::unexpected{refused};
            }
        }
        return state;
    }

    auto source() const noexcept -> CFRunLoopSourceRef { return source_.get(); }

    __attribute__((locks_excluded(mutex_))) auto active_connection() const noexcept -> std::optional<int> {
        const std::scoped_lock lock{mutex_};
        if (handler_ == nil || connection_ == 0) {
            return std::nullopt;
        }
        return connection_;
    }

    __attribute__((locks_excluded(mutex_))) auto current_handler() const noexcept -> WindowHandler _Nullable {
        const std::scoped_lock lock{mutex_};
        return handler_;
    }

    auto deliver(std::uint32_t raw_type, std::span<const std::byte> bytes) const noexcept -> void {
        const WindowHandler _Nullable active = current_handler();
        if (active == nil) {
            return;
        }
        const auto type = static_cast<SLSWindowNotification>(raw_type);
        const NotificationLayout layout = NotificationLayout::for_type(type);
        const auto window = layout.window_offset.and_then([bytes](std::size_t offset) noexcept { return ca::read_pod<CGWindowID>(bytes, offset); });
        const auto owner = layout.pid_offset.and_then([bytes](std::size_t offset) noexcept { return ca::read_pod<pid_t>(bytes, offset); });
        const auto space = layout.space_offset.and_then([bytes](std::size_t offset) noexcept { return ca::read_pod<std::uint64_t>(bytes, offset); });
        active(CAWindowEvent{
            .space = space.value_or(0U),
            .type = type,
            .window = window.value_or(kCGNullWindowID),
            .owner = owner.value_or(0),
            .fields = (window ? CAWindowEventFieldsHasWindow : 0U) | (owner ? CAWindowEventFieldsHasOwner : 0U) | (space ? CAWindowEventFieldsHasSpace : 0U),
        });
    }

    __attribute__((locks_excluded(mutex_))) auto take_handler() noexcept -> WindowHandler _Nullable {
        const std::scoped_lock lock{mutex_};
        return std::exchange(handler_, nil);
    }

    auto teardown_on_main() noexcept -> void {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source_.get(), kCFRunLoopCommonModes);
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
            SLSReleaseConnection(cid);
        }
    }

    ca::CfRef<CFMachPortRef> mach_port_;
    ca::CfRef<CFRunLoopSourceRef> source_;
    mutable std::mutex mutex_;
    WindowHandler _Nullable handler_ __attribute__((guarded_by(mutex_)));
    int connection_ __attribute__((guarded_by(mutex_)));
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
    const auto opened = WindowObserverState::open(notifications, handler);
    if (!opened) {
        _status = opened.error();
        return self;
    }
    _state = *opened;
    _status = kCGErrorSuccess;
    const std::shared_ptr<WindowObserverState> state = _state;
    ca::run_on_main_async(^{
        if (state->current_handler() != nil) {
            CFRunLoopAddSource(CFRunLoopGetMain(), state->source(), kCFRunLoopCommonModes);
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
    if (!state || state->take_handler() == nil) {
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
    const int main_conn = SLSMainConnectionID();
    const auto resolve = [main_conn](CGError error, const ProcessSerialNumber& serial) noexcept {
        return error == kCGErrorSuccess ? pid_for_psn(main_conn, serial) : CAWSPIDResult{.error = error, .pid = 0};
    };
    ProcessSerialNumber front{};
    const CGError front_error = SLPSGetFrontProcess(&front);
    const CAWSPIDResult front_pid = resolve(front_error, front);
    ProcessSerialNumber key{};
    std::uint8_t flag = 0U;
    const CGError key_error = SLPSGetKeyFocusProcess(&key, &flag);
    const CAWSPIDResult key_pid = resolve(key_error, key);
    return CAWSFocusedProcesses{
        .front_serial = front,
        .key_serial = key,
        .front_error = front_error,
        .key_error = key_error,
        .front_pid = front_pid.error == kCGErrorSuccess ? front_pid.pid : 0,
        .key_pid = key_pid.error == kCGErrorSuccess ? key_pid.pid : 0,
        .flags = (front_error == kCGErrorSuccess ? CAWSFocusFlagsHasFrontSerial : 0U)
                 | (key_error == kCGErrorSuccess ? CAWSFocusFlagsHasKeySerial : 0U)
                 | (front_pid.error == kCGErrorSuccess ? CAWSFocusFlagsHasFrontPID : 0U)
                 | (key_pid.error == kCGErrorSuccess ? CAWSFocusFlagsHasKeyPID : 0U),
    };
}

extern "C" CAWSTarget ca_ws_target(pid_t pid, bool resolve_version) noexcept {
    CAWSTarget result{.serial = {}, .error = kCGErrorSuccess, .pid = pid, .version = 0U, .found = 0U};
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
        return CAWSWindowHit{.local = local, .error = error, .window = window, .owner_pid = 0, .reserved = 0U};
    }
    pid_t owner_pid = 0;
    const CGError pid_error = SLSConnectionGetPID(owner_conn, &owner_pid);
    return CAWSWindowHit{.local = local, .error = pid_error, .window = window, .owner_pid = owner_pid, .reserved = 0U};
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
        const ca::CfRef<SLSWindowIteratorRef> iterator{query ? SLSWindowQueryResultCopyWindows(query.get()) : nullptr};
        while (iterator && SLSWindowIteratorAdvance(iterator.get())) {
            NSMutableArray<NSNumber*>* const spaces = [[NSMutableArray alloc] init];
            const ca::CfRef<SLSSpaceIteratorRef> space_iterator{SLSWindowIteratorCopySpaces(iterator.get())};
            while (space_iterator && SLSSpaceIteratorAdvance(space_iterator.get())) {
                [spaces addObject:@(SLSSpaceIteratorGetSpaceID(space_iterator.get()))];
            }
            visitor(
                SLSWindowIteratorGetWindowID(iterator.get()), SLSWindowIteratorGetParentID(iterator.get()), (SLSWindowIteratorGetSpaceAttributes(iterator.get()) & kSLSSpaceOrderedIn) != 0U, spaces);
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
