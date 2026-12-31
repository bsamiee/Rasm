#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <numbers>
#include <ranges>

#include "data/parameters/vectors.h"
#include "graphics/effects/volumes/lit_scene.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/sources.h"
#include "metal/operation.hxx"

namespace effects {

namespace {

using Catch::Matchers::WithinRel;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 8U;
constexpr shading_medium fog{.absorption = {.x = 0.01F, .y = 0.02F, .z = 0.1F}, .scattering = {.x = 0.04F, .y = 0.08F, .z = 0.1F}};

constexpr effect_volume bank{
    .place = {.origin = {.x = -20, .y = -20, .z = -8}},
    .size = {.x = 40, .y = 40, .z = 5},
    .amount = 1,
    .medium = {.code = shading_medium_form_coefficients, .coefficients = fog},
    .tint = {.x = 1, .y = 1, .z = 1}
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto lit_bank(const shading_light& sun, std::uint32_t samples) -> effect_volume_scene {
    return {
        .view =
            {.camera =
                    {.camera =
                            {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}},
                                .lens = {.kind = shading_camera_projection_orthographic, .width = side, .height = side, .size = {2, 2}}},
                        .depth = {.scale = 1, .empty = std::numeric_limits<float>::infinity()}},
                .march = {.samples = samples, .growth = 1},
                .up = {.x = 0, .y = 1, .z = 0},
                .froxels = {.growth = 1},
                .slices = 1,
                .pixels = 1,
                .shadow_samples = 1,
                .shadow_growth = 1,
                .cells = 8},
        .volume_count = 1U,
        .volumes = &bank,
        .lamps = &sun,
        .lamp_count = 1U
    };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A lit bank of fog attenuates and scatters by its closed form up to the surface behind it", "[native][gpu][volumes]") {
    const auto surface = GENERATE(4.0F, 6.5F, 40.0F);
    const auto samples = GENERATE(1U, 24U);
    CAPTURE(surface, samples);
    test::metal::with_stage(side, side, [&](const test::metal::Operation_stage& stage) {
        constexpr auto radius = std::numeric_limits<float>::epsilon();
        const auto radiance = static_cast<float>(2 / (std::numbers::pi * std::pow(std::sin(double{radius}), 2.0)));
        const shading_light sun{.shape = shading_light_shape_distant, .center = {.x = 0, .y = 1, .z = 0}, .angular_radius = radius, .radiance = {.x = radiance, .y = radiance, .z = radiance}};
        const auto scene = lit_bank(sun, samples);
        const auto depth = stage.solid({surface, 0, 0, 0});
        const auto seen = [&](effect_volume_role role) { return stage.picture(effect_volume_plan, scene, role, {{.role = effect_volume_role_depth, .object = depth}}); };
        const auto light = seen(effect_volume_role_light);
        const auto transmission = seen(effect_volume_role_transmission);
        const auto length = std::clamp(double{surface}, 3.0, 8.0) - 3;
        std::ranges::for_each(std::views::indices(light.size() * 3U), [&](std::size_t place) {
            const auto at = place / 3U;
            const auto index = place % 3U;
            const auto row = at / side;
            CAPTURE(at, index);
            const auto channel = [index](const packed_float3& color) { return double{std::array{color.x, color.y, color.z}[index]}; };
            const auto extinction = channel(fog.absorption) + channel(fog.scattering);
            const auto passed = std::exp(-extinction * length);
            const auto buried = 19 + (2 * (static_cast<double>(row) + 0.5) / side);
            CHECK_THAT(double{transmission[at][index]}, WithinRel(passed, 1e-3));
            CHECK_THAT(double{light[at][index]}, WithinRel(2 / (4 * std::numbers::pi) * channel(fog.scattering) / extinction * (1 - passed) * std::exp(-extinction * buried), 1e-3));
        });
    });
}

}
