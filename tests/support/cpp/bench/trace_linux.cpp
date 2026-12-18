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

#include "bench/ledger.h"
#include "bench/trace.hpp"

namespace {

using bench::Image;

// --- [MODELS] --------------------------------------------------------------------------

struct Tracing {
    static std::array<Image, 3> allocators;
    static pthread_once_t initialized;
};

constinit std::array<Image, 3> Tracing::allocators{};
constinit pthread_once_t Tracing::initialized = PTHREAD_ONCE_INIT;
[[gnu::tls_model("initial-exec")]] constinit thread_local bool unwinding{};

struct Walk {
    std::array<const void*, bench_stack_depth> stack{};
    std::size_t held{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto image_of(std::uintptr_t symbol) noexcept -> Image {
    dl_find_object object{};
    const bool found = _dl_find_object(std::bit_cast<void*>(symbol), &object) == 0;
    const auto begin = std::bit_cast<std::uintptr_t>(object.dlfo_map_start);
    return {.begin = begin, .size = found ? std::bit_cast<std::uintptr_t>(object.dlfo_map_end) - begin : 0U};
}

extern "C" {
static void initialize_tracing() noexcept {
    Tracing::allocators = {
        image_of(std::bit_cast<std::uintptr_t>(&bench_ledger_start)),
        image_of(std::bit_cast<std::uintptr_t>(&std::malloc)),
        image_of(std::bit_cast<std::uintptr_t>(static_cast<void* (*)(std::size_t)>(&::operator new)))
    };
}

static auto visit_frame(_Unwind_Context* context, void* argument) noexcept -> _Unwind_Reason_Code {
    auto& walk = *static_cast<Walk*>(argument);
    const auto frame = _Unwind_GetIP(context);
    const bool asks = walk.held > 0U || std::ranges::none_of(Tracing::allocators, [frame](const Image& image) { return image.holds(frame); });
    walk.stack[walk.held] = asks ? std::bit_cast<const void*>(frame) : nullptr;
    walk.held += asks ? 1U : 0U;
    return walk.held == walk.stack.size() ? _URC_END_OF_STACK : _URC_NO_REASON;
}
}

}

// --- [RECORDING] -----------------------------------------------------------------------

extern "C" void bench_moved(std::size_t taken, std::size_t released) noexcept {
    if (unwinding || (taken == 0U && released == 0U)) {
        return;
    }
    const bench::Allocation_event event;
    if (!event) {
        return;
    }
    Walk walk{};
    if (taken != 0U) {
        unwinding = true;
        static_cast<void>(_Unwind_Backtrace(&visit_frame, &walk));
        unwinding = false;
    }
    event.moved(taken, released, walk.stack);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto bench::trace_hooked() noexcept -> bool {
    return interposer_binds(image_of, &std::malloc, &std::calloc, &std::realloc, &std::free, &std::aligned_alloc, &memalign, &valloc, &pvalloc, &posix_memalign, &pthread_mutex_lock);
}

auto bench::start_trace() noexcept -> void { static_cast<void>(pthread_once(&Tracing::initialized, &initialize_tracing)); }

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
