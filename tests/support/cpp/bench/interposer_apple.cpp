#include <malloc/_malloc_type.h>
#include <malloc/malloc.h>
#include <os/lock.h>
#include <pthread.h>

#include <cerrno>
#include <cstddef>
#include <cstdlib>
#include <tuple>

#include "bench/ledger.h"

__asm__(R"(
.macro counted function, event
.text
.p2align 2
counted_\function:
    adrp x16, _rasm_bench_\event@GOTPAGE
    ldr x16, [x16, _rasm_bench_\event@GOTPAGEOFF]
    mov x17, #1
    stadd x17, [x16]
    b _\function
.section __DATA,__interpose,interposing
.p2align 3
.quad counted_\function, _\function
.endm
counted objc_msgSend, objc_msg_send
counted objc_msgSendSuper2, objc_msg_send
counted objc_retain, objc_retain
counted objc_release, objc_release
counted objc_autorelease, objc_autorelease
.irp register, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28
counted objc_retain_x\register, objc_retain
counted objc_release_x\register, objc_release
.endr
.text
)");

// --- [LINKAGE] -------------------------------------------------------------------------

extern "C" auto system_realloc(void* block, std::size_t size) -> void* __asm__("_realloc");

namespace {

// --- [MODELS] --------------------------------------------------------------------------

template <auto Function>
struct Interposition {
    decltype(Function) replacement;
    decltype(Function) original{Function};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <auto Function>
auto resize(auto... arguments) -> void* {
    rasm_bench_resizing(malloc_size(std::get<void*>(std::tuple{arguments...})));
    [[clang::musttail]] return Function(arguments...);
}

auto lock_mutex(pthread_mutex_t* const mutex) -> int {
    const int status = pthread_mutex_trylock(mutex);
    status == EBUSY ? rasm_bench_contended() : void();
    return status == EBUSY ? pthread_mutex_lock(mutex) : status;
}

auto wait_unfair(os_unfair_lock_t lock) noexcept -> void {
    rasm_bench_contended();
    os_unfair_lock_lock(lock);
}

auto lock_unfair(os_unfair_lock_t lock) noexcept -> void { os_unfair_lock_trylock(lock) ? void() : wait_unfair(lock); }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[gnu::used, gnu::section("__DATA,__interpose")]] constinit const std::tuple interpositions{
    Interposition<&system_realloc>{.replacement = resize<&system_realloc>},
    Interposition<&reallocf>{.replacement = resize<&reallocf>},
    Interposition<&malloc_zone_realloc>{.replacement = resize<&malloc_zone_realloc>},
    Interposition<&malloc_type_realloc>{.replacement = resize<&malloc_type_realloc>},
    Interposition<&malloc_type_zone_realloc>{.replacement = resize<&malloc_type_zone_realloc>},
    Interposition<&pthread_mutex_lock>{.replacement = lock_mutex},
    Interposition<&os_unfair_lock_lock>{.replacement = lock_unfair},
};
static_assert(sizeof(interpositions) == std::tuple_size_v<decltype(interpositions)> * 2U * sizeof(void*));

}
