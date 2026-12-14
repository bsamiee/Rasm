#include "bench/ledger.h"

#ifdef __APPLE__
#include <dlfcn.h>
#include <execinfo.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <malloc/malloc.h>
#include <pthread.h>

#include <cstdlib>
#include <new>
#include <span>
#elifdef _WIN32
#include <malloc.h>

#include <cstdlib>
#include <new>
#endif

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>

#ifdef __APPLE__

namespace rasm::bench {

// --- [MODELS] --------------------------------------------------------------------------

// Trampolines of `interposer_apple.cpp` add to these names
struct Traffic {
    static std::atomic<std::uint64_t> retain __asm__("_rasm_bench_objc_retain");
    static std::atomic<std::uint64_t> release __asm__("_rasm_bench_objc_release");
    static std::atomic<std::uint64_t> autorelease __asm__("_rasm_bench_objc_autorelease");
    static std::atomic<std::uint64_t> msg_send __asm__("_rasm_bench_objc_msg_send");
};

constinit std::atomic<std::uint64_t> Traffic::retain{};
constinit std::atomic<std::uint64_t> Traffic::release{};
constinit std::atomic<std::uint64_t> Traffic::autorelease{};
constinit std::atomic<std::uint64_t> Traffic::msg_send{};

}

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
    std::atomic<bool> active{};
    std::atomic<std::uint64_t> count{};
    std::atomic<std::uint64_t> bytes{};
    std::atomic<std::uint64_t> contention{};
    std::atomic<std::int64_t> live{};
    std::int64_t base{};
    std::int64_t peak{};

    auto allocated(std::size_t size, const void* caller) noexcept -> void {
        const auto growth = static_cast<std::int64_t>(size);
        count.fetch_add(1U, std::memory_order_relaxed);
        bytes.fetch_add(size, std::memory_order_relaxed);
        __atomic_fetch_max(&peak, live.fetch_add(growth, std::memory_order_relaxed) + growth, __ATOMIC_RELAXED);
        const auto home = std::bit_cast<std::uintptr_t>(caller) >> 2U;
        const auto probes = std::views::indices(std::size_t{rasm_bench_site_capacity}) | std::views::transform([home](std::size_t step) { return (home + step) % rasm_bench_site_capacity; });
        const auto found = std::ranges::find_if(probes, [&](std::size_t index) { return sites[index].claim(caller); });
        auto& site = sites[caller == nullptr || found == probes.end() ? rasm_bench_site_capacity : *found];
        site.count.fetch_add(1U, std::memory_order_relaxed);
        site.bytes.fetch_add(size, std::memory_order_relaxed);
    }
};

constinit Ledger Ledger::process{};
static_assert(std::atomic<std::uint64_t>::is_always_lock_free && std::atomic<const void*>::is_always_lock_free);

#ifdef __APPLE__

struct Image {
    std::uintptr_t begin;
    unsigned long size;

    constexpr auto holds(const void* address) const noexcept -> bool { return std::bit_cast<std::uintptr_t>(address) - begin < size; }
};

struct Heap {
    static std::array<Image, 3> allocators;
    static pthread_key_t resized;
};

constinit std::array<Image, 3> Heap::allocators{};
constinit pthread_key_t Heap::resized{};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto image_of(std::uintptr_t symbol) noexcept -> Image {
    Dl_info info{};
    unsigned long size{};
    const bool found = dladdr(std::bit_cast<const void*>(symbol), &info) != 0;
    const auto* const text = found ? getsegmentdata(static_cast<const mach_header_64*>(info.dli_fbase), "__TEXT", &size) : nullptr;
    return {.begin = std::bit_cast<std::uintptr_t>(text), .size = size};
}

auto logged(std::uint32_t type, std::uintptr_t, std::uintptr_t freed, std::uintptr_t, std::uintptr_t block, std::uint32_t) noexcept -> void {
    constexpr auto allocates = 2U;
    constexpr auto frees = 4U;
    const auto size_of = [](std::uintptr_t address) static noexcept { return malloc_size(std::bit_cast<const void*>(address)); };
    std::array<void*, 16> frames{};
    const auto depth = backtrace_from_fp(__builtin_frame_address(0), frames.data(), static_cast<int>(frames.size()));
    const auto stack = std::span{frames}.first(static_cast<std::size_t>(depth));
    const auto caller = std::ranges::find_if(stack, [](const void* frame) static noexcept { return std::ranges::none_of(Heap::allocators, [frame](const Image& image) { return image.holds(frame); }); });
    (type & frees) != 0U ? rasm_bench_freed((type & allocates) != 0U ? std::bit_cast<std::size_t>(pthread_getspecific(Heap::resized)) : size_of(freed)) : void();
    (type & allocates) != 0U && block != 0U ? rasm_bench_allocated(size_of(block), caller == stack.end() ? nullptr : *caller) : void();
}

#endif

}

#ifdef __APPLE__

// --- [LINKAGE] -------------------------------------------------------------------------

extern "C" decltype(&logged) malloc_logger;

#endif

// --- [RECORDING] -----------------------------------------------------------------------

extern "C" void rasm_bench_allocated(std::size_t size, const void* caller) noexcept { Ledger::process.active.load(std::memory_order_acquire) ? Ledger::process.allocated(size, caller) : void(); }

extern "C" void rasm_bench_freed(std::size_t size) noexcept {
    Ledger::process.live.fetch_sub(Ledger::process.active.load(std::memory_order_acquire) ? static_cast<std::int64_t>(size) : 0, std::memory_order_relaxed);
}

extern "C" void rasm_bench_contended() noexcept { Ledger::process.contention.fetch_add(Ledger::process.active.load(std::memory_order_acquire) ? 1U : 0U, std::memory_order_relaxed); }

#ifdef __APPLE__
extern "C" void rasm_bench_resizing(std::size_t size) noexcept { static_cast<void>(pthread_setspecific(Heap::resized, std::bit_cast<const void*>(size))); }
#endif

// --- [READING] -------------------------------------------------------------------------

extern "C" void rasm_bench_ledger_clear() noexcept { std::ranges::for_each(Ledger::process.sites, &Site::clear); }

extern "C" void rasm_bench_ledger_start() noexcept {
#ifdef __APPLE__
    static_cast<void>(Heap::resized != 0U || pthread_key_create(&Heap::resized, nullptr) != 0);
    Heap::allocators = {image_of(std::bit_cast<std::uintptr_t>(&logged)), image_of(std::bit_cast<std::uintptr_t>(&std::malloc)), image_of(std::bit_cast<std::uintptr_t>(static_cast<void* (*)(std::size_t)>(&::operator new)))};
    malloc_logger = &logged;
#endif
    Ledger::process.base = Ledger::process.live.load(std::memory_order_relaxed);
    Ledger::process.peak = Ledger::process.base;
    Ledger::process.active.store(true, std::memory_order_release);
}

extern "C" void rasm_bench_ledger_stop() noexcept { Ledger::process.active.store(false, std::memory_order_release); }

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
        .objc_retain = total(rasm::bench::Traffic::retain),
        .objc_release = total(rasm::bench::Traffic::release),
        .objc_autorelease = total(rasm::bench::Traffic::autorelease),
        .objc_msg_send = total(rasm::bench::Traffic::msg_send),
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
    block != nullptr ? rasm_bench_allocated(size_of(block, alignment), caller) : void();
    return block != nullptr ? block : retry();
}

auto delete_block(void* block, std::align_val_t alignment = {}) noexcept -> void {
    rasm_bench_freed(size_of(block, alignment));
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
