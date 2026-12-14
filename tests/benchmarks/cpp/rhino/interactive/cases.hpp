#pragma once

#include <benchmark/state.h>

#include <cstdint>
#include <utility>

#include "rhino/interactive/hosts.h"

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

auto evaluate(benchmark::State& state, Program program) -> void;

auto prepare(benchmark::State& state, Motion motion) -> void;

auto validate_list_rows(benchmark::State& state) -> void;

auto set_list_values(benchmark::State& state) -> void;

auto host_cycle(benchmark::State& state, rasm_rhino_host_kind kind) -> void;

auto release(benchmark::State& state) -> void;

auto lifecycle(benchmark::State& state) -> void;

auto gumball(benchmark::State& state) -> void;

auto guide(benchmark::State& state) -> void;

auto pick(benchmark::State& state, std::pair<Projection, ON_PickType> query) -> void;

auto draw(benchmark::State& state) -> void;

}
