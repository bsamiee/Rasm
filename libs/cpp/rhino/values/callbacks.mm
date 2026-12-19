#include "rhino/values/callbacks.hpp"

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFRunLoop.h>
#include <pthread.h>

#include <algorithm>
#include <atomic>
#include <cstddef>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <type_traits>
#include <utility>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.hpp"

namespace rhino::values {

// --- [SERVICES] ------------------------------------------------------------------------

struct Protected_region::Queue {
    std::atomic<std::size_t> active{};
    std::atomic<std::size_t> waiting{};
    std::shared_ptr<Retire_node> head{};
    std::optional<Retire_node&> tail{};
    std::optional<CFRunLoopSourceRef> source{};
    Unfair_lock gate{};

    auto enqueue(std::shared_ptr<Retire_node> object) noexcept -> void {
        gate.run([&] noexcept {
            const auto append = [&] noexcept {
                auto& destination = tail ? tail->next_ : head;
                destination = std::move(object);
                tail = std::optional<Retire_node&>{*destination};
                return 1UZ;
            };
            const bool queued = object->next_ || (tail && object.get() == &*tail);
            waiting.fetch_add(queued ? 0UZ : append(), std::memory_order::relaxed);
        });
    }

    auto pop() noexcept -> std::shared_ptr<Retire_node> {
        const auto last = [this] noexcept {
            tail.reset();
            return std::exchange(head, nullptr);
        };
        const auto take = [&] noexcept {
            waiting.fetch_sub(1U, std::memory_order::relaxed);
            return head->next_ ? std::exchange(head, std::move(head->next_)) : last();
        };
        return gate.run([&] noexcept { return active.load(std::memory_order::seq_cst) == 1U ? take() : nullptr; });
    }

    static auto release(std::shared_ptr<Retire_node> object) noexcept -> void {
        contain([&object] { object.reset(); });
    }

    template <typename Step>
        requires std::is_nothrow_invocable_v<Step&, std::shared_ptr<Retire_node>>
    auto drain(Step step) noexcept -> void {
        const Protected_region region;
        for (auto remaining = waiting.load(std::memory_order::relaxed); auto object = remaining == 0UZ ? nullptr : pop(); --remaining) {
            std::invoke(step, std::move(object));
        }
    }
};

[[clang::no_destroy]] constinit Protected_region::Queue Protected_region::pending{};

Protected_region::Protected_region() noexcept { pending.active.fetch_add(1U, std::memory_order::seq_cst); }

auto Protected_region::prepare() -> std::expected<void, Rhino_error> {
    const auto install = [] {
        CFRunLoopSourceContext context{};
        context.perform = [](void* _Nullable) noexcept { pending.drain(Queue::release); };
        auto* const created = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context);
        return require(created != nullptr, Rhino_error::out_of_memory).transform([created] {
            CFRunLoopAddSource(CFRunLoopGetMain(), created, kCFRunLoopCommonModes);
            pending.source = created;
            CFRelease(created);
        });
    };
    const Protected_region region;
    return pending.gate.run([&] { return pending.source ? std::expected<void, Rhino_error>{} : install(); });
}

Protected_region::~Protected_region() noexcept {
    const bool wake = pending.active.fetch_sub(1U, std::memory_order::seq_cst) == 1U && pending.waiting.load(std::memory_order::relaxed) != 0U;
    const auto installed = wake ? pending.gate.run([] { return pending.source; }) : std::nullopt;
    std::ranges::for_each(installed, [](CFRunLoopSourceRef source) static {
        CFRunLoopSourceSignal(source);
        CFRunLoopWakeUp(CFRunLoopGetMain());
    });
}

auto Protected_region::end(std::shared_ptr<Retire_node> object) noexcept -> void {
    const Protected_region region;
    const bool defer = object && (pending.active.load(std::memory_order::seq_cst) != 1U || pthread_main_np() == 0);
    defer ? pending.enqueue(std::move(object)) : Queue::release(std::move(object));
}

}
