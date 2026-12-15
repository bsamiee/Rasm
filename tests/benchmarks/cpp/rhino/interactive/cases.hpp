#pragma once

#include <benchmark/state.h>

#include <cstdint>

namespace rasm::bench::interactive {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Program : std::uint8_t { arithmetic, trig_placed };

enum class Motion : std::uint8_t { settled, animating };

enum class Projection : std::uint8_t { perspective, parallel };

struct Pick_query {
    Projection projection;
    ON_PickType kind;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::uint32_t interactive_seed = 0xD15E'2026U;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto display_list_define(benchmark::State& state) -> void;

auto display_list_values_set(benchmark::State& state, Program program) -> void;

auto display_list_bounds_read(benchmark::State& state, Motion motion) -> void;

auto display_list_draw(benchmark::State& state) -> void;

auto pick(benchmark::State& state, Pick_query query) -> void;

auto gumball_frame_read(benchmark::State& state) -> void;

auto pointer_move(benchmark::State& state) -> void;

auto apply_move(benchmark::State& state) -> void;

auto edge_slider_track(benchmark::State& state, bool absolute) -> void;

}
