#pragma once

#include <benchmark/state.h>

#include <array>
#include <concepts>
#include <cstdint>
#include <expected>
#include <ranges>
#include <string>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "rhino/values/errors.h"

namespace bench::modeling {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::uint32_t deformation_seed = 0x517CC1B7U;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Cage_axis : std::uint8_t { r, s, t };

// --- [FIXTURES] ------------------------------------------------------------------------

inline auto lattice_indices(std::array<int, 3> shape) {
    const auto [outer, middle, inner] = shape;
    return std::views::indices(outer * middle * inner) | std::views::transform([middle, inner](int index) { return std::array{index / (middle * inner), index / inner % middle, index % inner}; });
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto measure_deformation(benchmark::State& state, std::invocable auto apply, std::invocable auto... refill) -> std::expected<void, std::string> {
    auto refused = rhino_status_done;
    const auto status = measure(
        state,
        [&] {
            const auto current = apply();
            refused = refused == rhino_status_done ? current : refused;
            return refused;
        },
        refill...);
    verify_oracle(state, rhino_status_done, status);
    return state.skipped() ? std::unexpected{std::string{"Rhino refused the measured deformation"}} : std::expected<void, std::string>{};
}

auto cage_refine(benchmark::State& state, Cage_axis axis) -> void;

auto morph_apply(benchmark::State& state) -> void;

}
