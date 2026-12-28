#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <vector>

#include "graphics/shading/dispatch.hpp"

extern "C" {
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/light/sources.h"
}

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [TYPES] ---------------------------------------------------------------------------

struct Rig {
    std::array<metal_light, 2> lamps;
    lamp_source sodium;
};

struct Half_plane {
    float side;
    float edge;
};

struct Hidden {
    std::array<Half_plane, 2> passing;
    double left;
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr float sun = 0.1F;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lit(float daylight, float sodium) -> Rig {
    const auto lamp = [](float level, std::uint32_t emitter) {
        return metal_light{.shape = metal_light_shape_distant, .center = {.x = 0, .y = 0, .z = 1}, .angular_radius = sun, .radiance = {.x = level, .y = level, .z = level}, .emitter = emitter};
    };
    lamp_emitter emitter{.spectrum = lamp_spectrum_sampled, .temperature = 0, .sampled = {.shortest = 0.582F, .interval = 0.001F, .values = {}}};
    emitter.sampled.values[7] = 1;
    return {.lamps = {lamp(daylight, 0), lamp(sodium, 1)}, .sodium = {.emitter = emitter, .rendering = shading_lamp_rendering(emitter)}};
}

auto placed(Half_plane passing, float distance) -> light_mask {
    return {.center = {.x = passing.edge * sun * distance, .y = 0, .z = distance}, .across = {.x = passing.side, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}};
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "A brightener glows under daylight and stays dark under sodium of the same strength", "[gpu][shading][lamps]") {
    constexpr std::uint32_t count = 2;
    constexpr fluorescence brightener{.color = {.x = 0.3F, .y = 0.4F, .z = 1}, .yield = 1, .center = 0.375F, .width = 0.02F};
    const auto seen = [&](const Rig& rig) { return probe<std::array<float, 4>>("excited_probe", 1, std::array{rig}, std::array{brightener}, std::array{count}).front(); };
    const auto daylight = seen(lit(1, 0));
    const auto sodium = seen(lit(0, 1));
    CHECK_THAT(double(sodium[3]), WithinRel(double(daylight[3]), 1e-5));
    CHECK(daylight[2] > 0.01F * daylight[3]);
    CHECK(sodium[2] == 0);
}

TEST_CASE_METHOD(shading::Probes, "Masks at two distances before the sun hide each part of it once", "[gpu][shading][lamps]") {
    constexpr std::size_t side = 128;
    constexpr std::uint32_t draws = 1024;
    constexpr std::array cases{
        Hidden{.passing = {{{.side = 1, .edge = 0}, {.side = 1, .edge = 0}}}, .left = 0.5},
        Hidden{.passing = {{{.side = 1, .edge = 0}, {.side = -1, .edge = 0}}}, .left = 0},
        Hidden{.passing = {{{.side = 1, .edge = -0.5F}, {.side = -1, .edge = 0.5F}}}, .left = 0.6090},
        Hidden{.passing = {{{.side = 1, .edge = -2}, {.side = 1, .edge = -2}}}, .left = 1},
    };
    const auto picture = std::views::indices(side * side) | std::views::transform([](std::size_t texel) static {
        const float passed = texel % side < side / 2 ? 0 : 1;
        return std::array{passed, passed, passed, 1.0F};
    }) | std::ranges::to<std::vector>();
    const auto masks = cases | std::views::transform([](const Hidden& held) static { return std::array{placed(held.passing[0], 1), placed(held.passing[1], 3)}; }) | std::ranges::to<std::vector>();
    const metal_light lamp{.shape = metal_light_shape_distant, .center = {.x = 0, .y = 0, .z = 1}, .angular_radius = sun, .mask_count = 2, .radiance = {.x = 1, .y = 1, .z = 1}};
    const auto seen = texture_probe<std::array<float, 2>>("masked_probe", cases.size(), MTLSizeMake(side, side, 1), picture, std::array{lamp}, masks, std::array{draws});
    std::ranges::for_each(std::views::zip(cases, seen), [](const auto& row) static {
        const auto& [hidden, shares] = row;
        CAPTURE(hidden.left);
        CHECK_THAT(double(shares[0]), WithinAbs(hidden.left, 0.03));
        CHECK_THAT(double(shares[1]), WithinAbs(hidden.left, 0.03));
    });
}

}
