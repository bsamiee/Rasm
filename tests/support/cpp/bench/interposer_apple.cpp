#include <malloc/_malloc_type.h>
#include <malloc/malloc.h>
#include <os/lock.h>
#include <pthread.h>

#include <bit>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <optional>
#include <tuple>

#include "bench/ledger.h"
#include "bench/trace.hpp"

#define BENCH_OBJC_HOOK(symbol, counter) "counted " #symbol ", objc_" #counter "\n"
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
#include "objc_hooks.def"
        ".text\n");
#undef BENCH_OBJC_HOOK

namespace {

// --- [VALUES] --------------------------------------------------------------------------

[[gnu::used, gnu::section("__TEXT,__bench_hooks")]] constexpr char interposer_anchor{};

// --- [TYPES] ---------------------------------------------------------------------------

template <auto Function>
struct Interposition {
    decltype(Function) replacement;
    decltype(Function) original{Function};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <auto Function>
auto resize(auto block, std::size_t requested, auto... arguments) noexcept(noexcept(Function(block, requested, arguments...))) -> decltype(block) {
    const auto observe = [](decltype(block) original, std::size_t size, decltype(arguments)... rest) static noexcept {
        const bench::Resize_event event{std::bit_cast<std::uintptr_t>(original), size, std::nullopt};
        return Function(original, size, rest...);
    };
    const bool records = block != nullptr && bench::Resize_event::recording(requested);
    [[clang::musttail]] return (records ? &decltype(observe)::operator() : Function)(block, requested, arguments...);
}

template <auto Function>
auto resize_zone(auto zone, auto block, std::size_t requested, auto... arguments) noexcept(noexcept(Function(zone, block, requested, arguments...))) -> decltype(block) {
    const auto observe = [](decltype(zone) owner, decltype(block) original, std::size_t size, decltype(arguments)... rest) static noexcept {
        const auto allocation_zone = owner == nullptr ? std::nullopt : std::optional<malloc_zone_t&>{*owner};
        const bench::Resize_event event{std::bit_cast<std::uintptr_t>(original), size, allocation_zone};
        return Function(owner, original, size, rest...);
    };
    const bool records = block != nullptr && bench::Resize_event::recording(requested);
    [[clang::musttail]] return (records ? &decltype(observe)::operator() : Function)(zone, block, requested, arguments...);
}

template <auto Function>
auto resize_array(auto block, std::size_t count, std::size_t width) noexcept -> decltype(block) {
    const auto observe = [](decltype(block) original, std::size_t elements, std::size_t stride) static noexcept {
        std::size_t requested{};
        const bool overflow = __builtin_mul_overflow(elements, stride, &requested);
        const bench::Resize_event event{overflow ? 0U : std::bit_cast<std::uintptr_t>(original), requested, std::nullopt};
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
        (status == 0 ? record_contention : +[] static noexcept {})();
        return status;
    };
    const int status = pthread_mutex_trylock(mutex);
    return status == EBUSY ? wait() : status;
}
}

template <auto Acquire>
auto lock_unfair(os_unfair_lock_t lock, auto... flags) noexcept -> void {
    const auto wait = [](os_unfair_lock_t target, decltype(flags)... options) static noexcept {
        Acquire(target, options...);
        record_contention();
    };
    (os_unfair_lock_trylock(lock) ? +[](os_unfair_lock_t, decltype(flags)...) static noexcept {} : +wait)(lock, flags...);
}

auto lock_unfair_with_flags(os_unfair_lock_t lock, os_unfair_lock_flags_t flags) noexcept -> void {
    const bool supported = flags == OS_UNFAIR_LOCK_FLAG_NONE || flags == OS_UNFAIR_LOCK_FLAG_ADAPTIVE_SPIN;
    (supported ? lock_unfair<&os_unfair_lock_lock_with_flags, os_unfair_lock_flags_t> : os_unfair_lock_lock_with_flags)(lock, flags);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[gnu::used, gnu::section("__DATA,__interpose,interposing")]] constinit const std::tuple interpositions{
    Interposition<&system_realloc>{.replacement = resize<&system_realloc>},
    Interposition<&reallocf>{.replacement = resize<&reallocf>},
    Interposition<&system_reallocarray>{.replacement = resize_array<&system_reallocarray>},
    Interposition<&system_reallocarrayf>{.replacement = resize_array<&system_reallocarrayf>},
    Interposition<&malloc_zone_realloc>{.replacement = resize_zone<&malloc_zone_realloc>},
    Interposition<&malloc_type_realloc>{.replacement = resize<&malloc_type_realloc>},
    Interposition<&malloc_type_zone_realloc>{.replacement = resize_zone<&malloc_type_zone_realloc>},
    Interposition<&pthread_mutex_lock>{.replacement = lock_mutex},
    Interposition<&os_unfair_lock_lock>{.replacement = lock_unfair<&os_unfair_lock_lock>},
    Interposition<&os_unfair_lock_lock_with_flags>{.replacement = lock_unfair_with_flags}
};
static_assert(sizeof(interpositions) == std::tuple_size_v<decltype(interpositions)> * 2U * sizeof(void*));

}
