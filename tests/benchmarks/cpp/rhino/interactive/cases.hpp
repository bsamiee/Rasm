#pragma once

#include <benchmark/state.h>

#include <cstdint>

namespace rasm::bench::interactive {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Program : std::uint8_t {
    arithmetic,
    trig_placed,
};

enum class Motion : std::uint8_t {
    settled,
    animating,
};

enum class Projection : std::uint8_t {
    perspective,
    parallel,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::uint32_t interactive_seed = 0xD15E'2026U;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <Program Kind>
auto evaluate(benchmark::State& state) -> void;

template <Motion Kind>
auto prepare(benchmark::State& state) -> void;

auto validate_list_rows(benchmark::State& state) -> void;

auto set_list_values(benchmark::State& state) -> void;

template <Projection Kind>
auto pick(benchmark::State& state) -> void;

}
