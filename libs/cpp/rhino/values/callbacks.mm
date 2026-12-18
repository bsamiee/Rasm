#include "rhino/values/callbacks.hpp"

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFRunLoop.h>
#include <pthread.h>

#include <algorithm>
#include <atomic>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.hpp"

namespace rhino::values {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto release_chain(std::shared_ptr<Protected_region::Retire_node> node, auto step) noexcept -> void {
    while (node != nullptr) {
        auto next = std::invoke(step, *node);
        contain([&node] { node.reset(); });
        node = std::move(next);
    }
}

}

// --- [SERVICES] ------------------------------------------------------------------------

struct Protected_region::Queue {
    Unfair_lock gate{};
    std::shared_ptr<Retire_node> head{};
    std::optional<Retire_node&> tail{};
    std::optional<CFRunLoopSourceRef> source{};

    auto enqueue(std::shared_ptr<Retire_node> object) noexcept -> void {
        gate.run([&] noexcept {
            constexpr auto keep = [] static noexcept {};
            const auto append = [&] noexcept {
                auto& link = tail ? tail->next_ : head;
                link = std::move(object);
                tail = std::optional<Retire_node&>{*link};
                waiting.fetch_add(1U, std::memory_order::seq_cst);
            };
            object->next_ != nullptr || (tail && object.get() == &*tail) ? keep() : append();
        });
    }

    auto detach() noexcept -> std::shared_ptr<Retire_node> {
        return gate.run([this] noexcept {
            const auto take_all = [this] noexcept {
                tail.reset();
                waiting.store(0U, std::memory_order::seq_cst);
                return std::exchange(head, nullptr);
            };
            return active.load(std::memory_order::seq_cst) == 1U ? take_all() : std::shared_ptr<Retire_node>{};
        });
    }
};

constinit std::atomic<std::size_t> Protected_region::active{};
constinit std::atomic<std::size_t> Protected_region::waiting{};
[[clang::no_destroy]] constinit Protected_region::Queue Protected_region::pending{};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Protected_region::prepare() -> std::expected<void, Rhino_error> {
    const auto install = [] {
        CFRunLoopSourceContext context{};
        context.perform = [](void* _Nullable) noexcept { drain(); };
        auto* const created = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context);
        return require(created != nullptr, Rhino_error::out_of_memory).transform([created] {
            CFRunLoopAddSource(CFRunLoopGetMain(), created, kCFRunLoopCommonModes);
            pending.source = created;
        });
    };
    const Protected_region region;
    return pending.gate.run([&] { return pending.source ? std::expected<void, Rhino_error>{} : install(); });
}

auto Protected_region::signal() noexcept -> void {
    const auto installed = pending.gate.run([] { return pending.source; });
    std::ranges::for_each(installed, [](CFRunLoopSourceRef source) static {
        CFRunLoopSourceSignal(source);
        CFRunLoopWakeUp(CFRunLoopGetMain());
    });
}

auto Protected_region::end(std::shared_ptr<Retire_node> object) noexcept -> void {
    constexpr auto quiet = [] static noexcept {};
    const auto retire = [&] noexcept {
        const auto defer = [&] noexcept {
            const Protected_region region;
            pending.enqueue(std::move(object));
        };
        const auto drop = [&] noexcept { contain([&object] { object.reset(); }); };
        active.load(std::memory_order::seq_cst) != 0U || pthread_main_np() == 0 ? defer() : drop();
    };
    object == nullptr ? quiet() : retire();
}

auto Protected_region::drain() noexcept -> void {
    @autoreleasepool {
        const Protected_region region;
        release_chain(pending.detach(), [](Retire_node& node) static noexcept { return std::exchange(node.next_, nullptr); });
    }
}

}
