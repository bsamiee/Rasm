#pragma once

#include <CoreFoundation/CFRunLoop.h>
#include <dispatch/dispatch.h>
#include <pthread.h>

#include <atomic>
#include <concepts>
#include <cstddef>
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

    public:
        Retire_node() noexcept = default;

        Retire_node(const Retire_node&) noexcept {}

        auto operator=(const Retire_node&) noexcept -> Retire_node& { return *this; }

    private:
        std::atomic<std::size_t> retirements_{0U};
        std::shared_ptr<Retire_node> held_;
        Retire_node* _Nullable next_{nullptr};
    };

    // --- [LIFETIME]

    Protected_region() noexcept { ++depth; }

    Protected_region(Protected_region&&) = delete("Protected_region protects its declaring frame");
    auto operator=(Protected_region&&) -> Protected_region& = delete("Protected_region protects its declaring frame");

    ~Protected_region() noexcept {
        if (--depth == 0U) {
            signal_pending();
        }
    }

    // --- [DISPATCH]

    static auto prepare() -> std::expected<void, Refusal> {
        auto ready = source.load();
        if (ready == nullptr) {
            CFRunLoopSourceContext context{};
            context.perform = [](void* _Nullable) noexcept { drain(); };
            ready = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context);
            if (ready != nullptr) {
                CFRunLoopAddSource(CFRunLoopGetMain(), ready, kCFRunLoopCommonModes);
                source.store(ready);
            }
        }
        return require(ready != nullptr, Refusal::out_of_memory).transform(signal_pending);
    }

    static auto active() noexcept -> bool { return depth != 0U; }

    static auto end(std::shared_ptr<Retire_node> object) noexcept -> void {
        if (object != nullptr && (active() || pthread_main_np() == 0)) {
            const Protected_region region;
            Retire_node& node = *object;
            if (node.retirements_.fetch_add(1U, std::memory_order_acq_rel) == 0U) {
                node.held_ = std::move(object);
                publish(node);
            } else {
                object.reset();
                node.retirements_.fetch_sub(1U, std::memory_order_release);
            }
        }
    }

private:
    static auto signal_pending() noexcept -> void {
        if (const auto ready = source.load(); ready != nullptr && pending.load() != nullptr) {
            CFRunLoopSourceSignal(ready);
            CFRunLoopWakeUp(CFRunLoopGetMain());
        }
    }

    static auto publish(Retire_node& node) noexcept -> void {
        while (!pending.compare_exchange_weak(node.next_, &node, std::memory_order_seq_cst, std::memory_order_relaxed)) {
        }
    }

    static auto drain() noexcept -> void {
        @autoreleasepool {
            Retire_node* due = nullptr;
            for (Retire_node* batch = active() ? nullptr : pending.exchange(nullptr, std::memory_order_acquire); batch != nullptr;) {
                batch = std::exchange(batch->next_, std::exchange(due, batch));
            }
            while (due != nullptr) {
                Retire_node& node = *std::exchange(due, due->next_);
                node.next_ = nullptr;
                auto held = std::exchange(node.held_, nullptr);
                std::size_t expected = 1U;
                if (!node.retirements_.compare_exchange_strong(expected, 0U, std::memory_order_acq_rel, std::memory_order_relaxed)) {
                    node.held_ = std::move(held);
                    publish(node);
                    signal_pending();
                }
            }
        }
    }

    static inline constinit thread_local std::uint32_t depth = 0U;
    static inline constinit std::atomic<Retire_node* _Nullable> pending{nullptr};
    static inline constinit std::atomic<CFRunLoopSourceRef _Nullable> source{nullptr};
};

}
