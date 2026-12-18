#include <malloc/_malloc_type.h>
#include <malloc/malloc.h>
#include <os/lock.h>
#include <pthread.h>

#include <cerrno>
#include <cstddef>
#include <cstdlib>
#include <tuple>

#include "bench/trace.hpp"

#define BENCH_OBJC_INTERPOSE(symbol, counter) "counted " #symbol ", objc_" #counter "\n"
__asm__(R"(
.macro counted function, event
.text
.p2align 2
counted_\function:
    adrp x16, _bench_\event@GOTPAGE
    ldr x16, [x16, _bench_\event@GOTPAGEOFF]
    mov x17, #1
    stadd x17, [x16]
    b _\function
.section __DATA,__interpose,interposing
.p2align 3
.quad counted_\function, _\function
.endm
)"
        BENCH_OBJC_HOOKS(BENCH_OBJC_INTERPOSE)
        ".text\n");
#undef BENCH_OBJC_INTERPOSE

namespace {

// --- [MODELS] --------------------------------------------------------------------------

template <auto Function>
struct Interposition {
    decltype(Function) replacement;
    decltype(Function) original{Function};
};

constexpr char interposer_marker{};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::constructor]] auto register_interposer() noexcept -> void { bench_register_interposer(&interposer_marker); }

template <auto Function>
auto resize(void* block, std::size_t requested, auto... arguments) -> void* {
    const auto observe = [](void* original, std::size_t size, decltype(arguments)... rest) static -> void* {
        bench::Resize_event event{original, size, nullptr};
        return Function(original, size, rest...);
    };
    const bool records = block != nullptr && requested != 0UZ && bench::Resize_event::recording();
    [[clang::musttail]] return (records ? &decltype(observe)::operator() : Function)(block, requested, arguments...);
}

template <auto Function>
auto resize(malloc_zone_t* zone, void* block, std::size_t requested, auto... arguments) -> void* {
    const auto observe = [](malloc_zone_t* owner, void* original, std::size_t size, decltype(arguments)... rest) static -> void* {
        bench::Resize_event event{original, size, owner};
        return Function(owner, original, size, rest...);
    };
    const bool records = block != nullptr && bench::Resize_event::recording();
    [[clang::musttail]] return (records ? &decltype(observe)::operator() : Function)(zone, block, requested, arguments...);
}

template <auto Function>
auto resize_array(void* block, std::size_t count, std::size_t width) -> void* {
    const auto observe = [](void* original, std::size_t elements, std::size_t stride) static -> void* {
        std::size_t requested{};
        const bool overflow = __builtin_mul_overflow(elements, stride, &requested);
        bench::Resize_event event{overflow ? nullptr : original, requested, nullptr};
        return Function(original, elements, stride);
    };
    const bool records = block != nullptr && count != 0UZ && width != 0UZ && bench::Resize_event::recording();
    [[clang::musttail]] return (records ? &decltype(observe)::operator() : Function)(block, count, width);
}

auto record_contention() noexcept -> void {
    auto* const error = &errno;
    const int saved = *error;
    bench_contended();
    *error = saved;
}

extern "C" {
static auto lock_mutex(pthread_mutex_t* const mutex) -> int {
    const auto wait = [mutex] noexcept {
        const int status = pthread_mutex_lock(mutex);
        return status == 0 ? (record_contention(), status) : status;
    };
    const int status = pthread_mutex_trylock(mutex);
    return status == EBUSY ? wait() : status;
}
}

template <auto Acquire>
auto lock_unfair(os_unfair_lock_t lock, auto... flags) noexcept -> void {
    const auto wait = [=] noexcept {
        Acquire(lock, flags...);
        record_contention();
        return true;
    };
    static_cast<void>(os_unfair_lock_trylock(lock) || wait());
}

auto lock_unfair_with_flags(os_unfair_lock_t lock, os_unfair_lock_flags_t flags) noexcept -> void {
    const bool supported = flags == OS_UNFAIR_LOCK_FLAG_NONE || flags == OS_UNFAIR_LOCK_FLAG_ADAPTIVE_SPIN;
    return supported ? lock_unfair<&os_unfair_lock_lock_with_flags>(lock, flags) : os_unfair_lock_lock_with_flags(lock, flags);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[gnu::used, gnu::section("__DATA,__interpose,interposing")]] constinit const std::tuple interpositions{
    Interposition<&system_realloc>{.replacement = resize<&system_realloc>},
    Interposition<&reallocf>{.replacement = resize<&reallocf>},
    Interposition<&system_reallocarray>{.replacement = resize_array<&system_reallocarray>},
    Interposition<&system_reallocarrayf>{.replacement = resize_array<&system_reallocarrayf>},
    Interposition<&malloc_zone_realloc>{.replacement = resize<&malloc_zone_realloc>},
    Interposition<&malloc_type_realloc>{.replacement = resize<&malloc_type_realloc>},
    Interposition<&malloc_type_zone_realloc>{.replacement = resize<&malloc_type_zone_realloc>},
    Interposition<&pthread_mutex_lock>{.replacement = lock_mutex},
    Interposition<&os_unfair_lock_lock>{.replacement = lock_unfair<&os_unfair_lock_lock>},
    Interposition<&os_unfair_lock_lock_with_flags>{.replacement = lock_unfair_with_flags}
};
static_assert(sizeof(interpositions) == std::tuple_size_v<decltype(interpositions)> * 2U * sizeof(void*));

}
