#pragma once

#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>

#include "bench/ledger.h"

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

auto trace_hooked() noexcept -> bool;

auto start_trace() noexcept -> void;

auto stop_trace() noexcept -> void;

auto traced_events() noexcept -> bench_reading;

}
