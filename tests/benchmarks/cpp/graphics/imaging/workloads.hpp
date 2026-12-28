#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>

#include "metal/runner.hpp"

namespace bench::imaging {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::array frames{Extent{.width = 3840U, .height = 2160U}, Extent{.width = 7680U, .height = 4320U}};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto evenly(Texel paint) {
    return [paint](std::uint32_t, std::uint32_t) { return paint; };
}

constexpr auto unchanged(Texel paint, float tolerance = 0.02F) {
    return [=](std::span<const Texel> texels) {
        return std::ranges::all_of(texels, [&](const Texel& texel) {
            return std::ranges::equal(texel.lanes, paint.lanes, [&](_Float16 found, _Float16 stated) { return std::abs(float{found} - float{stated}) <= tolerance * float{stated}; });
        });
    };
}

inline auto mean_of(std::span<const Texel> texels) -> double {
    return std::ranges::fold_left(texels | std::views::transform([](const Texel& texel) static { return static_cast<double>(texel.lanes[1]); }), 0.0, std::plus{}) / static_cast<double>(texels.size());
}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_analysis() -> void;

auto register_camera() -> void;

auto register_composition() -> void;

auto register_filters() -> void;

auto register_print() -> void;

auto register_warping() -> void;

}
