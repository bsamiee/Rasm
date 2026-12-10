#pragma once

#include <CoreFoundation/CFRunLoop.h>
#include <dispatch/dispatch.h>

#include <atomic>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <utility>

#include "rhino/runtime/boundary.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::move_constructible Work>
    requires std::invocable<Work&>
auto post(Work work) -> void {
    dispatch_async_f(dispatch_get_main_queue(), std::make_unique<Work>(std::move(work)).release(), [](void* _Nullable context) noexcept {
        contain([held = std::unique_ptr<Work>{static_cast<Work*>(context)}] { std::invoke(*held); });
    });
}

// --- [SERVICES] ------------------------------------------------------------------------

class Protected_region {
public:
    // --- [RETIREMENT]

    class Retire_node {
        friend Protected_region;

        std::shared_ptr<Retire_node> held_;
        Retire_node* _Nullable next_{nullptr};
    };

    // --- [LIFETIME]

    Protected_region() noexcept { ++depth; }

    Protected_region(Protected_region&&) = delete("Protected_region protects its declaring frame");
    auto operator=(Protected_region&&) -> Protected_region& = delete("Protected_region protects its declaring frame");

    ~Protected_region() noexcept {
        if (--depth == 0U && pending.load(std::memory_order_relaxed) != nullptr) {
            CFRunLoopSourceSignal(source);
            CFRunLoopWakeUp(CFRunLoopGetMain());
        }
    }

    // --- [DISPATCH]

    static auto prepare() -> std::expected<void, Refusal> {
        if (source == nullptr) {
            CFRunLoopSourceContext context{};
            context.perform = [](void* _Nullable) noexcept { drain(); };
            source = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context);
        }
        return require(source != nullptr, Refusal::out_of_memory).transform([] { CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes); });
    }

    static auto active() noexcept -> bool { return depth != 0U; }

    static auto end(std::shared_ptr<Retire_node> object) noexcept -> void {
        if (object != nullptr && (active() || !::RhinoIsMainThread())) {
            const Protected_region region;
            Retire_node& node = *object;
            node.held_ = std::move(object);
            while (!pending.compare_exchange_weak(node.next_, &node, std::memory_order_release, std::memory_order_relaxed)) {
            }
        }
    }

private:
    static auto drain() noexcept -> void {
        @autoreleasepool {
            Retire_node* due = nullptr;
            for (Retire_node* batch = active() ? nullptr : pending.exchange(nullptr, std::memory_order_acquire); batch != nullptr;) {
                batch = std::exchange(batch->next_, std::exchange(due, batch));
            }
            while (due != nullptr) {
                std::exchange(due, due->next_)->held_.reset();
            }
        }
    }

    static inline constinit thread_local std::uint32_t depth = 0U;
    static inline constinit std::atomic<Retire_node* _Nullable> pending{nullptr};
    static inline CFRunLoopSourceRef _Nullable source{nullptr};
};

}
