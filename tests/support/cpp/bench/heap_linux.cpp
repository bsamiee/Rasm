#include <malloc.h>
#include <pthread.h>
#include <unwind.h>

#include <algorithm>
#include <atomic>
#include <bit>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <optional>

#include "counters.hxx"
#include "heap.hxx"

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
auto counted_memalign(std::size_t alignment, std::size_t size) noexcept -> void* __asm__("memalign");
auto counted_valloc(std::size_t size) noexcept -> void* __asm__("valloc");
auto counted_pvalloc(std::size_t size) noexcept -> void* __asm__("pvalloc");
auto counted_aligned_alloc(std::size_t alignment, std::size_t size) noexcept -> void* __asm__("aligned_alloc");
auto counted_posix_memalign(void** block, std::size_t alignment, std::size_t size) noexcept -> int __asm__("posix_memalign");
auto counted_realloc(void* block, std::size_t size) noexcept -> void* __asm__("realloc");
auto counted_free(void* block) noexcept -> void __asm__("free");
auto counted_free_sized(void* block, std::size_t) noexcept -> void __asm__("free_sized");
auto counted_free_aligned_sized(void* block, std::size_t, std::size_t) noexcept -> void __asm__("free_aligned_sized");
auto counted_pthread_mutex_lock(pthread_mutex_t* mutex) noexcept -> int __asm__("pthread_mutex_lock");
}

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Tracing {
    static inline constinit std::atomic<std::uint64_t> contended{};
    [[gnu::tls_model("initial-exec")]] static inline constinit thread_local bool walking{};
};

struct Walk {
    std::uintptr_t caller{};
    bench::Call_stack stack{};
    std::size_t depth{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ALLOCATIONS]

extern "C" {
static auto visit_frame(_Unwind_Context* const context, void* const argument) noexcept -> _Unwind_Reason_Code {
    auto& walk = *static_cast<Walk*>(argument);
    const auto address = _Unwind_GetIP(context);
    const bool calls = address != 0U && (walk.depth != 0U || address == walk.caller);
    walk.stack[walk.depth] = calls ? std::bit_cast<const void*>(address) : nullptr;
    walk.depth += calls ? 1U : 0U;
    return address == 0U || walk.depth == walk.stack.size() ? _URC_END_OF_STACK : _URC_NO_REASON;
}
}

auto stack_from(std::uintptr_t caller) noexcept -> bench::Call_stack {
    Walk walk{.caller = caller};
    Tracing::walking = true;
    static_cast<void>(_Unwind_Backtrace(&visit_frame, &walk));
    Tracing::walking = false;
    return walk.stack;
}

auto interval() noexcept -> std::optional<std::uint64_t> { return Tracing::walking ? std::nullopt : bench::open_interval(); }

extern "C" {
static auto changed(std::optional<std::uint64_t> began, void* const taken, std::size_t released, const void* const caller) noexcept -> void {
    std::ranges::for_each(began, [=](std::uint64_t open) noexcept {
        const bench::Saved_errno saved;
        const auto stack = taken == nullptr ? bench::Call_stack{} : stack_from(std::bit_cast<std::uintptr_t>(caller));
        bench::record(open, {.taken = taken != nullptr ? malloc_usable_size(taken) : 0UZ, .released = released}, stack);
    });
}

static auto allocated(void* const block [[clang::lifetimebound]], const void* const caller) noexcept -> void* {
    changed(block != nullptr ? interval() : std::nullopt, block, 0U, caller);
    return block;
}

static auto release(void* const block) noexcept -> void {
    const auto began = block != nullptr ? interval() : std::nullopt;
    changed(began, nullptr, began ? malloc_usable_size(block) : 0UZ, nullptr);
    system_free(block);
}
}

}

// --- [TRACING]

auto bench::attach() noexcept -> void {}

auto bench::events() noexcept -> Counters { return {.lock_contention = static_cast<double>(Tracing::contended.load(std::memory_order_relaxed))}; }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" {

// --- [ALLOCATIONS]

auto counted_malloc(std::size_t size) noexcept -> void* { return allocated(system_malloc(size), __builtin_return_address(0)); }

auto counted_calloc(std::size_t count, std::size_t size) noexcept -> void* { return allocated(system_calloc(count, size), __builtin_return_address(0)); }

auto counted_memalign(std::size_t alignment, std::size_t size) noexcept -> void* { return allocated(system_memalign(alignment, size), __builtin_return_address(0)); }

auto counted_valloc(std::size_t size) noexcept -> void* { return allocated(system_valloc(size), __builtin_return_address(0)); }

auto counted_pvalloc(std::size_t size) noexcept -> void* { return allocated(system_pvalloc(size), __builtin_return_address(0)); }

auto counted_aligned_alloc(std::size_t alignment, std::size_t size) noexcept -> void* {
    const bool valid = std::has_single_bit(alignment);
    errno = valid ? errno : EINVAL;
    return valid ? allocated(system_memalign(alignment, size), __builtin_return_address(0)) : nullptr;
}

auto counted_posix_memalign(void** const block, std::size_t alignment, std::size_t size) noexcept -> int {
    const bench::Saved_errno saved;
    const bool valid = alignment >= sizeof(void*) && std::has_single_bit(alignment);
    auto* const made = valid ? allocated(system_memalign(alignment, size), __builtin_return_address(0)) : nullptr;
    std::ranges::fill_n(block, made != nullptr ? 1 : 0, made);
    return made != nullptr ? 0 : valid ? ENOMEM : EINVAL;
}

auto counted_realloc(void* const block, std::size_t size) noexcept -> void* {
    const auto began = interval();
    const auto held = began && block != nullptr ? malloc_usable_size(block) : 0UZ;
    auto* const made = system_realloc(block, size);
    const auto released = made != nullptr || size == 0U ? held : 0UZ;
    changed(made != nullptr || released != 0U ? began : std::nullopt, made, released, __builtin_return_address(0));
    return made;
}

auto counted_free(void* const block) noexcept -> void { release(block); }

auto counted_free_sized(void* const block, std::size_t) noexcept -> void { release(block); }

auto counted_free_aligned_sized(void* const block, std::size_t, std::size_t) noexcept -> void { release(block); }

// --- [CONTENTION]

auto counted_pthread_mutex_lock(pthread_mutex_t* const mutex) noexcept -> int {
    const int tried = pthread_mutex_trylock(mutex);
    Tracing::contended.fetch_add(tried == EBUSY ? 1U : 0U, std::memory_order_relaxed);
    return tried == EBUSY ? system_mutex_lock(mutex) : tried;
}
}
