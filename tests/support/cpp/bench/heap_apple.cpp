#include <dlfcn.h>
#include <execinfo.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <malloc/_malloc_type.h>
#include <malloc/malloc.h>
#include <os/lock.h>
#include <pthread.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>

#include "counters.hxx"
#include "heap.hxx"

extern "C" {
extern void (*malloc_logger)(std::uint32_t, std::uintptr_t, std::uintptr_t, std::uintptr_t, std::uintptr_t, std::uint32_t);

[[gnu::nothrow]] auto system_realloc(void* _Nullable block, std::size_t size) noexcept -> void* _Nullable __asm__("_realloc");
[[gnu::nothrow]] auto system_reallocarray(void* _Nullable block, std::size_t count, std::size_t width) noexcept -> void* _Nullable __asm__("_reallocarray$DARWIN_EXTSN");
[[gnu::nothrow]] auto system_reallocarrayf(void* _Nullable block, std::size_t count, std::size_t width) noexcept -> void* _Nullable __asm__("_reallocarrayf$DARWIN_EXTSN");
}

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Image {
    std::uintptr_t begin;
    std::size_t size;
};

struct Tracing {
    static inline constinit pthread_once_t prepared = PTHREAD_ONCE_INIT;
    static inline constinit std::atomic<bool> ready{};
    static inline constinit pthread_key_t resized{};
    static inline constinit std::array<Image, 2> allocators{};
    static inline constinit std::atomic<std::uint64_t> contended{};
    static std::array<std::atomic<std::uint64_t>, 4> sends __asm__("_bench_objc_sends");
};

[[gnu::used]] constinit std::array<std::atomic<std::uint64_t>, 4> Tracing::sends{};

struct Resizing {
    std::size_t outer{held()};

    explicit Resizing(std::size_t size) noexcept { hold(size); }

    Resizing(Resizing&&) = delete;
    auto operator=(Resizing&&) -> Resizing& = delete;

    ~Resizing() { hold(outer); }

    static auto held() noexcept -> std::size_t { return Tracing::ready.load(std::memory_order_acquire) ? std::bit_cast<std::size_t>(pthread_getspecific(Tracing::resized)) : 0UZ; }

    static auto hold(std::size_t size) noexcept -> void { static_cast<void>(pthread_setspecific(Tracing::resized, std::bit_cast<const void*>(size))); }
};

template <auto Function>
struct Interposition {
    decltype(Function) replacement;
    decltype(Function) original{Function};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ALLOCATIONS]

auto image_of(std::uintptr_t address) noexcept -> Image {
    Dl_info info{};
    unsigned long size{};
    const bool found = dladdr(std::bit_cast<const void*>(address), &info) != 0;
    const auto* const text = found ? getsegmentdata(static_cast<const mach_header_64*>(info.dli_fbase), "__TEXT", &size) : nullptr;
    return {.begin = std::bit_cast<std::uintptr_t>(text), .size = size};
}

auto callers() noexcept -> bench::Call_stack {
    std::array<void*, 24> frames{};
    const auto depth = static_cast<std::size_t>(std::max(backtrace(frames.data(), static_cast<int>(frames.size())), 0));
    const auto allocates = [](const void* frame) static noexcept {
        return std::ranges::any_of(Tracing::allocators, [at = std::bit_cast<std::uintptr_t>(frame)](const Image& image) noexcept { return at - image.begin < image.size; });
    };
    bench::Call_stack stack{};
    std::ranges::copy(std::span{frames}.first(depth) | std::views::drop_while(allocates) | std::views::take(stack.size()), stack.begin());
    return stack;
}

extern "C" {
static void logged(std::uint32_t type, std::uintptr_t, std::uintptr_t old, std::uintptr_t, std::uintptr_t made, std::uint32_t) noexcept {
    constexpr std::uint32_t allocation = 2U;
    constexpr std::uint32_t deallocation = 4U;
    const bool allocates = (type & allocation) != 0U;
    const bool frees = (type & deallocation) != 0U && old != 0U;
    const auto interval = (!allocates && !frees) || (allocates && made == 0U) ? std::nullopt : bench::open_interval();
    std::ranges::for_each(interval, [made, old, allocates, frees](std::uint64_t open) noexcept {
        const bench::Saved_errno saved;
        const auto size_of = [](std::uintptr_t block) static noexcept { return malloc_size(std::bit_cast<const void*>(block)); };
        const auto taken = allocates ? size_of(made) : 0UZ;
        const auto released = !frees ? 0UZ : allocates ? Resizing::held() : size_of(old);
        bench::record(open, {.taken = taken, .released = released, .sized = allocates == (taken != 0U) && frees == (released != 0U)}, allocates ? callers() : bench::Call_stack{});
    });
}
}

template <auto Function, std::size_t Block = 0UZ>
auto resize(auto... arguments) noexcept(noexcept(Function(arguments...))) -> decltype(Function(arguments...)) {
    const auto held = Tracing::ready.load(std::memory_order_acquire) ? std::optional<Resizing>{std::in_place, malloc_size(arguments...[Block])} : std::optional<Resizing>{};
    return Function(arguments...);
}

// --- [CONTENTION]

auto count_contention(bool waits) noexcept -> void { Tracing::contended.fetch_add(waits ? 1U : 0U, std::memory_order_relaxed); }

extern "C" {
static auto lock_mutex(pthread_mutex_t* const mutex) -> int {
    const int tried = pthread_mutex_trylock(mutex);
    count_contention(tried == EBUSY);
    return tried == EBUSY ? pthread_mutex_lock(mutex) : tried;
}
}

template <auto Acquire>
auto lock_unfair(os_unfair_lock_t lock, auto... flags) noexcept -> void {
    const bool taken = os_unfair_lock_trylock(lock);
    count_contention(!taken);
    const auto acquire = taken ? +[](os_unfair_lock_t, decltype(flags)...) static {} : Acquire;
    acquire(lock, flags...);
}

}

// --- [TRACING]

auto bench::attach() noexcept -> void {
    static_cast<void>(pthread_once(&Tracing::prepared, [] static noexcept {
        Tracing::allocators = {image_of(std::bit_cast<std::uintptr_t>(&logged)), image_of(std::bit_cast<std::uintptr_t>(&malloc_size))};
        Tracing::ready.store(pthread_key_create(&Tracing::resized, nullptr) == 0, std::memory_order_release);
    }));
    std::atomic_ref{malloc_logger}.store(&logged, std::memory_order_release);
}

auto bench::events() noexcept -> Counters {
    const auto read = [](const std::atomic<std::uint64_t>& count) static noexcept { return static_cast<double>(count.load(std::memory_order_relaxed)); };
    const auto& [retain, release, autorelease, msg_send] = Tracing::sends;
    return {.lock_contention = read(Tracing::contended), .objc_retain = read(retain), .objc_release = read(release), .objc_autorelease = read(autorelease), .objc_msg_send = read(msg_send)};
}

// --- [COMPOSITION] ---------------------------------------------------------------------

__asm__(R"(
.macro counted function, slot
.text
.p2align 2
counted_\function:
    adrp x16, _bench_objc_sends@PAGE
    add x16, x16, _bench_objc_sends@PAGEOFF
    add x16, x16, #(8 * \slot)
    mov x17, #1
    stadd x17, [x16]
    b _\function
.section __DATA,__interpose,interposing,no_dead_strip
.p2align 3
.quad counted_\function, _\function
.endm

.irp function, objc_retain, objc_retainAutoreleasedReturnValue, objc_claimAutoreleasedReturnValue, objc_storeStrong
counted \function, 0
.endr
counted objc_release, 1
.irp function, objc_autorelease, objc_autoreleaseReturnValue
counted \function, 2
.endr
.irp function, objc_msgSend, objc_msgSendSuper2, objc_alloc, objc_alloc_init
counted \function, 3
.endr
.text
)");

namespace {

[[gnu::used, gnu::section("__DATA,__interpose,interposing,no_dead_strip")]] constinit const std::tuple interpositions{
    Interposition<&system_realloc>{.replacement = resize<&system_realloc>},
    Interposition<&reallocf>{.replacement = resize<&reallocf>},
    Interposition<&system_reallocarray>{.replacement = resize<&system_reallocarray>},
    Interposition<&system_reallocarrayf>{.replacement = resize<&system_reallocarrayf>},
    Interposition<&malloc_zone_realloc>{.replacement = resize<&malloc_zone_realloc, 1UZ>},
    Interposition<&malloc_type_realloc>{.replacement = resize<&malloc_type_realloc>},
    Interposition<&malloc_type_zone_realloc>{.replacement = resize<&malloc_type_zone_realloc, 1UZ>},
    Interposition<&pthread_mutex_lock>{.replacement = lock_mutex},
    Interposition<&os_unfair_lock_lock>{.replacement = lock_unfair<&os_unfair_lock_lock>},
    Interposition<&os_unfair_lock_lock_with_flags>{.replacement = lock_unfair<&os_unfair_lock_lock_with_flags>}
};
static_assert(sizeof(interpositions) == std::tuple_size_v<decltype(interpositions)> * 2U * sizeof(void*));

}
