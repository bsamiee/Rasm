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
#include "bench/objc_traffic.hpp"
#include "bench/trace.hpp"

namespace {

using rasm::bench::Image;

// --- [MODELS] --------------------------------------------------------------------------

enum class Malloc_event : std::uint32_t {
    allocates = 2U,
    frees = 4U,
};

struct Tracing {
    static std::array<Image, 3> allocators;
    static pthread_key_t resized;
};

constinit std::array<Image, 3> Tracing::allocators{};
constinit pthread_key_t Tracing::resized{};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto image_of(std::uintptr_t symbol) noexcept -> Image {
    Dl_info info{};
    unsigned long size{};
    const bool found = dladdr(std::bit_cast<const void*>(symbol), &info) != 0;
    const auto* const text = found ? getsegmentdata(static_cast<const mach_header_64*>(info.dli_fbase), "__TEXT", &size) : nullptr;
    return {.begin = std::bit_cast<std::uintptr_t>(text), .size = size};
}

auto asking(void* const frame) noexcept -> std::array<const void*, rasm_bench_stack_depth> {
    std::array<void*, 20> frames{};
    const auto depth = backtrace_from_fp(frame, frames.data(), static_cast<int>(frames.size()));
    auto callers = std::span{frames}.first(static_cast<std::size_t>(depth)) | std::views::drop_while([](const void* address) static noexcept {
        return std::ranges::any_of(Tracing::allocators, [address](const Image& image) { return image.holds(std::bit_cast<std::uintptr_t>(address)); });
    }) | std::views::take(rasm_bench_stack_depth);
    std::array<const void*, rasm_bench_stack_depth> stack{};
    std::ranges::copy(callers, stack.begin());
    return stack;
}

auto logged(std::uint32_t type, std::uintptr_t, std::uintptr_t released, std::uintptr_t, std::uintptr_t block, std::uint32_t) noexcept -> void {
    const auto is = [type](Malloc_event event) { return (type & static_cast<std::uint32_t>(event)) != 0U; };
    const auto size_of = [](std::uintptr_t address) static noexcept { return malloc_size(std::bit_cast<const void*>(address)); };
    const bool allocates = is(Malloc_event::allocates);
    const auto taken = allocates ? size_of(block) : 0UZ;
    const auto resized = block == 0U ? 0UZ : std::bit_cast<std::size_t>(pthread_getspecific(Tracing::resized));
    rasm::bench::moved(taken,
        !is(Malloc_event::frees) ? 0UZ
        : allocates              ? resized
                                 : size_of(released),
        taken == 0U ? std::array<const void*, rasm_bench_stack_depth>{} : asking(__builtin_frame_address(0)));
}

auto unlogged(std::uint32_t, std::uintptr_t, std::uintptr_t, std::uintptr_t, std::uintptr_t, std::uint32_t) noexcept -> void {}

}

alignas(128) constinit std::atomic<std::uint64_t> rasm::bench::Objc_traffic::retain{};
alignas(128) constinit std::atomic<std::uint64_t> rasm::bench::Objc_traffic::release{};
alignas(128) constinit std::atomic<std::uint64_t> rasm::bench::Objc_traffic::autorelease{};
alignas(128) constinit std::atomic<std::uint64_t> rasm::bench::Objc_traffic::msg_send{};

// --- [LINKAGE] -------------------------------------------------------------------------

extern "C" decltype(&logged) malloc_logger;

// --- [RECORDING] -----------------------------------------------------------------------

extern "C" void rasm_bench_resizing(std::size_t size) noexcept { static_cast<void>(pthread_setspecific(Tracing::resized, std::bit_cast<const void*>(size))); }

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rasm::bench::trace_hooked() noexcept -> bool { return image_of(std::bit_cast<std::uintptr_t>(&std::realloc)).begin != image_of(std::bit_cast<std::uintptr_t>(&malloc_size)).begin; }

auto rasm::bench::start_trace() noexcept -> void {
    Tracing::allocators = {
        image_of(std::bit_cast<std::uintptr_t>(&rasm_bench_ledger_start)),
        image_of(std::bit_cast<std::uintptr_t>(&std::malloc)),
        image_of(std::bit_cast<std::uintptr_t>(static_cast<void* (*)(std::size_t)>(&::operator new))),
    };
    static_cast<void>(Tracing::resized != 0U || pthread_key_create(&Tracing::resized, nullptr) != 0);
    malloc_logger = &logged;
}

auto rasm::bench::stop_trace() noexcept -> void { malloc_logger = &unlogged; }

auto rasm::bench::traced_events() noexcept -> rasm_bench_reading {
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
        .objc_msg_send = total(Objc_traffic::msg_send),
    };
}
