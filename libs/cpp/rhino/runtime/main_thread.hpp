#pragma once

#include <CoreFoundation/CFRunLoop.h>
#include <dispatch/dispatch.h>

#include <atomic>
#include <concepts>
#include <expected>
#include <functional>
#include <memory>
#include <mutex>
#include <utility>

#include "rhino/runtime/boundary.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::move_constructible Work>
    requires std::invocable<Work&>
auto run_task(std::unique_ptr<Work> task) noexcept -> void {
    contain([&task] {
        if (task != nullptr) {
            std::invoke(*task);
        }
    });
}

template <std::move_constructible Work>
    requires std::invocable<Work&>
auto post(Work work) -> void {
    auto held = std::make_unique<Work>(std::move(work));
    dispatch_async_f(dispatch_get_main_queue(), held.release(), [](void* _Nullable context) noexcept -> void { run_task(std::unique_ptr<Work>{static_cast<Work*>(context)}); });
}

// --- [SERVICES] ------------------------------------------------------------------------

class Protected_region {
public:
    // --- [RETIREMENT]

    struct Retire_node {
        Retire_node* _Nullable next{nullptr};
        void (*_Nullable run)(void* _Nullable context) noexcept = nullptr;
        void* _Nullable context{nullptr};
    };

    template <typename Owner>
    struct Retire_holder final : Retire_node {
        std::shared_ptr<Owner> held;
    };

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

    ~Protected_region() noexcept {
        if (outermost == this) {
            outermost = nullptr;
            if (Retire_node* const deferred = std::exchange(head_, nullptr); deferred != nullptr) {
                enqueue_list(*deferred);
            }
        }
    }

    // --- [DISPATCH]

    static auto prepare() -> std::expected<void, Refusal> {
        bool ready = true;
        std::call_once(source_ready, [&ready] {
            CFRunLoopSourceContext context{
                .version = 0,
                .info = nullptr,
                .retain = nullptr,
                .release = nullptr,
                .copyDescription = nullptr,
                .equal = nullptr,
                .hash = nullptr,
                .schedule = nullptr,
                .cancel = nullptr,
                .perform = [](void* _Nullable) noexcept -> void { drain(); },
            };
            auto* const created = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context);
            if (created == nullptr) {
                ready = false;
                return;
            }
            auto* const main = CFRunLoopGetMain();
            CFRunLoopAddSource(main, created, kCFRunLoopCommonModes);
            main_loop = main;
            source = created;
        });
        return (ready && source != nullptr) ? std::expected<void, Refusal>{} : std::unexpected{Refusal::out_of_memory};
    }

    static auto active() noexcept -> bool { return outermost != nullptr; }

    template <typename Owner>
    static auto end(std::shared_ptr<Owner> object) noexcept -> void {
        if (!object) {
            return;
        }
        if (::RhinoIsMainThread() && outermost == nullptr) {
            object.reset();
            return;
        }
        auto& holder = object->retire_slot();
        holder.held = std::move(object);
        holder.context = &holder;
        holder.run = [](void* _Nullable context) noexcept -> void { const std::shared_ptr<Owner> drop = std::move(static_cast<Retire_holder<Owner>*>(context)->held); };
        retire(holder);
    }

    static auto retire(Retire_node& node) noexcept -> void {
        if (::RhinoIsMainThread() && outermost != nullptr) {
            node.next = std::exchange(outermost->head_, &node);
            return;
        }
        push_pending(node);
        signal();
    }

private:
    static auto push_pending(Retire_node& node) noexcept -> void {
        node.next = pending.load(std::memory_order_relaxed);
        while (!pending.compare_exchange_weak(node.next, &node, std::memory_order_release, std::memory_order_relaxed)) {
        }
    }

    static auto enqueue_list(Retire_node& head) noexcept -> void {
        for (Retire_node* cursor = &head; cursor != nullptr;) {
            Retire_node* const next = cursor->next;
            push_pending(*cursor);
            cursor = next;
        }
        signal();
    }

    static auto signal() noexcept -> void {
        if (source != nullptr && main_loop != nullptr) {
            CFRunLoopSourceSignal(source);
            CFRunLoopWakeUp(main_loop);
        }
    }

    static auto drain() noexcept -> void {
        @autoreleasepool {
            Retire_node* batch = pending.exchange(nullptr, std::memory_order_acq_rel);
            if (batch == nullptr) {
                return;
            }
            if (outermost != nullptr) {
                while (batch != nullptr) {
                    Retire_node* const next = batch->next;
                    batch->next = std::exchange(outermost->head_, batch);
                    batch = next;
                }
                return;
            }
            Retire_node* ordered = nullptr;
            while (batch != nullptr) {
                Retire_node* const next = batch->next;
                batch->next = ordered;
                ordered = batch;
                batch = next;
            }
            while (ordered != nullptr) {
                Retire_node* const next = ordered->next;
                ordered->next = nullptr;
                if (ordered->run != nullptr) {
                    ordered->run(ordered->context);
                }
                ordered = next;
            }
        }
    }

    static inline constinit thread_local Protected_region* _Nullable outermost = nullptr;
    static inline constinit std::atomic<Retire_node* _Nullable> pending{nullptr};
    static inline std::once_flag source_ready{};
    static inline CFRunLoopRef _Nullable main_loop{nullptr};
    static inline CFRunLoopSourceRef _Nullable source{nullptr};

    Retire_node* _Nullable head_{nullptr};
};

}
