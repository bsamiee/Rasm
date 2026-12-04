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
        if (SLSMainConnectionID() == 0) {
            return std::unexpected{kCGErrorInvalidConnection};
        }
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
        const SLSConnectionNotifyProc callback = [](std::uint32_t notification, void* _Nullable data, std::size_t length, void* _Nullable context_state, SLSConnectionID) noexcept {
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
