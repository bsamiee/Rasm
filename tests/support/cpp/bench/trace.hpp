#pragma once

#ifdef __linux__
#include <stddef.h>
#include <stdint.h>
#endif

#include "bench/ledger.h"

#ifdef __cplusplus
extern "C" {
#define BENCH_TRACE_NOEXCEPT noexcept
#else
#define BENCH_TRACE_NOEXCEPT
#endif

#if defined(__APPLE__) || defined(__linux__)
void bench_register_interposer(const void* _Nonnull marker) BENCH_TRACE_NOEXCEPT;
#endif
#ifdef __linux__
[[nodiscard]] uint64_t bench_trace_interval(void) BENCH_TRACE_NOEXCEPT;
void bench_moved(uint64_t interval, void* _Nullable taken, size_t released) BENCH_TRACE_NOEXCEPT;
void bench_trace_contended(uint64_t interval) BENCH_TRACE_NOEXCEPT;
#endif

#undef BENCH_TRACE_NOEXCEPT
#ifdef __cplusplus
}
#endif

#ifdef __cplusplus
#ifdef __APPLE__
#include <malloc/malloc.h>
#include <pthread.h>
#include <ptrauth.h>
#endif

#include <array>
#include <atomic>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <optional>

#ifdef __APPLE__
extern "C" auto system_realloc(void* block, std::size_t size) -> void* __asm__("_realloc");
extern "C" auto system_reallocarray(void* block, std::size_t count, std::size_t width) -> void* __asm__("_reallocarray$DARWIN_EXTSN");
extern "C" auto system_reallocarrayf(void* block, std::size_t count, std::size_t width) -> void* __asm__("_reallocarrayf$DARWIN_EXTSN");
#endif

namespace bench {

// --- [MODELS] --------------------------------------------------------------------------

struct Image {
    std::uintptr_t begin;
    std::size_t size;

    constexpr auto holds(std::uintptr_t address) const noexcept -> bool { return address - begin < size; }
};

#ifdef __APPLE__
#if defined(__arm64e__)
#define BENCH_OBJC_REGISTER_HOOK(visit, reg) visit(objc_retain_x##reg, retain) visit(objc_release_x##reg, release)
#define BENCH_OBJC_REGISTER_HOOKS(visit)     \
    BENCH_OBJC_REGISTER_HOOK(visit, 1)      \
    BENCH_OBJC_REGISTER_HOOK(visit, 2)      \
    BENCH_OBJC_REGISTER_HOOK(visit, 3)      \
    BENCH_OBJC_REGISTER_HOOK(visit, 4)      \
    BENCH_OBJC_REGISTER_HOOK(visit, 5)      \
    BENCH_OBJC_REGISTER_HOOK(visit, 6)      \
    BENCH_OBJC_REGISTER_HOOK(visit, 7)      \
    BENCH_OBJC_REGISTER_HOOK(visit, 8)      \
    BENCH_OBJC_REGISTER_HOOK(visit, 9)      \
    BENCH_OBJC_REGISTER_HOOK(visit, 10)     \
    BENCH_OBJC_REGISTER_HOOK(visit, 11)     \
    BENCH_OBJC_REGISTER_HOOK(visit, 12)     \
    BENCH_OBJC_REGISTER_HOOK(visit, 13)     \
    BENCH_OBJC_REGISTER_HOOK(visit, 14)     \
    BENCH_OBJC_REGISTER_HOOK(visit, 15)     \
    BENCH_OBJC_REGISTER_HOOK(visit, 19)     \
    BENCH_OBJC_REGISTER_HOOK(visit, 20)     \
    BENCH_OBJC_REGISTER_HOOK(visit, 21)     \
    BENCH_OBJC_REGISTER_HOOK(visit, 22)     \
    BENCH_OBJC_REGISTER_HOOK(visit, 23)     \
    BENCH_OBJC_REGISTER_HOOK(visit, 24)     \
    BENCH_OBJC_REGISTER_HOOK(visit, 25)     \
    BENCH_OBJC_REGISTER_HOOK(visit, 26)     \
    BENCH_OBJC_REGISTER_HOOK(visit, 27)     \
    BENCH_OBJC_REGISTER_HOOK(visit, 28)
#define BENCH_OBJC_REGISTER_ALIASES(visit) BENCH_OBJC_REGISTER_HOOK(visit, 0)
#else
#define BENCH_OBJC_REGISTER_HOOKS(visit)
#define BENCH_OBJC_REGISTER_ALIASES(visit)
#endif
#define BENCH_OBJC_HOOKS(visit)                            \
    visit(objc_msgSend, msg_send)                          \
    visit(objc_msgSendSuper2, msg_send)                    \
    visit(objc_alloc, msg_send)                            \
    visit(objc_alloc_init, msg_send)                       \
    visit(objc_retain, retain)                             \
    visit(objc_retainAutoreleasedReturnValue, retain)      \
    visit(objc_claimAutoreleasedReturnValue, retain)        \
    visit(objc_storeStrong, retain)                        \
    visit(objc_release, release)                           \
    visit(objc_autorelease, autorelease)                   \
    visit(objc_autoreleaseReturnValue, autorelease)         \
    BENCH_OBJC_REGISTER_HOOKS(visit)
#define BENCH_OBJC_IMPORTS(visit) BENCH_OBJC_HOOKS(visit) BENCH_OBJC_REGISTER_ALIASES(visit)

struct Objc_traffic {
    static std::atomic<std::uint64_t> retain __asm__("_bench_objc_retain");
    static std::atomic<std::uint64_t> release __asm__("_bench_objc_release");
    static std::atomic<std::uint64_t> autorelease __asm__("_bench_objc_autorelease");
    static std::atomic<std::uint64_t> msg_send __asm__("_bench_objc_msg_send");
};
#endif

// --- [RECORDING] -----------------------------------------------------------------------

#ifdef __APPLE__
class Resize_event final {
public:
    static auto recording() noexcept -> bool;

    Resize_event(const void* original, std::size_t requested, malloc_zone_t* zone) noexcept;
    Resize_event(Resize_event&&) = delete;
    auto operator=(Resize_event&&) -> Resize_event& = delete;
    ~Resize_event();

    auto released(std::uintptr_t original, std::size_t requested, const malloc_zone_t* zone) noexcept -> std::optional<std::size_t>;

private:
    const pthread_key_t* context_;
    std::uintptr_t original_;
    std::size_t requested_;
    const malloc_zone_t* zone_;
    std::optional<std::size_t> size_;
    std::optional<void*> previous_;
};
#endif

class Allocation_event final {
public:
    Allocation_event() noexcept;
#if defined(__linux__) && defined(BENCH_COUNTING_VARIABLE)
    explicit Allocation_event(std::uint64_t interval) noexcept;
    static auto interval() noexcept -> std::uint64_t;
#endif
    Allocation_event(Allocation_event&&) = delete;
    auto operator=(Allocation_event&&) -> Allocation_event& = delete;
    ~Allocation_event();

    explicit operator bool() const noexcept { return admitted_; }

    auto moved(std::size_t taken, std::size_t released, const std::array<const void*, bench_stack_depth>& stack) const noexcept -> void;
    auto contended() const noexcept -> void;

private:
    bool admitted_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef BENCH_COUNTING_VARIABLE
#if defined(__APPLE__) || defined(__linux__)
[[gnu::visibility("hidden")]] inline constinit std::atomic<const void*> interposer_marker{};
static_assert(decltype(interposer_marker)::is_always_lock_free);

auto interposer_image(auto image_of) noexcept -> Image {
    const auto* const marker = interposer_marker.load(std::memory_order_acquire);
    return marker == nullptr ? Image{} : image_of(std::bit_cast<std::uintptr_t>(marker));
}

auto function_address(auto function) noexcept -> std::uintptr_t {
#ifdef __APPLE__
    return std::bit_cast<std::uintptr_t>(ptrauth_strip(function, ptrauth_key_function_pointer));
#else
    return std::bit_cast<std::uintptr_t>(function);
#endif
}

auto interposer_binds(auto image_of, auto first, auto... rest) noexcept -> bool {
    const auto interposer = interposer_image(image_of);
    return interposer.holds(function_address(first)) && (interposer.holds(function_address(rest)) && ...);
}
#endif

auto trace_hooked() noexcept -> bool;
#ifdef __APPLE__
auto clear_trace() noexcept -> void;
#endif

auto start_trace() noexcept -> void;

auto stop_trace() noexcept -> void;

auto traced_events() noexcept -> bench_reading;
#else
constexpr auto trace_hooked() noexcept -> bool { return false; }

constexpr auto start_trace() noexcept -> void {}

constexpr auto stop_trace() noexcept -> void {}

constexpr auto traced_events() noexcept -> bench_reading {
    constexpr auto unavailable = std::numeric_limits<double>::quiet_NaN();
    return {
        .alloc_count = unavailable,
        .alloc_bytes = unavailable,
        .live_bytes = unavailable,
        .peak_bytes = unavailable,
        .lock_contention = unavailable,
        .objc_retain = unavailable,
        .objc_release = unavailable,
        .objc_autorelease = unavailable,
        .objc_msg_send = unavailable
    };
}
#endif

}
#endif
