#pragma once

#include <CoreFoundation/CoreFoundation.h>
#import <Foundation/NSTimer.h>

#include <chrono>
#include <concepts>
#include <functional>
#include <memory>
#include <type_traits>
#include <utility>
#include <vector>

namespace rasm::rhino {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::move_constructible Work>
    requires std::invocable<const Work&>
auto post(Work work) -> void {
    auto* const main = CFRunLoopGetMain();
    const Work* const held = std::make_unique<const Work>(std::move(work)).release();
    CFRunLoopPerformBlock(main, kCFRunLoopCommonModes, ^{
        const std::unique_ptr<const Work> owned{held};
        std::invoke(*owned);
    });
    CFRunLoopWakeUp(main);
}

// --- [SERVICES] ------------------------------------------------------------------------

class Protected_region {
public:
    // --- [LIFETIME]

    Protected_region() noexcept {
        if (outermost == nullptr) {
            outermost = this;
        }
    }

    Protected_region(const Protected_region&) = delete("Protected_region protects its declaring frame");
    Protected_region(Protected_region&&) = delete("Protected_region protects its declaring frame");
    auto operator=(const Protected_region&) -> Protected_region& = delete("Protected_region protects its declaring frame");
    auto operator=(Protected_region&&) -> Protected_region& = delete("Protected_region protects its declaring frame");

    ~Protected_region() {
        if (outermost == this) {
            outermost = nullptr;
            for (std::shared_ptr<void>& object : retired_) {
                retire(std::move(object));
            }
        }
    }

    // --- [RETIREMENT]

    static auto end(std::shared_ptr<void> object) -> void {
        if (::RhinoIsMainThread() && outermost == nullptr) {
            object.reset();
        } else {
            retire(std::move(object));
        }
    }

    static auto retire(std::shared_ptr<void> object) -> void {
        post([retired = std::move(object)] {
            if (outermost != nullptr) {
                outermost->retired_.push_back(retired);
            }
        });
    }

private:
    static inline constinit thread_local Protected_region* outermost = nullptr;

    std::vector<std::shared_ptr<void>> retired_;
};

class Timer {
public:
    template <std::move_constructible Work>
        requires std::invocable<const Work&>
    auto arm(std::chrono::duration<double> delay, Work work) -> void {
        const std::shared_ptr<const Work> held = std::make_shared<const Work>(std::move(work));
        timer_.reset((__bridge_retained CFRunLoopTimerRef)[NSTimer timerWithTimeInterval:delay.count()
                                                                                 repeats:NO
                                                                                   block:^(NSTimer* _Nonnull) {
                                                                                       std::invoke(*held);
                                                                                   }]);
        CFRunLoopAddTimer(CFRunLoopGetMain(), timer_.get(), kCFRunLoopCommonModes);
    }

    auto disarm() noexcept -> void { timer_.reset(); }

private:
    struct Invalidation {
        auto operator()(CFRunLoopTimerRef timer) const noexcept -> void {
            CFRunLoopTimerInvalidate(timer);
            CFRelease(timer);
        }
    };

    std::unique_ptr<std::remove_pointer_t<CFRunLoopTimerRef>, Invalidation> timer_;
};

}
