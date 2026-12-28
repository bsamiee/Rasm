#include "threads.hpp"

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
#include <utility>

#include "arguments.hpp"
#include "boundary.hpp"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/requirements.hpp"
#include "data/outcomes/traversal.hpp"
#include "errors.hpp"

using data::outcomes::borrowed;
using data::outcomes::iterate;
using data::outcomes::require;

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

struct Protected_region::Queue {
    std::atomic<std::size_t> active{};
    std::atomic<Retire_node* _Nullable> tail{};
    std::shared_ptr<Retire_node> head{};
    std::optional<CFRunLoopSourceRef> source{};
    Unfair_lock gate{};

    auto enqueue(std::shared_ptr<Retire_node> object) noexcept -> std::shared_ptr<Retire_node> {
        return gate.run([&] noexcept {
            const auto append = [&] {
                auto* const last = tail.exchange(object.get(), std::memory_order::relaxed);
                return std::exchange(last == nullptr ? head : last->next_, std::move(object));
            };
            const bool declined = !object || object.get() == tail.load(std::memory_order::relaxed) || object->next_;
            return declined ? std::move(object) : append();
        });
    }

    auto pop() noexcept -> std::shared_ptr<Retire_node> {
        return gate.run([this] noexcept {
            auto retired = head && active.load(std::memory_order::seq_cst) == 1UZ ? std::move(head) : std::shared_ptr<Retire_node>{};
            std::ranges::for_each(borrowed(retired.get()), [this](Retire_node& node) {
                auto* last = &node;
                head = std::move(node.next_);
                tail.compare_exchange_strong(last, nullptr, std::memory_order::relaxed);
            });
            return retired;
        });
    }

    auto drain() noexcept -> void {
        const Protected_region region;
        std::ranges::for_each(gate.run([this] noexcept { return borrowed(tail.load(std::memory_order::relaxed)); }), [this](Retire_node& last) {
            iterate(std::ref(last), [this](std::reference_wrapper<Retire_node> until) {
                auto retired = pop();
                const auto remaining = retired && retired.get() != &until.get() ? std::optional{until} : std::nullopt;
                contain([&] { retired.reset(); });
                return remaining;
            });
        });
    }
};

[[clang::no_destroy]] constinit Protected_region::Queue Protected_region::pending{};

// --- [OPERATIONS] ----------------------------------------------------------------------

Protected_region::Protected_region() noexcept { pending.active.fetch_add(1UZ, std::memory_order::seq_cst); }

auto Protected_region::prepare() -> std::expected<void, Rhino_error> {
    const auto install = [] {
        CFRunLoopSourceContext context{};
        context.perform = [](void* _Nullable) noexcept { pending.drain(); };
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
    const bool wake = pending.active.fetch_sub(1UZ, std::memory_order::seq_cst) == 1UZ && pending.tail.load(std::memory_order::relaxed) != nullptr;
    const auto installed = wake ? pending.gate.run([] { return pending.source; }) : std::nullopt;
    std::ranges::for_each(installed, [](CFRunLoopSourceRef source) static {
        CFRunLoopSourceSignal(source);
        CFRunLoopWakeUp(CFRunLoopGetMain());
    });
}

auto Protected_region::retire(std::shared_ptr<Retire_node> object) noexcept -> void {
    const Protected_region region;
    const bool immediate = pending.active.load(std::memory_order::seq_cst) == 1UZ && pthread_main_np() != 0;
    auto released = immediate ? std::move(object) : pending.enqueue(std::move(object));
    contain([&] { released.reset(); });
}

}
