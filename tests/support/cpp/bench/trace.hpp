#pragma once

#include <array>
#include <cstddef>
#include <cstdint>

#include "bench/ledger.h"

namespace rasm::bench {

// --- [MODELS] --------------------------------------------------------------------------

struct Image {
    std::uintptr_t begin;
    std::size_t size;

    constexpr auto holds(std::uintptr_t address) const noexcept -> bool { return address - begin < size; }
};

// --- [RECORDING] -----------------------------------------------------------------------

auto moved(std::size_t taken, std::size_t released, const std::array<const void*, rasm_bench_stack_depth>& stack) noexcept -> void;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto trace_hooked() noexcept -> bool;

auto start_trace() noexcept -> void;

auto stop_trace() noexcept -> void;

auto traced_events() noexcept -> rasm_bench_reading;

}
