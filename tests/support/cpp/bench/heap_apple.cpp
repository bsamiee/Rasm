#include <dlfcn.h>
#include <execinfo.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <malloc/_malloc_type.h>
#include <malloc/malloc.h>
#include <pthread.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>

#include "heap.hpp"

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
    static inline constinit pthread_key_t resized{};
    static inline constinit std::array<Image, 2> allocators{};
};

class Resizing {
public:
    explicit Resizing(std::size_t size) noexcept { hold(size); }

    Resizing(Resizing&&) = delete;
    auto operator=(Resizing&&) -> Resizing& = delete;

    ~Resizing() { hold(outer_); }

    static auto held() noexcept -> std::size_t { return std::bit_cast<std::size_t>(pthread_getspecific(Tracing::resized)); }

private:
    static auto hold(std::size_t size) noexcept -> void { static_cast<void>(pthread_setspecific(Tracing::resized, std::bit_cast<const void*>(size))); }

    std::size_t outer_{held()};
};

template <auto Function>
struct Interposition {
    decltype(Function) replacement;
    decltype(Function) original{Function};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    const auto interval = allocates && made == 0U ? std::nullopt : bench::open_interval();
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
    const Resizing held{malloc_size(arguments...[Block])};
    return Function(arguments...);
}

}

auto bench::attach() noexcept -> void {
    static_cast<void>(pthread_once(&Tracing::prepared, [] static noexcept {
        static_cast<void>(pthread_key_create(&Tracing::resized, nullptr));
        Tracing::allocators = {image_of(std::bit_cast<std::uintptr_t>(&logged)), image_of(std::bit_cast<std::uintptr_t>(&malloc_size))};
    }));
    std::atomic_ref{malloc_logger}.store(&logged, std::memory_order_release);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

namespace {

[[gnu::used, gnu::section("__DATA,__interpose,interposing,no_dead_strip")]] constinit const std::tuple interpositions{
    Interposition<&system_realloc>{.replacement = resize<&system_realloc>},
    Interposition<&reallocf>{.replacement = resize<&reallocf>},
    Interposition<&system_reallocarray>{.replacement = resize<&system_reallocarray>},
    Interposition<&system_reallocarrayf>{.replacement = resize<&system_reallocarrayf>},
    Interposition<&malloc_zone_realloc>{.replacement = resize<&malloc_zone_realloc, 1UZ>},
    Interposition<&malloc_type_realloc>{.replacement = resize<&malloc_type_realloc>},
    Interposition<&malloc_type_zone_realloc>{.replacement = resize<&malloc_type_zone_realloc, 1UZ>}
};
static_assert(sizeof(interpositions) == std::tuple_size_v<decltype(interpositions)> * 2U * sizeof(void*));

}
