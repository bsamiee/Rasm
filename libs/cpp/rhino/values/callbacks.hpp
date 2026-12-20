#pragma once

#include <dispatch/dispatch.h>
#include <os/lock.h>

#include <concepts>
#include <expected>
#include <functional>
#include <memory>
#include <mutex>
#include <type_traits>
#include <utility>

#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.hpp"

namespace rhino::values {

// --- [SERVICES] ------------------------------------------------------------------------

struct Unfair_lock {
    constexpr Unfair_lock() noexcept = default;
    Unfair_lock(Unfair_lock&&) = delete("os_unfair_lock identifies waiters by the address of the lock");
    auto operator=(Unfair_lock&&) -> Unfair_lock& = delete("os_unfair_lock identifies waiters by the address of the lock");

    template <typename Work>
        requires std::invocable<Work>
    auto run(Work&& work) const noexcept(std::is_nothrow_invocable_r_v<std::decay_t<std::invoke_result_t<Work>>, Work>) {
        const std::scoped_lock guard{*this};
        return std::invoke(std::forward<Work>(work));
    }

    auto lock() const noexcept -> void { os_unfair_lock_lock(&gate_); }

    auto unlock() const noexcept -> void { os_unfair_lock_unlock(&gate_); }

private:
    mutable os_unfair_lock gate_{OS_UNFAIR_LOCK_INIT};
};

class Protected_region {
public:
    class Retire_node {
        friend Protected_region;

    public:
        Retire_node() noexcept = default;
        Retire_node(Retire_node&&) = delete("the retirement queue links objects by address");
        auto operator=(Retire_node&&) -> Retire_node& = delete("the retirement queue links objects by address");

    private:
        std::shared_ptr<Retire_node> next_;
    };

    Protected_region() noexcept;

    Protected_region(Protected_region&&) = delete("a region protects its declaring frame");
    auto operator=(Protected_region&&) -> Protected_region& = delete("a region protects its declaring frame");

    ~Protected_region() noexcept;

    static auto prepare() -> std::expected<void, Rhino_error>;

    static auto end(std::shared_ptr<Retire_node> object) noexcept -> void;

private:
    struct Queue;
    static Queue pending;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::move_constructible Work>
    requires std::invocable<Work&>
auto post(Work work) -> void {
    dispatch_async_f(dispatch_get_main_queue(), std::make_unique<Work>(std::move(work)).release(), [](void* _Nullable context) static noexcept {
        contain([context] {
            const std::unique_ptr<Work> held{static_cast<Work*>(context)};
            std::invoke(*held);
        });
    });
}

}
