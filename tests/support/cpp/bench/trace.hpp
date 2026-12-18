#pragma once

#include "bench/ledger.h"

#if defined(__APPLE__) || defined(__linux__)
#ifdef __cplusplus
extern "C" void bench_register_interposer(uintptr_t anchor) noexcept;
#else
void bench_register_interposer(uintptr_t anchor);
#endif
#endif

#ifdef __cplusplus
#ifdef __APPLE__
#include <ptrauth.h>
#endif

#include <array>
#include <atomic>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <limits>

#ifdef __APPLE__
extern "C" auto system_realloc(void* block, std::size_t size) -> void* __asm__("_realloc");
#endif

namespace bench {

// --- [MODELS] --------------------------------------------------------------------------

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

// --- [RECORDING] -----------------------------------------------------------------------

class Allocation_event final {
public:
    Allocation_event() noexcept;
    Allocation_event(Allocation_event&&) = delete;
    auto operator=(Allocation_event&&) -> Allocation_event& = delete;
    ~Allocation_event();

    explicit operator bool() const noexcept { return admitted_; }

    auto moved(std::size_t taken, std::size_t released, const std::array<const void*, bench_stack_depth>& stack) const noexcept -> void;

private:
    bool admitted_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef BENCH_COUNTING_VARIABLE
#if defined(__APPLE__) || defined(__linux__)
[[gnu::visibility("hidden")]] inline constinit std::atomic<std::uintptr_t> interposer_anchor{};

auto interposer_binds(auto image_of, auto first, auto... rest) noexcept -> bool {
    const auto anchor = interposer_anchor.load(std::memory_order_acquire);
    const auto interposer = anchor == 0U ? Image{} : image_of(anchor);
    const auto bound = [interposer](auto function) noexcept {
#ifdef __APPLE__
        return interposer.holds(std::bit_cast<std::uintptr_t>(ptrauth_strip(function, ptrauth_key_function_pointer)));
#else
        return interposer.holds(std::bit_cast<std::uintptr_t>(function));
#endif
    };
    return bound(first) && (bound(rest) && ...);
}
#endif

auto trace_hooked() noexcept -> bool;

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
