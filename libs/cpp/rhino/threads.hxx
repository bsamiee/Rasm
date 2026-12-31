#pragma once

#include <concepts>
#include <expected>
#include <functional>
#include <memory>
#include <mutex>
#include <type_traits>
#include <utility>

#include <dispatch/dispatch.h>
#include <os/lock.h>
#include <pthread.h>

#include "data/outcomes/requirements.hxx"

#include "boundary.hxx"
#include "errors.hxx"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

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

    auto try_lock() const noexcept -> bool { return os_unfair_lock_trylock(&gate_); }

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
    static auto retire(std::shared_ptr<Retire_node> object) noexcept -> void;

private:
    struct Queue;
    static Queue pending;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto on_main_thread() noexcept -> bool { return pthread_main_np() != 0 && ::RhinoIsMainThread(); }

inline auto require_main_thread() noexcept -> std::expected<void, Rhino_error> { return data::outcomes::require(on_main_thread(), Rhino_error::declined); }

template <std::move_constructible Work>
constexpr auto main_thread_only(Work work) {
    return [held = std::move(work)]<typename... Lent>(Lent&... lent)
        requires std::invocable<const Work&, Lent&...>
    { return require_main_thread().and_then([&] { return data::outcomes::build_from<Rhino_error>([&] { return std::invoke(held, lent...); }); }); };
}

template <typename Owned>
struct Release_on_main_thread {
    static auto operator()(Owned* _Nullable owned) noexcept -> void {
        constexpr auto destroy = [](void* _Nullable address) static noexcept { contain([address] { const std::unique_ptr<Owned> adopted{static_cast<Owned*>(address)}; }); };
        owned == nullptr || on_main_thread() ? destroy(owned) : dispatch_async_f(dispatch_get_main_queue(), owned, destroy);
    }
};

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
