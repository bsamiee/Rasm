#pragma once

#include <CoreFoundation/CFRunLoop.h>
#include <dispatch/dispatch.h>
#include <os/lock.h>

#include <algorithm>
#include <atomic>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <type_traits>
#include <utility>

#include "rhino/values/errors.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::values {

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

    Protected_region() noexcept { ++depth; }

    Protected_region(Protected_region&&) = delete("Protected_region protects its declaring frame");
    auto operator=(Protected_region&&) -> Protected_region& = delete("Protected_region protects its declaring frame");

    ~Protected_region() noexcept {
        --depth;
        std::ranges::for_each(ready(), signal);
    }

    // --- [DISPATCH]

    static auto prepare() -> std::expected<void, Rhino_error>;

    static auto active() noexcept -> bool { return depth != 0U; }

    static auto end(std::shared_ptr<Retire_node> object) noexcept -> void;

private:
    struct Retirements;

    static constinit thread_local std::uint32_t depth;
    static constinit std::atomic<std::size_t> waiting;
    static constinit std::atomic<CFRunLoopSourceRef _Nullable> source;
    static Retirements pending;

    static auto ready() noexcept -> std::optional<CFRunLoopSourceRef> {
        auto* const installed = !active() && waiting.load(std::memory_order_seq_cst) != 0U ? source.load(std::memory_order_seq_cst) : nullptr;
        return installed == nullptr ? std::nullopt : std::optional{installed};
    }

    [[gnu::cold]] static auto signal(CFRunLoopSourceRef _Nonnull installed) noexcept -> void;
    static auto drain() noexcept -> void;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::move_constructible Work>
    requires std::invocable<Work&>
auto post(Work work) -> void {
    dispatch_async_f(dispatch_get_main_queue(), std::make_unique<Work>(std::move(work)).release(), [](void* _Nullable context) noexcept {
        contain([held = std::unique_ptr<Work>{static_cast<Work*>(context)}] { std::invoke(*held); });
    });
}

}
