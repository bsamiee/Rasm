#include "bench/ledger.h"

#ifdef __APPLE__
#include <dlfcn.h>
#include <execinfo.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <malloc/malloc.h>
#include <pthread.h>

#include <span>
#elifdef __linux__
#include <dlfcn.h>
#include <malloc.h>
#include <unwind.h>

#include <limits>
#else
#include <malloc.h>
#include <windows.h>

#include <limits>
#include <new>
#endif

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <ranges>

#ifdef __APPLE__
#include "bench/objc_traffic.hpp"
#endif

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Site {
    std::atomic<const void*> caller{};
    std::atomic<std::uint64_t> count{};
    std::atomic<std::uint64_t> bytes{};

    auto claim(const void* address) noexcept -> bool {
        const void* vacant{};
        return caller.compare_exchange_strong(vacant, address, std::memory_order_relaxed) || vacant == address;
    }

    auto clear() noexcept -> void {
        caller.store(nullptr, std::memory_order_relaxed);
        count.store(0U, std::memory_order_relaxed);
        bytes.store(0U, std::memory_order_relaxed);
    }
};

struct Ledger {
    static Ledger process;

    std::array<Site, rasm_bench_site_capacity + 1U> sites{};
    std::atomic<std::uint64_t> count{};
    std::atomic<std::uint64_t> bytes{};
    std::atomic<std::uint64_t> contention{};
    std::atomic<std::int64_t> live{};
    std::int64_t base{};
    std::int64_t peak{};

    auto moved(std::size_t taken, std::size_t released, const void* caller) noexcept -> void {
        constexpr std::size_t capacity = rasm_bench_site_capacity;
        const auto blocks = taken == 0U ? 0U : 1U;
        const auto growth = static_cast<std::int64_t>(taken) - static_cast<std::int64_t>(released);
        count.fetch_add(blocks, std::memory_order_relaxed);
        bytes.fetch_add(taken, std::memory_order_relaxed);
        __atomic_fetch_max(&peak, live.fetch_add(growth, std::memory_order_relaxed) + growth, __ATOMIC_RELAXED);
        const auto home = std::bit_cast<std::uintptr_t>(caller) >> 2U;
        const auto probes = std::views::indices(caller == nullptr ? 0UZ : capacity) | std::views::transform([home](std::size_t step) { return (home + step) % capacity; });
        const auto found = std::ranges::find_if(probes, [&](std::size_t index) { return sites[index].claim(caller); });
        auto& site = sites[found == probes.end() ? capacity : *found];
        site.count.fetch_add(blocks, std::memory_order_relaxed);
        site.bytes.fetch_add(taken, std::memory_order_relaxed);
    }
};

constinit Ledger Ledger::process{};
static_assert(std::atomic<std::uint64_t>::is_always_lock_free && std::atomic<const void*>::is_always_lock_free);

#ifndef _WIN32

struct Image {
    std::uintptr_t begin;
    std::size_t size;

    constexpr auto holds(std::uintptr_t address) const noexcept -> bool { return address - begin < size; }
};

struct Allocators {
    static std::array<Image, 3> images;

    static auto excludes(std::uintptr_t frame) noexcept -> bool {
        return std::ranges::none_of(images, [frame](const Image& image) { return image.holds(frame); });
    }
};

constinit std::array<Image, 3> Allocators::images{};

#endif

#ifdef __APPLE__

struct Resize {
    static pthread_key_t previous;
};

constinit pthread_key_t Resize::previous{};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto image_of(std::uintptr_t symbol) noexcept -> Image {
    Dl_info info{};
    unsigned long size{};
    const bool found = dladdr(std::bit_cast<const void*>(symbol), &info) != 0;
    const auto* const text = found ? getsegmentdata(static_cast<const mach_header_64*>(info.dli_fbase), "__TEXT", &size) : nullptr;
    return {.begin = std::bit_cast<std::uintptr_t>(text), .size = size};
}

auto asking(void* const frame) noexcept -> const void* {
    std::array<void*, 16> frames{};
    const auto depth = backtrace_from_fp(frame, frames.data(), static_cast<int>(frames.size()));
    const auto stack = std::span{frames}.first(static_cast<std::size_t>(depth));
    const auto found = std::ranges::find_if(stack, &Allocators::excludes, [](const void* address) static noexcept { return std::bit_cast<std::uintptr_t>(address); });
    return found == stack.end() ? nullptr : *found;
}

auto logged(std::uint32_t type, std::uintptr_t, std::uintptr_t released, std::uintptr_t, std::uintptr_t block, std::uint32_t) noexcept -> void {
    const bool allocates = (type & 2U) != 0U;
    const bool frees = (type & 4U) != 0U;
    const auto size_of = [](std::uintptr_t address) static noexcept { return malloc_size(std::bit_cast<const void*>(address)); };
    const auto taken = allocates ? size_of(block) : 0UZ;
    const auto resized = block == 0U ? 0UZ : std::bit_cast<std::size_t>(pthread_getspecific(Resize::previous));
    Ledger::process.moved(taken, !frees ? 0UZ : allocates ? resized : size_of(released), taken == 0U ? nullptr : asking(__builtin_frame_address(0)));
}

auto unlogged(std::uint32_t, std::uintptr_t, std::uintptr_t, std::uintptr_t, std::uintptr_t, std::uint32_t) noexcept -> void {}

#elifdef __linux__

// --- [OPERATIONS] ----------------------------------------------------------------------

auto image_of(std::uintptr_t symbol) noexcept -> Image {
    dl_find_object object{};
    const bool found = _dl_find_object(std::bit_cast<void*>(symbol), &object) == 0;
    const auto begin = std::bit_cast<std::uintptr_t>(object.dlfo_map_start);
    return {.begin = begin, .size = found ? std::bit_cast<std::uintptr_t>(object.dlfo_map_end) - begin : 0U};
}

auto visit_frame(_Unwind_Context* context, void* asking) noexcept -> _Unwind_Reason_Code {
    const auto frame = _Unwind_GetIP(context);
    const bool outside = Allocators::excludes(frame);
    *static_cast<const void**>(asking) = outside ? std::bit_cast<const void*>(frame) : nullptr;
    return outside ? _URC_END_OF_STACK : _URC_NO_REASON;
}

auto traced(std::size_t taken, std::size_t released, const void*) noexcept -> void {
    const void* asking{};
    static_cast<void>(taken == 0U ? _URC_NO_REASON : _Unwind_Backtrace(&visit_frame, &asking));
    Ledger::process.moved(taken, released, asking);
}

#else

// --- [OPERATIONS] ----------------------------------------------------------------------

auto traced(std::size_t taken, std::size_t released, const void* caller) noexcept -> void { Ledger::process.moved(taken, released, caller); }

#endif

#ifndef __APPLE__

auto untraced(std::size_t, std::size_t, const void*) noexcept -> void {}

struct Hook {
    static std::atomic<decltype(&untraced)> moved;
};

constinit std::atomic<decltype(&untraced)> Hook::moved{&untraced};

#endif

}

#ifdef __APPLE__

constinit std::atomic<std::uint64_t> rasm::bench::Objc_traffic::retain{};
constinit std::atomic<std::uint64_t> rasm::bench::Objc_traffic::release{};
constinit std::atomic<std::uint64_t> rasm::bench::Objc_traffic::autorelease{};
constinit std::atomic<std::uint64_t> rasm::bench::Objc_traffic::msg_send{};

// --- [LINKAGE] -------------------------------------------------------------------------

extern "C" decltype(&logged) malloc_logger;

#endif

// --- [RECORDING] -----------------------------------------------------------------------

extern "C" void rasm_bench_contended() noexcept { Ledger::process.contention.fetch_add(1U, std::memory_order_relaxed); }

#ifdef __APPLE__
extern "C" void rasm_bench_resizing(std::size_t size) noexcept { static_cast<void>(pthread_setspecific(Resize::previous, std::bit_cast<const void*>(size))); }
#elifdef __linux__
extern "C" void rasm_bench_moved(std::size_t taken, std::size_t released) noexcept { Hook::moved.load(std::memory_order_acquire)(taken, released, nullptr); }
#endif

// --- [READING] -------------------------------------------------------------------------

extern "C" bool rasm_bench_ledger_hooked() noexcept {
#ifdef _WIN32
    return GetEnvironmentVariableA(RASM_BENCH_COUNTING_VARIABLE, nullptr, 0U) != 0U;
#elifdef __APPLE__
    return image_of(std::bit_cast<std::uintptr_t>(&std::realloc)).begin != image_of(std::bit_cast<std::uintptr_t>(&malloc_size)).begin;
#else
    return image_of(std::bit_cast<std::uintptr_t>(&std::realloc)).begin != image_of(std::bit_cast<std::uintptr_t>(&malloc_usable_size)).begin;
#endif
}

extern "C" void rasm_bench_ledger_clear() noexcept { std::ranges::for_each(Ledger::process.sites, &Site::clear); }

extern "C" void rasm_bench_ledger_start() noexcept {
#ifndef _WIN32
    Allocators::images = {
        image_of(std::bit_cast<std::uintptr_t>(&rasm_bench_ledger_start)),
        image_of(std::bit_cast<std::uintptr_t>(&std::malloc)),
        image_of(std::bit_cast<std::uintptr_t>(static_cast<void* (*)(std::size_t)>(&::operator new))),
    };
#endif
#ifdef __APPLE__
    static_cast<void>(Resize::previous != 0U || pthread_key_create(&Resize::previous, nullptr) != 0);
#endif
    Ledger::process.base = Ledger::process.live.load(std::memory_order_relaxed);
    Ledger::process.peak = Ledger::process.base;
#ifdef __APPLE__
    malloc_logger = &logged;
#else
    Hook::moved.store(&traced, std::memory_order_release);
#endif
}

extern "C" void rasm_bench_ledger_stop() noexcept {
#ifdef __APPLE__
    malloc_logger = &unlogged;
#else
    Hook::moved.store(&untraced, std::memory_order_release);
#endif
}

extern "C" auto rasm_bench_ledger_read() noexcept -> rasm_bench_reading {
    const auto total = [](const auto& counter) static noexcept { return static_cast<double>(counter.load(std::memory_order_relaxed)); };
    return {
        .alloc_count = total(Ledger::process.count),
        .alloc_bytes = total(Ledger::process.bytes),
        .live_bytes = total(Ledger::process.live),
        .peak_bytes = static_cast<double>(Ledger::process.peak - Ledger::process.base),
#ifdef _WIN32
        .lock_contention = std::numeric_limits<double>::quiet_NaN(),
#else
        .lock_contention = total(Ledger::process.contention),
#endif
#ifdef __APPLE__
        .objc_retain = total(rasm::bench::Objc_traffic::retain),
        .objc_release = total(rasm::bench::Objc_traffic::release),
        .objc_autorelease = total(rasm::bench::Objc_traffic::autorelease),
        .objc_msg_send = total(rasm::bench::Objc_traffic::msg_send),
#else
        .objc_retain = std::numeric_limits<double>::quiet_NaN(),
        .objc_release = std::numeric_limits<double>::quiet_NaN(),
        .objc_autorelease = std::numeric_limits<double>::quiet_NaN(),
        .objc_msg_send = std::numeric_limits<double>::quiet_NaN(),
#endif
    };
}

extern "C" auto rasm_bench_ledger_site(std::size_t index) noexcept -> rasm_bench_site {
    const auto& site = Ledger::process.sites[index];
    return {.caller = site.caller.load(std::memory_order_relaxed), .count = site.count.load(std::memory_order_relaxed), .bytes = site.bytes.load(std::memory_order_relaxed)};
}

#ifdef _WIN32

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto size_of(void* block, std::align_val_t alignment) noexcept -> std::size_t {
    return block == nullptr ? 0U : alignment == std::align_val_t{} ? _msize(block) : _aligned_msize(block, static_cast<std::size_t>(alignment), 0U);
}

auto new_block(std::size_t size, const void* caller, std::align_val_t alignment = {}) -> void* {
    const auto request = std::ranges::max(size, std::size_t{1U});
    void* const block = alignment == std::align_val_t{} ? std::malloc(request) : _aligned_malloc(request, static_cast<std::size_t>(alignment));
    const auto retry = [&] {
        const auto handler = std::get_new_handler();
        handler != nullptr ? handler() : throw std::bad_alloc{};
        return new_block(request, caller, alignment);
    };
    Hook::moved.load(std::memory_order_acquire)(size_of(block, alignment), 0U, caller);
    return block != nullptr ? block : retry();
}

auto delete_block(void* block, std::align_val_t alignment = {}) noexcept -> void {
    Hook::moved.load(std::memory_order_acquire)(0U, size_of(block, alignment), nullptr);
    alignment == std::align_val_t{} ? std::free(block) : _aligned_free(block);
}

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

#endif
