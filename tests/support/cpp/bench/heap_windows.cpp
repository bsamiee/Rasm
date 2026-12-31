#define NOMINMAX 1
#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <new>
#include <optional>
#include <ranges>
#include <span>

#include <malloc.h>
#include <windows.h>

#include "counters.hxx"
#include "heap.hxx"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ALLOCATIONS]

auto stack_from(const void* caller) noexcept -> bench::Call_stack {
    std::array<void*, 20> frames{};
    const auto depth = CaptureStackBackTrace(0U, static_cast<DWORD>(frames.size()), frames.data(), nullptr);
    bench::Call_stack stack{};
    std::ranges::copy(std::span{frames}.first(depth) | std::views::drop_while([caller](const void* frame) noexcept { return frame != caller; }) | std::views::take(stack.size()), stack.begin());
    return stack;
}

auto size_of(void* block, std::align_val_t alignment) noexcept -> std::size_t {
    return block == nullptr ? 0U : alignment == std::align_val_t{} ? _msize(block) : _aligned_msize(block, static_cast<std::size_t>(alignment), 0U);
}

auto new_block(std::size_t size, const void* caller, std::align_val_t alignment = {}) -> void* {
    const auto request = std::max(size, 1UZ);
    void* const block = alignment == std::align_val_t{} ? std::malloc(request) : _aligned_malloc(request, static_cast<std::size_t>(alignment));
    const auto made = [&] {
        std::ranges::for_each(bench::open_interval(), [&](std::uint64_t open) noexcept { bench::record(open, {.taken = size_of(block, alignment), .released = 0U}, stack_from(caller)); });
        return block;
    };
    const auto retried = [&] {
        const auto handler = std::get_new_handler();
        handler != nullptr ? handler() : throw std::bad_alloc{};
        return new_block(request, caller, alignment);
    };
    return block != nullptr ? made() : retried();
}

auto delete_block(void* block, std::align_val_t alignment = {}) noexcept -> void {
    const auto open = block != nullptr ? bench::open_interval() : std::nullopt;
    std::ranges::for_each(open, [=](std::uint64_t interval) noexcept { bench::record(interval, {.taken = 0U, .released = size_of(block, alignment)}, {}); });
    alignment == std::align_val_t{} ? std::free(block) : _aligned_free(block);
}

}

// --- [TRACING]

auto bench::attach() noexcept -> void {}

auto bench::events() noexcept -> Counters { return {}; }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
