#include <dlfcn.h>
#include <execinfo.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <malloc/malloc.h>
#include <pthread.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <new>
#include <ranges>
#include <span>

#include "bench/ledger.h"
#include "bench/trace.hpp"

namespace bench {

// --- [MODELS] --------------------------------------------------------------------------

struct Objc_traffic {
    static std::atomic<std::uint64_t> retain __asm__("_bench_objc_retain");
    static std::atomic<std::uint64_t> release __asm__("_bench_objc_release");
    static std::atomic<std::uint64_t> autorelease __asm__("_bench_objc_autorelease");
    static std::atomic<std::uint64_t> msg_send __asm__("_bench_objc_msg_send");
};

alignas(128) constinit std::atomic<std::uint64_t> Objc_traffic::retain{};
alignas(128) constinit std::atomic<std::uint64_t> Objc_traffic::release{};
alignas(128) constinit std::atomic<std::uint64_t> Objc_traffic::autorelease{};
alignas(128) constinit std::atomic<std::uint64_t> Objc_traffic::msg_send{};

}

namespace {

using bench::Image;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Malloc_event : std::uint8_t { allocates = 2U, frees = 4U };

// --- [MODELS] --------------------------------------------------------------------------

struct Tracing {
    static std::array<Image, 3> allocators;
    static pthread_once_t initialized;
    static pthread_key_t resized;
    static std::atomic<bool> ready;
};

constinit std::array<Image, 3> Tracing::allocators{};
constinit pthread_once_t Tracing::initialized = PTHREAD_ONCE_INIT;
constinit pthread_key_t Tracing::resized{};
constinit std::atomic<bool> Tracing::ready{false};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto image_of(std::uintptr_t symbol) noexcept -> Image {
    Dl_info info{};
    unsigned long size{};
    const bool found = dladdr(std::bit_cast<const void*>(symbol), &info) != 0;
    const auto* const text = found ? getsegmentdata(static_cast<const mach_header_64*>(info.dli_fbase), "__TEXT", &size) : nullptr;
    return {.begin = std::bit_cast<std::uintptr_t>(text), .size = size};
}

extern "C" {
static void initialize_tracing() noexcept {
    Tracing::allocators = {
        image_of(std::bit_cast<std::uintptr_t>(&bench_ledger_start)),
        image_of(std::bit_cast<std::uintptr_t>(&std::malloc)),
        image_of(std::bit_cast<std::uintptr_t>(static_cast<void* (*)(std::size_t)>(&::operator new)))
    };
    Tracing::ready.store(pthread_key_create(&Tracing::resized, nullptr) == 0, std::memory_order_release);
}
}

auto store_resized(std::size_t size) noexcept -> void { static_cast<void>(pthread_setspecific(Tracing::resized, std::bit_cast<const void*>(size))); }

auto take_resized() noexcept -> std::size_t {
    const auto previous = std::bit_cast<std::size_t>(pthread_getspecific(Tracing::resized));
    store_resized(0U);
    return previous;
}

auto ignore_resized(std::size_t) noexcept -> void {}

auto logged(std::uint32_t type, std::uintptr_t, std::uintptr_t released, std::uintptr_t, std::uintptr_t block, std::uint32_t) noexcept -> void {
    const auto asking = [frame = __builtin_frame_address(0)] noexcept {
        std::array<void*, 20> frames{};
        const auto depth = backtrace_from_fp(frame, frames.data(), static_cast<int>(frames.size()));
        auto callers = std::span{frames}.first(static_cast<std::size_t>(depth)) | std::views::drop_while([](const void* address) static noexcept {
            return std::ranges::any_of(Tracing::allocators, [address](const Image& image) { return image.holds(std::bit_cast<std::uintptr_t>(address)); });
        }) | std::views::take(bench_stack_depth);
        std::array<const void*, bench_stack_depth> stack{};
        std::ranges::copy(callers, stack.begin());
        return stack;
    };
    const auto is = [type](Malloc_event event) { return (type & static_cast<std::uint32_t>(event)) != 0U; };
    const auto size_of = [](std::uintptr_t address) static noexcept { return malloc_size(std::bit_cast<const void*>(address)); };
    const bool allocates = is(Malloc_event::allocates);
    const bool frees = is(Malloc_event::frees);
    const auto taken = allocates ? size_of(block) : 0UZ;
    const auto resized = block != 0U && allocates && frees && Tracing::ready.load(std::memory_order_acquire) ? take_resized() : 0UZ;
    bench::moved(taken, !frees ? 0UZ : allocates ? resized : size_of(released), taken == 0U ? std::array<const void*, bench_stack_depth>{} : asking());
}

auto unlogged(std::uint32_t, std::uintptr_t, std::uintptr_t, std::uintptr_t, std::uintptr_t, std::uint32_t) noexcept -> void {}

}

// --- [LINKAGE] -------------------------------------------------------------------------

extern "C" std::atomic<decltype(&logged)> malloc_logger;
static_assert(
    sizeof(std::atomic<decltype(&logged)>) == sizeof(&logged) && alignof(std::atomic<decltype(&logged)>) == alignof(decltype(&logged)) && std::atomic<decltype(&logged)>::is_always_lock_free);

// --- [RECORDING] -----------------------------------------------------------------------

extern "C" void bench_resizing(std::size_t size) noexcept { (Tracing::ready.load(std::memory_order_acquire) ? &store_resized : &ignore_resized)(size); }

// --- [OPERATIONS] ----------------------------------------------------------------------

auto bench::trace_hooked() noexcept -> bool { return image_of(std::bit_cast<std::uintptr_t>(&std::realloc)).begin != image_of(std::bit_cast<std::uintptr_t>(&malloc_size)).begin; }

auto bench::start_trace() noexcept -> void {
    static_cast<void>(pthread_once(&Tracing::initialized, &initialize_tracing));
    malloc_logger.store(&logged, std::memory_order_release);
}

auto bench::stop_trace() noexcept -> void { malloc_logger.store(&unlogged, std::memory_order_release); }

auto bench::traced_events() noexcept -> bench_reading {
    const auto total = [](const std::atomic<std::uint64_t>& counter) static noexcept { return static_cast<double>(counter.load(std::memory_order_relaxed)); };
    return {
        .alloc_count = 0.0,
        .alloc_bytes = 0.0,
        .live_bytes = 0.0,
        .peak_bytes = 0.0,
        .lock_contention = 0.0,
        .objc_retain = total(Objc_traffic::retain),
        .objc_release = total(Objc_traffic::release),
        .objc_autorelease = total(Objc_traffic::autorelease),
        .objc_msg_send = total(Objc_traffic::msg_send)
    };
}
