#include <malloc.h>
#include <pthread.h>

#include <atomic>
#include <bit>
#include <cerrno>
#include <cstddef>
#include <cstdint>

#include "bench/trace.hpp"

// --- [VALUES] --------------------------------------------------------------------------

const char bench::interposer_marker{};

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" {
auto system_malloc(std::size_t size) noexcept -> void* __asm__("__libc_malloc");
auto system_calloc(std::size_t count, std::size_t size) noexcept -> void* __asm__("__libc_calloc");
auto system_memalign(std::size_t alignment, std::size_t size) noexcept -> void* __asm__("__libc_memalign");
auto system_valloc(std::size_t size) noexcept -> void* __asm__("__libc_valloc");
auto system_pvalloc(std::size_t size) noexcept -> void* __asm__("__libc_pvalloc");
auto system_realloc(void* block, std::size_t size) noexcept -> void* __asm__("__libc_realloc");
auto system_free(void* block) noexcept -> void __asm__("__libc_free");
auto system_mutex_lock(pthread_mutex_t* mutex) noexcept -> int;
#ifdef __aarch64__
__asm__(".symver system_mutex_lock, __pthread_mutex_lock@GLIBC_2.17");
#else
__asm__(".symver system_mutex_lock, __pthread_mutex_lock@GLIBC_2.2.5");
#endif

auto counted_malloc(std::size_t size) noexcept -> void* __asm__("malloc");
auto counted_calloc(std::size_t count, std::size_t size) noexcept -> void* __asm__("calloc");
auto counted_aligned_alloc(std::size_t alignment, std::size_t size) noexcept -> void* __asm__("aligned_alloc");
auto counted_memalign(std::size_t alignment, std::size_t size) noexcept -> void* __asm__("memalign");
auto counted_posix_memalign(void** block, std::size_t alignment, std::size_t size) noexcept -> int __asm__("posix_memalign");
auto counted_valloc(std::size_t size) noexcept -> void* __asm__("valloc");
auto counted_pvalloc(std::size_t size) noexcept -> void* __asm__("pvalloc");
auto counted_realloc(void* block, std::size_t size) noexcept -> void* __asm__("realloc");
auto counted_free(void* block) noexcept -> void __asm__("free");
auto counted_mutex_lock(pthread_mutex_t* mutex) noexcept -> int __asm__("pthread_mutex_lock");
}

namespace {

extern "C" {
static auto record(std::uint64_t interval, const void* const taken, std::size_t released) noexcept -> void {
    bench::perform(interval != 0U && (taken != nullptr || released != 0U), [=] noexcept { bench::moved(interval, std::bit_cast<std::uintptr_t>(taken), released); });
}

static auto allocated(void* const block [[clang::lifetimebound]]) noexcept -> void* {
    record(bench::trace_interval(), block, 0U);
    return block;
}
}

}

// --- [ALLOCATIONS]

extern "C" {
auto counted_malloc(std::size_t size) noexcept -> void* { return allocated(system_malloc(size)); }

auto counted_calloc(std::size_t count, std::size_t size) noexcept -> void* { return allocated(system_calloc(count, size)); }

auto counted_aligned_alloc(std::size_t alignment, std::size_t size) noexcept -> void* {
    const bool valid = std::has_single_bit(alignment);
    bench::perform(!valid, [] static noexcept { errno = EINVAL; });
    return valid ? allocated(system_memalign(alignment, size)) : nullptr;
}

auto counted_memalign(std::size_t alignment, std::size_t size) noexcept -> void* { return allocated(system_memalign(alignment, size)); }

auto counted_posix_memalign(void** const block, std::size_t alignment, std::size_t size) noexcept -> int {
    const bool valid = alignment >= sizeof(void*) && std::has_single_bit(alignment);
    auto* const aligned = valid ? allocated(system_memalign(alignment, size)) : nullptr;
    bench::perform(aligned != nullptr, [=] noexcept { *block = aligned; });
    return aligned != nullptr ? 0 : valid ? ENOMEM : EINVAL;
}

auto counted_valloc(std::size_t size) noexcept -> void* { return allocated(system_valloc(size)); }

auto counted_pvalloc(std::size_t size) noexcept -> void* { return allocated(system_pvalloc(size)); }

auto counted_realloc(void* const block, std::size_t size) noexcept -> void* {
    const auto interval = bench::trace_interval();
    const auto previous = interval == 0U ? 0UZ : malloc_usable_size(block);
    auto* const next = system_realloc(block, size);
    record(interval, next, next != nullptr || size == 0U ? previous : 0U);
    return next;
}

auto counted_free(void* const block) noexcept -> void {
    const auto interval = bench::trace_interval();
    record(interval, nullptr, interval == 0U ? 0UZ : malloc_usable_size(block));
    system_free(block);
}

// --- [CONTENTION]

auto counted_mutex_lock(pthread_mutex_t* const mutex) noexcept -> int {
    constexpr auto shared = 1U << 7U;
    const auto interval = bench::trace_interval();
    const bool probe = interval != 0U && (static_cast<unsigned int>(std::atomic_ref{mutex->__data.__kind}.load(std::memory_order_relaxed)) & ~shared) <= PTHREAD_MUTEX_ADAPTIVE_NP;
    const int status = probe ? pthread_mutex_trylock(mutex) : system_mutex_lock(mutex);
    const bool contended = probe && status == EBUSY;
    const int acquired = contended ? system_mutex_lock(mutex) : status;
    bench::perform(contended && acquired == 0, [interval] noexcept { bench::contended(interval); });
    return acquired;
}
}
