#include <malloc/_malloc_type.h>
#include <malloc/malloc.h>
#include <os/lock.h>
#include <pthread.h>

#include <bit>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <tuple>

#include "bench/trace.hpp"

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
counted objc_msgSend, objc_msg_send
counted objc_msgSendSuper2, objc_msg_send
counted objc_alloc, objc_msg_send
counted objc_alloc_init, objc_msg_send
counted objc_retain, objc_retain
counted objc_retainAutoreleasedReturnValue, objc_retain
counted objc_claimAutoreleasedReturnValue, objc_retain
counted objc_storeStrong, objc_retain
counted objc_release, objc_release
counted objc_autorelease, objc_autorelease
counted objc_autoreleaseReturnValue, objc_autorelease
)"
#if defined(__arm64e__)
        R"(
.irp register, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28
counted objc_retain_x\register, objc_retain
counted objc_release_x\register, objc_release
.endr
)"
#endif
        ".text\n");

namespace {

// --- [MODELS] --------------------------------------------------------------------------

template <auto Function>
struct Interposition {
    decltype(Function) replacement;
    decltype(Function) original{Function};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::constructor]] auto register_interposer() noexcept -> void { bench_register_interposer(std::bit_cast<std::uintptr_t>(&register_interposer)); }

template <auto Function>
auto resize(auto... arguments) {
    bench_resizing(malloc_size(std::get<void*>(std::tuple{arguments...})));
    [[clang::musttail]] return Function(arguments...);
}

extern "C" {
static auto lock_mutex(pthread_mutex_t* const mutex) -> int {
    const auto wait = [mutex] {
        bench_contended();
        return pthread_mutex_lock(mutex);
    };
    const int status = pthread_mutex_trylock(mutex);
    return status == EBUSY ? wait() : status;
}
}

auto wait_unfair(os_unfair_lock_t lock) noexcept -> bool {
    bench_contended();
    os_unfair_lock_lock(lock);
    return true;
}

auto lock_unfair(os_unfair_lock_t lock) noexcept -> void { static_cast<void>(os_unfair_lock_trylock(lock) || wait_unfair(lock)); }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[gnu::used, gnu::section("__DATA,__interpose")]] constinit const std::tuple interpositions{
    Interposition<&system_realloc>{.replacement = resize<&system_realloc>},
    Interposition<&reallocf>{.replacement = resize<&reallocf>},
    Interposition<&malloc_zone_realloc>{.replacement = resize<&malloc_zone_realloc>},
    Interposition<&malloc_type_realloc>{.replacement = resize<&malloc_type_realloc>},
    Interposition<&malloc_type_zone_realloc>{.replacement = resize<&malloc_type_zone_realloc>},
    Interposition<&pthread_mutex_lock>{.replacement = lock_mutex},
    Interposition<&os_unfair_lock_lock>{.replacement = lock_unfair}
};
static_assert(sizeof(interpositions) == std::tuple_size_v<decltype(interpositions)> * 2U * sizeof(void*));

}
