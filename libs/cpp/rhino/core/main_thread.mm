#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "rhino/core/main_thread.hpp"

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFRunLoop.h>
#include <pthread.h>

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <mutex>
#include <utility>

#include "rhino/core/decoding.hpp"
#include "rhino/core/status.hpp"

namespace rasm::rhino {

// --- [SERVICES] ------------------------------------------------------------------------

constinit thread_local std::uint32_t Protected_region::depth{0U};
constinit std::once_flag Protected_region::source_ready{};
constinit std::atomic<Protected_region::Retire_node* _Nullable> Protected_region::pending{nullptr};
constinit std::atomic<CFRunLoopSourceRef _Nullable> Protected_region::source{nullptr};

auto Protected_region::signal_pending() noexcept -> void {
    if (auto* const ready = source.load(std::memory_order_seq_cst); ready != nullptr && pending.load(std::memory_order_seq_cst) != nullptr) {
        CFRunLoopSourceSignal(ready);
        CFRunLoopWakeUp(CFRunLoopGetMain());
    }
}

Protected_region::Protected_region() noexcept { ++depth; }

Protected_region::~Protected_region() noexcept {
    if (--depth == 0U) {
        signal_pending();
    }
}

auto Protected_region::prepare() -> std::expected<void, Refusal> {
    std::call_once(source_ready, [] {
        CFRunLoopSourceContext context{};
        context.perform = [](void* _Nullable) noexcept { drain(); };
        if (auto* const created = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context); created != nullptr) {
            CFRunLoopAddSource(CFRunLoopGetMain(), created, kCFRunLoopCommonModes);
            source.store(created, std::memory_order_seq_cst);
        }
    });
    return require(source.load(std::memory_order_seq_cst) != nullptr, Refusal::out_of_memory).transform(signal_pending);
}

auto Protected_region::active() noexcept -> bool { return depth != 0U; }

auto Protected_region::end(std::shared_ptr<Retire_node> object) noexcept -> void {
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

auto Protected_region::publish(Retire_node& node) noexcept -> void {
    node.next_ = pending.load(std::memory_order_relaxed);
    while (!pending.compare_exchange_weak(node.next_, &node, std::memory_order_seq_cst, std::memory_order_relaxed)) {
    }
}

auto Protected_region::drain() noexcept -> void {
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

}
