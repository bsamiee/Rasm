#include <dlfcn.h>
#include <malloc.h>
#include <pthread.h>
#include <unwind.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <limits>
#include <new>
#include <optional>
#include <ranges>

#include "bench/ledger.h"
#include "bench/trace.hpp"

extern "C" auto __libc_malloc(std::size_t size) noexcept -> void*;

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Allocation_frames {
    std::array<bench::Image, 3> images;
    std::array<std::array<std::uintptr_t, 2>, 4> operators;

    auto holds(std::uintptr_t address, _Unwind_Context* context) const noexcept -> bool {
        return std::ranges::any_of(images, [address](const bench::Image& image) noexcept { return image.holds(address); })
            || std::ranges::contains(operators | std::views::join, _Unwind_GetRegionStart(context));
    }
};

constinit Allocation_frames allocation_frames{};
constinit pthread_once_t initialized = PTHREAD_ONCE_INIT;
[[gnu::tls_model("initial-exec")]] constinit thread_local bool recording{};

class Callback_scope final {
public:
    Callback_scope() noexcept { recording = true; }
    Callback_scope(Callback_scope&&) = delete;
    auto operator=(Callback_scope&&) -> Callback_scope& = delete;
    ~Callback_scope() { recording = false; }
};

struct Walk {
    std::array<const void*, bench_stack_depth> stack{};
    std::size_t depth{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto image_of(std::uintptr_t symbol) noexcept -> bench::Image {
    dl_find_object object;
    const auto bounds = [&object] noexcept -> bench::Image {
        const auto begin = std::bit_cast<std::uintptr_t>(object.dlfo_map_start);
        return {.begin = begin, .size = std::bit_cast<std::uintptr_t>(object.dlfo_map_end) - begin};
    };
    return _dl_find_object(std::bit_cast<void*>(symbol), &object) == 0 ? bounds() : bench::Image{};
}

template <class... Arguments>
auto allocation_operators() noexcept -> std::array<std::uintptr_t, 2> {
    return {
        bench::function_address(static_cast<void* (*)(std::size_t, Arguments...)>(&::operator new)),
        bench::function_address(static_cast<void* (*)(std::size_t, Arguments...)>(&::operator new[]))
    };
}

extern "C" {
void initialize_tracing() noexcept {
    allocation_frames = {
        .images = {image_of(bench::function_address(&initialize_tracing)), bench::interposer_image(image_of), image_of(bench::function_address(&__libc_malloc))},
        .operators = {allocation_operators<>(), allocation_operators<const std::nothrow_t&>(), allocation_operators<std::align_val_t>(),
                      allocation_operators<std::align_val_t, const std::nothrow_t&>()}
    };
}

auto visit_frame(_Unwind_Context* context, void* argument) noexcept -> _Unwind_Reason_Code {
    auto& walk = *static_cast<Walk*>(argument);
    int at_instruction{};
    const auto ip = _Unwind_GetIPInfo(context, &at_instruction);
    const auto return_address = ip + static_cast<std::uintptr_t>(at_instruction != 0);
    const bool caller = ip != 0U && (walk.depth != 0U || !allocation_frames.holds(return_address - 1U, context));
    std::ranges::for_each(caller ? std::optional{return_address} : std::nullopt, [&walk](std::uintptr_t address) noexcept {
        walk.stack[walk.depth++] = std::bit_cast<const void*>(address);
    });
    return ip == 0U || walk.depth == walk.stack.size() ? _URC_END_OF_STACK : _URC_NO_REASON;
}
}

auto capture_stack() noexcept -> std::array<const void*, bench_stack_depth> {
    Walk walk{};
    static_cast<void>(_Unwind_Backtrace(&visit_frame, &walk));
    return walk.stack;
}

}

// --- [RECORDING] -----------------------------------------------------------------------

extern "C" auto bench_trace_interval() noexcept -> std::uint64_t { return recording ? 0U : bench::Allocation_event::interval(); }

extern "C" void bench_moved(std::uint64_t interval, void* block, std::size_t released) noexcept {
    const Callback_scope guarded;
    const bench::Allocation_event event{interval};
    std::ranges::for_each(event ? std::optional<const bench::Allocation_event&>{event} : std::nullopt, [block, released](const bench::Allocation_event& admitted) noexcept {
        const auto taken = block == nullptr ? 0U : malloc_usable_size(block);
        const auto stack = taken == 0U ? std::array<const void*, bench_stack_depth>{} : capture_stack();
        admitted.moved(taken, released, stack);
    });
}

extern "C" void bench_trace_contended(std::uint64_t interval) noexcept {
    const Callback_scope guarded;
    bench::Allocation_event{interval}.contended();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto bench::trace_hooked() noexcept -> bool {
    const auto native_dependencies = []() static noexcept {
        const auto libc = image_of(function_address(&__libc_malloc));
        return libc.holds(function_address(&malloc_usable_size)) && libc.holds(function_address(&pthread_mutex_trylock));
    };
    return interposer_binds(image_of, &std::malloc, &std::calloc, &std::realloc, &std::free, &std::aligned_alloc, &memalign, &valloc, &pvalloc, &posix_memalign, &pthread_mutex_lock)
        && native_dependencies();
}

auto bench::start_trace() noexcept -> void { static_cast<void>(pthread_once(&initialized, &initialize_tracing)); }

auto bench::stop_trace() noexcept -> void {}

auto bench::traced_events() noexcept -> bench_reading {
    constexpr auto unread = std::numeric_limits<double>::quiet_NaN();
    return {
        .alloc_count = 0.0,
        .alloc_bytes = 0.0,
        .live_bytes = 0.0,
        .peak_bytes = 0.0,
        .lock_contention = 0.0,
        .objc_retain = unread,
        .objc_release = unread,
        .objc_autorelease = unread,
        .objc_msg_send = unread
    };
}
