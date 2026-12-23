#pragma once

#ifdef __APPLE__
#include <malloc/malloc.h>
#ifdef BENCH_COUNTING_VARIABLE
#include <ptrauth.h>
#endif

#include <atomic>
#include <optional>
#endif
#include <array>
#include <bit>
#include <cerrno>
#include <concepts>
#include <cstddef>
#include <cstdint>
#ifndef BENCH_COUNTING_VARIABLE
#include <limits>
#endif

#include "bench/ledger.h"

namespace bench {

// --- [TYPES] ---------------------------------------------------------------------------

struct Image {
    std::uintptr_t begin;
    std::size_t size;

    constexpr auto holds(std::uintptr_t address) const noexcept -> bool { return address - begin < size; }
};

#ifdef __APPLE__
struct Objc_traffic {
    static std::atomic<std::uint64_t> retain __asm__("_bench_objc_retain");
    static std::atomic<std::uint64_t> release __asm__("_bench_objc_release");
    static std::atomic<std::uint64_t> autorelease __asm__("_bench_objc_autorelease");
    static std::atomic<std::uint64_t> msg_send __asm__("_bench_objc_msg_send");
};
#endif

#ifdef __APPLE__
struct Trace_configuration;

class Resize_event final {
public:
    static auto recording(std::optional<std::size_t> requested = std::nullopt) noexcept -> bool;

    Resize_event(std::uintptr_t original, std::size_t requested, std::optional<malloc_zone_t&> zone) noexcept;
    Resize_event(Resize_event&&) = delete;
    auto operator=(Resize_event&&) -> Resize_event& = delete;
    ~Resize_event();

    auto released(std::uintptr_t original, std::size_t requested, std::optional<malloc_zone_t&> zone) noexcept -> std::optional<std::size_t>;

private:
    std::optional<const Trace_configuration&> context_;
    std::uintptr_t original_;
    std::size_t requested_;
    std::optional<malloc_zone_t&> zone_;
    std::optional<std::size_t> size_;
    std::optional<void*> previous_;
};
#endif

class Saved_errno final {
public:
    Saved_errno() noexcept = default;
    Saved_errno(Saved_errno&&) = delete;
    auto operator=(Saved_errno&&) -> Saved_errno& = delete;

    ~Saved_errno() { errno = value_; }

private:
    int value_{errno};
};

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

template <std::invocable Action>
auto perform(bool active, const Action& action) noexcept -> void {
    constexpr void (*execute)(const Action&) noexcept = [](const Action& work) static noexcept { work(); };
    constexpr void (*skip)(const Action&) noexcept = [](const Action&) static noexcept {};
    const auto selected = active ? execute : skip;
    selected(action);
}

#ifdef __linux__
[[gnu::weak]] extern const char interposer_marker;

auto trace_interval() noexcept -> std::uint64_t;

auto moved(std::uint64_t interval, std::uintptr_t block, std::size_t released) noexcept -> void;

auto contended(std::uint64_t interval) noexcept -> void;
#endif

#ifdef BENCH_COUNTING_VARIABLE
#if defined(__APPLE__) || defined(__linux__)
auto interposer_address() noexcept -> std::uintptr_t;

auto interposer_image(auto image_of) noexcept -> Image {
    const auto marker = interposer_address();
    return marker == 0U ? Image{} : image_of(marker);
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

#ifdef __APPLE__
extern "C" {
[[gnu::nothrow]] auto system_realloc(void* _Nullable block, std::size_t size) noexcept -> void* _Nullable __asm__("_realloc");
[[gnu::nothrow]] auto system_reallocarray(void* _Nullable block, std::size_t count, std::size_t width) noexcept -> void* _Nullable __asm__("_reallocarray$DARWIN_EXTSN");
[[gnu::nothrow]] auto system_reallocarrayf(void* _Nullable block, std::size_t count, std::size_t width) noexcept -> void* _Nullable __asm__("_reallocarrayf$DARWIN_EXTSN");
}
#endif
