#include "rhino/values/callbacks.hpp"

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFRunLoop.h>
#include <pthread.h>

#include <algorithm>
#include <atomic>
#include <cstddef>
#include <expected>
#include <memory>
#include <optional>
#include <utility>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.hpp"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

struct Protected_region::Queue {
    std::atomic<std::size_t> active{};
    std::atomic<Retire_node* _Nullable> tail{};
    std::shared_ptr<Retire_node> head{};
    std::optional<CFRunLoopSourceRef> source{};
    Unfair_lock gate{};

    auto enqueue(std::shared_ptr<Retire_node> object) noexcept -> void {
        gate.run([&] noexcept {
            auto* const next = object.get();
            auto* const last = tail.load(std::memory_order::relaxed);
            if (next != last && !next->next_) {
                (last == nullptr ? head : last->next_) = std::move(object);
                tail.store(next, std::memory_order::relaxed);
            }
        });
    }

    auto pop() noexcept -> std::shared_ptr<Retire_node> {
        return gate.run([this] noexcept -> std::shared_ptr<Retire_node> {
            if (!head || active.load(std::memory_order::seq_cst) != 1UZ) {
                return {};
            }
            auto retired = std::move(head);
            head = std::move(retired->next_);
            if (!head) {
                tail.store(nullptr, std::memory_order::relaxed);
            }
            return retired;
        });
    }

    auto drain() noexcept -> void {
        const Protected_region region;
        auto remaining = gate.run([this] noexcept { return borrowed(tail.load(std::memory_order::relaxed)); });
        while (remaining) {
            auto retired = pop();
            if (!retired || retired.get() == &*remaining) {
                remaining.reset();
            }
            contain([&] { retired.reset(); });
        }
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

auto Protected_region::end(std::shared_ptr<Retire_node> object) noexcept -> void {
    if (object) {
        const Protected_region region;
        pending.active.load(std::memory_order::seq_cst) == 1UZ && pthread_main_np() != 0 ? contain([&] { object.reset(); }) : pending.enqueue(std::move(object));
    }
}

}
