#include "rhino/core/main_thread.hpp"

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFRunLoop.h>
#include <pthread.h>

#include <algorithm>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>

#include "rhino/core/decoding.hpp"
#include "rhino/core/status.hpp"

namespace rasm::rhino {

// --- [SERVICES] ------------------------------------------------------------------------

namespace {

constinit const Unfair_lock source_guard{};

}

struct Protected_region::Retirements {
    // --- [OWNERSHIP]

    auto enqueue(std::shared_ptr<Retire_node>& object) noexcept -> void {
        gate_.run([&] noexcept {
            const auto unqueued = [](const Retire_node& node) static { return node.held_ == nullptr; };
            std::ranges::for_each(std::views::single(std::ref(*object)) | std::views::filter(unqueued), [&](Retire_node& added) {
                added.held_.swap(object);
                Retire_node*& next = tail_ == nullptr ? head_ : tail_->next_;
                next = &added;
                tail_ = &added;
                waiting.fetch_add(1U, std::memory_order_seq_cst);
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
                    waiting.fetch_sub(1U, std::memory_order_relaxed);
                    return std::exchange(node.held_, nullptr);
                })
                .value_or(nullptr);
        });
    }

    // --- [STATE]

private:
    Unfair_lock gate_{};
    Retire_node* _Nullable head_{nullptr};
    Retire_node* _Nullable tail_{nullptr};
};

constinit thread_local std::uint32_t Protected_region::depth{0U};
constinit Protected_region::Retirements Protected_region::pending{};
constinit std::atomic<std::size_t> Protected_region::waiting{0U};
constinit std::atomic<CFRunLoopSourceRef _Nullable> Protected_region::source{nullptr};

auto Protected_region::signal(CFRunLoopSourceRef _Nonnull installed) noexcept -> void {
    CFRunLoopSourceSignal(installed);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

auto Protected_region::prepare() -> std::expected<void, Refusal> {
    return source_guard.run([] noexcept {
        const auto install = [] {
            CFRunLoopSourceContext context{};
            context.perform = [](void* _Nullable) noexcept { drain(); };
            auto* const created = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context);
            return require(created != nullptr, Refusal::out_of_memory).transform([created] {
                CFRunLoopAddSource(CFRunLoopGetMain(), created, kCFRunLoopCommonModes);
                source.store(created, std::memory_order_seq_cst);
            });
        };
        return (source.load(std::memory_order_seq_cst) == nullptr ? install() : std::expected<void, Refusal>{}).transform([] static { std::ranges::for_each(ready(), signal); });
    });
}

auto Protected_region::end(std::shared_ptr<Retire_node> object) noexcept -> void {
    const auto deferred = [](const std::shared_ptr<Retire_node>& held) static { return held != nullptr && (active() || pthread_main_np() == 0); };
    std::ranges::for_each(std::views::single(std::ref(object)) | std::views::filter(deferred), [](std::shared_ptr<Retire_node>& held) {
        const Protected_region region;
        pending.enqueue(held);
    });
}

auto Protected_region::drain() noexcept -> void {
    @autoreleasepool {
        const auto count = active() ? 0U : waiting.load(std::memory_order_relaxed);
        const Protected_region region;
        std::ranges::for_each(std::views::indices(count), [](std::size_t) static { const auto _ = pending.pop(); });
    }
}

}
