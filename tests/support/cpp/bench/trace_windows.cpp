#include <malloc.h>
#include <windows.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cstddef>
#include <cstdlib>
#include <limits>
#include <new>
#include <ranges>
#include <span>

#include "bench/ledger.h"
#include "bench/trace.hpp"

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Tracing {
    static std::atomic<void (*)(void*, void*, std::align_val_t, const void*) noexcept> record;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto asking(const void* caller) noexcept -> std::array<const void*, rasm_bench_stack_depth> {
    std::array<void*, 20> frames{};
    const auto depth = CaptureStackBackTrace(0U, static_cast<DWORD>(frames.size()), frames.data(), nullptr);
    std::array<const void*, rasm_bench_stack_depth> stack{caller};
    std::ranges::copy(std::span{frames}.first(depth) | std::views::drop_while([caller](const void* frame) { return frame != caller; }) | std::views::take(rasm_bench_stack_depth), stack.begin());
    return stack;
}

auto size_of(void* block, std::align_val_t alignment) noexcept -> std::size_t {
    return block == nullptr ? 0U : alignment == std::align_val_t{} ? _msize(block) : _aligned_msize(block, static_cast<std::size_t>(alignment), 0U);
}

auto traced(void* taken, void* released, std::align_val_t alignment, const void* caller) noexcept -> void {
    rasm::bench::moved(size_of(taken, alignment), size_of(released, alignment), taken == nullptr ? std::array<const void*, rasm_bench_stack_depth>{} : asking(caller));
}

auto untraced(void*, void*, std::align_val_t, const void*) noexcept -> void {}

constinit std::atomic<void (*)(void*, void*, std::align_val_t, const void*) noexcept> Tracing::record{&untraced};

auto new_block(std::size_t size, const void* caller, std::align_val_t alignment = {}) -> void* {
    const auto request = std::ranges::max(size, std::size_t{1U});
    void* const block = alignment == std::align_val_t{} ? std::malloc(request) : _aligned_malloc(request, static_cast<std::size_t>(alignment));
    const auto retry = [&] {
        const auto handler = std::get_new_handler();
        handler != nullptr ? handler() : throw std::bad_alloc{};
        return new_block(request, caller, alignment);
    };
    Tracing::record.load(std::memory_order_acquire)(block, nullptr, alignment, caller);
    return block != nullptr ? block : retry();
}

auto delete_block(void* block, std::align_val_t alignment = {}) noexcept -> void {
    Tracing::record.load(std::memory_order_acquire)(nullptr, block, alignment, nullptr);
    alignment == std::align_val_t{} ? std::free(block) : _aligned_free(block);
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rasm::bench::trace_hooked() noexcept -> bool { return GetEnvironmentVariableA(RASM_BENCH_COUNTING_VARIABLE, nullptr, 0U) != 0U; }

auto rasm::bench::start_trace() noexcept -> void { Tracing::record.store(&traced, std::memory_order_release); }

auto rasm::bench::stop_trace() noexcept -> void { Tracing::record.store(&untraced, std::memory_order_release); }

auto rasm::bench::traced_events() noexcept -> rasm_bench_reading {
    constexpr auto unread = std::numeric_limits<double>::quiet_NaN();
    return {
        .alloc_count = 0.0,
        .alloc_bytes = 0.0,
        .live_bytes = 0.0,
        .peak_bytes = 0.0,
        .lock_contention = unread,
        .objc_retain = unread,
        .objc_release = unread,
        .objc_autorelease = unread,
        .objc_msg_send = unread,
    };
}

// --- [OPERATORS] -----------------------------------------------------------------------

auto operator new(std::size_t size) -> void* { return new_block(size, __builtin_return_address(0)); }

auto operator new[](std::size_t size) -> void* { return new_block(size, __builtin_return_address(0)); }

auto operator new(std::size_t size, std::align_val_t alignment) -> void* { return new_block(size, __builtin_return_address(0), alignment); }

auto operator new[](std::size_t size, std::align_val_t alignment) -> void* { return new_block(size, __builtin_return_address(0), alignment); }

auto operator delete(void* block) noexcept -> void { delete_block(block); }

auto operator delete(void* block, std::size_t) noexcept -> void { delete_block(block); }

auto operator delete[](void* block) noexcept -> void { delete_block(block); }

auto operator delete[](void* block, std::size_t) noexcept -> void { delete_block(block); }

auto operator delete(void* block, std::align_val_t alignment) noexcept -> void { delete_block(block, alignment); }

auto operator delete(void* block, std::size_t, std::align_val_t alignment) noexcept -> void { delete_block(block, alignment); }

auto operator delete[](void* block, std::align_val_t alignment) noexcept -> void { delete_block(block, alignment); }

auto operator delete[](void* block, std::size_t, std::align_val_t alignment) noexcept -> void { delete_block(block, alignment); }
