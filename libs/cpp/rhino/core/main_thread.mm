#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "rhino/core/main_thread.hpp"

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFRunLoop.h>
#include <os/lock.h>
#include <pthread.h>

#include <algorithm>
#include <atomic>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <type_traits>
#include <utility>

#include "rhino/core/decoding.hpp"
#include "rhino/core/status.hpp"

namespace rasm::rhino {

// --- [SERVICES] ------------------------------------------------------------------------

namespace {

struct Unfair_lock {
    template <typename Work>
        requires std::invocable<Work&>
    auto run(Work work) const noexcept(std::is_nothrow_invocable_v<Work&>) {
        const std::scoped_lock guard{*this};
        return work();
    }

    auto lock() const noexcept -> void { os_unfair_lock_lock(&gate_); }

    auto unlock() const noexcept -> void { os_unfair_lock_unlock(&gate_); }

private:
    mutable os_unfair_lock gate_{OS_UNFAIR_LOCK_INIT};
};

constinit const Unfair_lock source_guard{};

}

struct Protected_region::Retirements {
    // --- [OWNERSHIP]

    auto enqueue(std::shared_ptr<Retire_node>& object) noexcept -> void {
        gate_.run([&] noexcept {
            Retire_node& node = *object;
            std::ranges::for_each(node.held_ ? std::nullopt : borrowed(&node), [&](Retire_node& added) {
                added.held_.swap(object);
                Retire_node*& next = tail_ == nullptr ? head_ : tail_->next_;
                next = &added;
                tail_ = &added;
                count_.fetch_add(1U, std::memory_order_seq_cst);
            });
            object.reset();
        });
    }

    auto pop() noexcept -> std::shared_ptr<Retire_node> {
        return gate_.run([this] noexcept {
            return borrowed(head_)
                .transform([this](Retire_node& node) {
                    head_ = std::exchange(node.next_, nullptr);
                    tail_ = head_ == nullptr ? nullptr : tail_;
                    count_.fetch_sub(1U, std::memory_order_seq_cst);
                    return std::exchange(node.held_, nullptr);
                })
                .value_or(nullptr);
        });
    }

    auto size() const noexcept -> std::size_t { return count_.load(std::memory_order_seq_cst); }

    // --- [STATE]

private:
    Unfair_lock gate_{};
    Retire_node* _Nullable head_{nullptr};
    Retire_node* _Nullable tail_{nullptr};
    std::atomic<std::size_t> count_{0U};
};

constinit thread_local std::uint32_t Protected_region::depth{0U};
constinit Protected_region::Retirements Protected_region::pending{};
constinit std::atomic<CFRunLoopSourceRef _Nullable> Protected_region::source{nullptr};

auto Protected_region::signal_pending() noexcept -> void {
    auto* const ready = active() ? nullptr : source.load(std::memory_order_seq_cst);
    const auto signaled = ready != nullptr && pending.size() != 0U ? std::optional{ready} : std::nullopt;
    std::ranges::for_each(signaled, [](CFRunLoopSourceRef installed) {
        CFRunLoopSourceSignal(installed);
        CFRunLoopWakeUp(CFRunLoopGetMain());
    });
}

Protected_region::Protected_region() noexcept { ++depth; }

Protected_region::~Protected_region() noexcept {
    --depth;
    signal_pending();
}

auto Protected_region::prepare() -> std::expected<void, Refusal> {
    return source_guard.run([] noexcept {
        const auto install = [] {
            CFRunLoopSourceContext context{};
            context.perform = [](void* _Nullable) noexcept { drain(); };
            auto* const created = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context);
            const auto installed = created != nullptr ? std::optional{created} : std::nullopt;
            return installed
                .transform([](CFRunLoopSourceRef ready) {
                    CFRunLoopAddSource(CFRunLoopGetMain(), ready, kCFRunLoopCommonModes);
                    source.store(ready, std::memory_order_seq_cst);
                    return true;
                })
                .value_or(false);
        };
        return require(source.load(std::memory_order_seq_cst) != nullptr || install(), Refusal::out_of_memory).transform(signal_pending);
    });
}

auto Protected_region::active() noexcept -> bool { return depth != 0U; }

auto Protected_region::end(std::shared_ptr<Retire_node> object) noexcept -> void {
    const bool defer = active() || pthread_main_np() == 0;
    std::ranges::for_each(defer && object ? borrowed(&object) : std::nullopt, [](std::shared_ptr<Retire_node>& held) {
        const Protected_region region;
        pending.enqueue(held);
    });
}

auto Protected_region::drain() noexcept -> void {
    @autoreleasepool {
        const auto count = active() ? 0U : pending.size();
        const Protected_region region;
        std::ranges::for_each(std::views::iota(std::size_t{0U}, count), [](std::size_t) { const auto owned = pending.pop(); });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto on_rhino_main_thread() noexcept -> bool { return pthread_main_np() != 0 && ::RhinoIsMainThread(); }

}
