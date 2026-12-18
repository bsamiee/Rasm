#pragma once

#include <dispatch/dispatch.h>
#include <os/lock.h>

#include <atomic>
#include <concepts>
#include <cstddef>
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
    ~Unfair_lock() = default;
    Unfair_lock(const Unfair_lock&) = delete;
    auto operator=(const Unfair_lock&) -> Unfair_lock& = delete;
    Unfair_lock(Unfair_lock&&) = delete("os_unfair_lock identifies waiters by the address of the lock");
    auto operator=(Unfair_lock&&) -> Unfair_lock& = delete("os_unfair_lock identifies waiters by the address of the lock");

    template <std::invocable Work>
    auto run(Work work) const noexcept(std::is_nothrow_invocable_v<Work&>) {
        const std::scoped_lock guard{*this};
        return std::invoke(work);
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
        ~Retire_node() = default;
        Retire_node(const Retire_node&) = delete;
        auto operator=(const Retire_node&) -> Retire_node& = delete;
        Retire_node(Retire_node&&) = delete("the retirement queue links objects by address");
        auto operator=(Retire_node&&) -> Retire_node& = delete("the retirement queue links objects by address");

    private:
        std::shared_ptr<Retire_node> next_;
    };

    Protected_region() noexcept { active.fetch_add(1U, std::memory_order::seq_cst); }

    Protected_region(const Protected_region&) = delete;
    auto operator=(const Protected_region&) -> Protected_region& = delete;
    Protected_region(Protected_region&&) = delete("a region protects its declaring frame");
    auto operator=(Protected_region&&) -> Protected_region& = delete("a region protects its declaring frame");

    ~Protected_region() noexcept {
        constexpr auto quiet = [] static noexcept {};
        (active.fetch_sub(1U, std::memory_order::seq_cst) == 1U && waiting.load(std::memory_order::seq_cst) != 0U ? signal : quiet)();
    }

    static auto prepare() -> std::expected<void, Rhino_error>;

    static auto end(std::shared_ptr<Retire_node> object) noexcept -> void;

private:
    struct Queue;
    static Queue pending;
    static constinit std::atomic<std::size_t> active;
    static constinit std::atomic<std::size_t> waiting;

    [[gnu::cold]] static auto signal() noexcept -> void;
    static auto drain() noexcept -> void;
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
