#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <utility>

#include "metal/runner.hxx"

namespace bench::imaging {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::array frames{Extent{.width = 3840U, .height = 2160U}, Extent{.width = 7680U, .height = 4320U}};
inline constexpr auto frame = std::span{frames}.first(1U);
inline constexpr auto delivery = std::span{frames}.last(1U);

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto evenly(Texel paint) {
    return [paint](std::uint32_t, std::uint32_t) { return paint; };
}

constexpr auto evenly(float light) { return evenly(gray(light)); }

constexpr auto unchanged(Texel paint, float tolerance = 0.02F) {
    return [=](std::span<const Texel> texels) {
        return std::ranges::all_of(texels, [&](const Texel& texel) {
            return std::ranges::equal(texel.lanes, paint.lanes, [&](_Float16 found, _Float16 stated) { return std::abs(float{found} - float{stated}) <= tolerance * float{stated}; });
        });
    };
}

template <typename Role, std::same_as<Given>... Inputs>
auto preserved(Plan plan, Role source, Role target, Texel paint, float tolerance = 0.02F, Inputs... inputs) -> Work {
    return {.plan = std::move(plan), .given = {Given{.role = source, .content = evenly(paint)}, std::move(inputs)...}, .wanted = target, .expected = unchanged(paint, tolerance)};
}

inline auto shaded(std::uint32_t x, std::uint32_t y) -> Texel {
    const auto wave = [](std::uint32_t at, float period) static { return 0.5F + (0.5F * std::sin(static_cast<float>(at) / period)); };
    return Texel::of(wave(x, 97.0F), wave(y, 71.0F), wave(x + y, 131.0F));
}

inline auto varied(std::span<const Texel> texels) -> bool {
    const auto pixels = texels | std::views::transform(&Texel::lanes);
    return std::ranges::all_of(pixels | std::views::join, [](_Float16 lane) static { return std::isfinite(float{lane}); })
           && std::ranges::adjacent_find(pixels, std::ranges::not_equal_to{}) != pixels.end();
}

template <typename Role, std::same_as<Given>... Inputs>
auto redrawn(Extent extent, Plan plan, Role source, Role target, Inputs... inputs) -> Work {
    return {.plan = std::move(plan), .given = {Given{.role = source, .content = shaded}, std::move(inputs)...}, .wanted = target, .expected = [width = extent.width](std::span<const Texel> texels) {
                const auto kept = [&](std::size_t at) { return texels[at].lanes == shaded(static_cast<std::uint32_t>(at % width), static_cast<std::uint32_t>(at / width)).lanes; };
                return varied(texels) && 2 * std::ranges::count_if(std::views::indices(texels.size()), kept) < std::ssize(texels);
            }};
}

inline auto mean_of(std::span<const Texel> texels) -> double {
    return std::ranges::fold_left(texels | std::views::transform([](const Texel& texel) static { return static_cast<double>(texel.lanes[1]); }), 0.0, std::plus{}) / static_cast<double>(texels.size());
}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_analysis() -> void;

auto register_camera() -> void;

auto register_composition() -> void;

auto register_film() -> void;

auto register_filters() -> void;

auto register_painting() -> void;

auto register_patterns() -> void;

auto register_print() -> void;

auto register_video() -> void;

auto register_warping() -> void;

}
