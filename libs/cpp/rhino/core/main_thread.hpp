#pragma once

#include <CoreFoundation/CFRunLoop.h>
#include <dispatch/dispatch.h>
#include <os/lock.h>

#include <atomic>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <mutex>
#include <type_traits>
#include <utility>

#include "rhino/core/boundary.hpp"
#include "rhino/core/status.hpp"

namespace rasm::rhino {

// --- [SERVICES] ------------------------------------------------------------------------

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

class Protected_region {
public:
    // --- [RETIREMENT]

    class Retire_node {
        friend Protected_region;

    public:
        Retire_node() noexcept = default;
        ~Retire_node() = default;
        Retire_node(Retire_node&&) = delete("Retire_node sits in the intrusive retirement queue by address");
        auto operator=(Retire_node&&) -> Retire_node& = delete("Retire_node sits in the intrusive retirement queue by address");

    private:
        std::shared_ptr<Retire_node> held_{};
        Retire_node* _Nullable next_{nullptr};
    };

    // --- [LIFETIME]

    Protected_region() noexcept;

    Protected_region(Protected_region&&) = delete("Protected_region protects its declaring frame");
    auto operator=(Protected_region&&) -> Protected_region& = delete("Protected_region protects its declaring frame");

    ~Protected_region() noexcept;

    // --- [DISPATCH]

    static auto prepare() -> std::expected<void, Refusal>;
    static auto active() noexcept -> bool;
    static auto end(std::shared_ptr<Retire_node> object) noexcept -> void;

private:
    struct Retirements;

    static thread_local std::uint32_t depth;
    static Retirements pending;
    static std::atomic<CFRunLoopSourceRef _Nullable> source;

    static auto signal_pending() noexcept -> void;
    static auto drain() noexcept -> void;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto on_rhino_main_thread() noexcept -> bool;

template <std::move_constructible Work>
    requires std::invocable<Work&>
auto post(Work work) -> void {
    dispatch_async_f(dispatch_get_main_queue(), std::make_unique<Work>(std::move(work)).release(), [](void* _Nullable context) noexcept {
        contain([held = std::unique_ptr<Work>{static_cast<Work*>(context)}] { std::invoke(*held); });
    });
}

}
