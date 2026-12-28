#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <initializer_list>
#include <numbers>
#include <string_view>
#include <vector>

#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/analysis/lighting.h"
#include "graphics/imaging/analysis/measurement.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr imaging_lighting settings{
    .light = {.rgb = {0.2126F, 0.7152F, 0.0722F}},
    .to_xyz = {.c0 = {0.4124F, 0.2126F, 0.0193F}, .c1 = {0.3576F, 0.7152F, 0.1192F}, .c2 = {0.1805F, 0.0722F, 0.9505F}},
    .likeness = 0.06F,
    .height = 0.7F
};

auto degrees_between(packed_float3 found, simd_float3 expected) -> float {
    const auto cosine = simd_dot(simd_make_float3(found.x, found.y, found.z), expected) / simd_length(expected);
    return std::acos(std::clamp(cosine, -1.0F, 1.0F)) * 180.0F / std::numbers::pi_v<float>;
}

auto read(const test::metal::Operation_stage& stage, const imaging_lighting& lighting, bool shaped, std::initializer_list<test::metal::Supplied> supplied) -> imaging_light {
    const auto readings = stage.picture(imaging_lighting_plan, lighting, imaging_light_role_readings, supplied, {.width = measured_columns, .height = imaging_light_row_count});
    const auto facings = shaped ? stage.picture(imaging_lighting_plan, lighting, imaging_light_role_facings, supplied, {.width = imaging_light_facing_side, .height = imaging_light_facing_side})
                                : std::vector<std::array<float, 4>>{};
    imaging_light light{};
    imaging_light_read(&lighting, readings.front().data(), shaped ? facings.front().data() : nullptr, &light);
    return light;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A ball in view of a turned camera tells the way, the color and the surroundings of its light", "[gpu][analysis]") {
    constexpr std::uint32_t side = 64U;
    const auto way = GENERATE(simd_make_float3(0.6F, 0.5F, 0.7F), simd_make_float3(-0.8F, 0.3F, 0.4F), simd_make_float3(0.1F, -0.9F, 0.5F));
    const simd_float3 toward = way / simd_length(way);
    const auto lamp = simd_make_float3(0.8F, 0.5F, 0.3F);
    const auto surround = simd_make_float3(0.05F, 0.08F, 0.12F);
    const auto normal = [](std::uint32_t x, std::uint32_t y) {
        const auto along = [](std::uint32_t cell) static { return (static_cast<float>(cell) + 0.5F - 0.5F * static_cast<float>(side)) / (0.45F * static_cast<float>(side)); };
        const auto right = along(x);
        const auto up = -along(y);
        return simd_make_float3(right, up, std::sqrt(std::max(1.0F - right * right - up * up, 0.0F)));
    };
    const auto in_world = [](simd_float3 seen) static { return simd_make_float3(seen.z, seen.x, seen.y); };
    auto lighting = settings;
    lighting.view.camera.view_to_world = {.rows = {{0.0F, 1.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 0.0F, 1.0F}}};
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto scene = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto facing = normal(x, y);
            const simd_float3 shown = std::max(simd_dot(facing, toward), 0.0F) * lamp + surround;
            return facing.z > 0.0F ? std::array{shown.x, shown.y, shown.z, 1.0F} : std::array<float, 4>{};
        });
        const auto normals = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto facing = in_world(normal(x, y));
            return std::array{facing.x, facing.y, facing.z, 0.0F};
        });
        const auto light = read(stage, lighting, true, {{.role = imaging_light_role_scene, .object = scene}, {.role = imaging_light_role_normals, .object = normals}});
        CAPTURE(light.direction.x, light.direction.y, light.direction.z, light.height_spread, light.angular_radius);
        CHECK(light.found == 1U);
        CHECK(degrees_between(light.direction, toward) < 6.0F);
        CHECK(degrees_between(imaging_light_lamp(light, lighting.view.camera, 1.0F).place, in_world(toward)) < 6.0F);
        CHECK_THAT((std::array{light.lamp.x, light.lamp.y, light.lamp.z}), Catch::Matchers::RangeEquals(std::array{lamp.x, lamp.y, lamp.z}, test::Tolerance{.absolute = 0.0, .relative = 0.1}));
        CHECK_THAT((std::array{light.surround.x, light.surround.y, light.surround.z}), Catch::Matchers::RangeEquals(std::array{surround.x, surround.y, surround.z}, test::Tolerance{0.03}));
    }
}

TEST_CASE("An even gray tells its own color and no direction, and a picture without a covered pixel holds no light", "[gpu][analysis]") {
    constexpr auto gray = 0.3F;
    @autoreleasepool {
        const test::metal::Operation_stage stage{48U, 32U};
        const auto told = [&](std::array<float, 4> pixel) {
            return read(stage, settings, false, {{.role = imaging_light_role_scene, .object = stage.plane([pixel](std::uint32_t, std::uint32_t) { return pixel; })}});
        };
        const auto blank = told({});
        CHECK(blank.found == 0U);
        CHECK_THAT(blank.turn_spread, Catch::Matchers::WithinAbs(std::numbers::pi, 1e-5));
        const auto light = told({gray, gray, gray, 1.0F});
        CHECK(light.found == 1U);
        CHECK(light.turn_spread > 2.5F);
        CHECK_THAT(light.temperature, Catch::Matchers::WithinAbs(6504.0, 60.0));
        CHECK_THAT(light.tint, Catch::Matchers::WithinAbs(0.0032, 0.0005));
        CHECK_THAT(light.exposure, Catch::Matchers::WithinAbs(std::log2(0.18 / 0.3), 1e-2));
        CHECK_THAT((std::array{light.mean, light.ratio, light.backlight, light.split}), Catch::Matchers::RangeEquals(std::array{gray, 0.0F, 0.0F, 0.0F}, test::Tolerance{1e-3}));
    }
}

TEST_CASE("Light that rises to one side comes from there, in a part of a picture as in the whole, at the detail of the part", "[gpu][analysis]") {
    constexpr std::uint32_t height = 40U;
    const auto half = GENERATE(96U, 300U);
    const auto right = GENERATE(false, true);
    CAPTURE(half, right);
    auto lighting = settings;
    lighting.region = {.left = static_cast<std::int32_t>(right ? half : 0U), .top = 4, .right = static_cast<std::int32_t>(right ? 2U * half : half), .bottom = 36};
    @autoreleasepool {
        const test::metal::Operation_stage stage{2U * half, height};
        const auto scene = stage.plane([&](std::uint32_t x, std::uint32_t) {
            const auto level = 0.2F + 0.6F * (static_cast<float>(x < half ? x : 2U * half - 1U - x) + 0.5F) / static_cast<float>(half);
            return std::array{level, level, level, 1.0F};
        });
        const auto light = read(stage, lighting, false, {{.role = imaging_light_role_scene, .object = scene}});
        CAPTURE(light.direction.x, light.direction.y, light.turn_spread);
        CHECK((right ? -light.direction.x : light.direction.x) > 0.7F);
        CHECK(std::abs(light.direction.y) < 0.05F);
        CHECK(light.turn_spread < 0.5F);
        CHECK_THAT(light.mean, Catch::Matchers::WithinAbs(0.5, 1e-2));
        CHECK_THAT(light.split, Catch::Matchers::WithinAbs(0.3 * std::log2(0.77 / 0.23) / std::log2(6.0), 0.01));
    }
}

TEST_CASE("What surrounds the middle and outshines it is a backlight and the rim", "[gpu][analysis]") {
    constexpr std::uint32_t side = 64U;
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto scene = stage.plane([](std::uint32_t x, std::uint32_t y) static {
            const auto inner = [](std::uint32_t at) static { return at >= side / 4U && at < side - side / 4U; };
            const auto level = inner(x) && inner(y) ? 0.1F : 0.8F;
            return std::array{level, level, 0.5F * level, 1.0F};
        });
        const auto light = read(stage, settings, false, {{.role = imaging_light_role_scene, .object = scene}});
        CHECK_THAT(light.backlight, Catch::Matchers::WithinAbs(3.0, 0.02));
        CHECK_THAT((std::array{light.rim.x, light.rim.y, light.rim.z}), Catch::Matchers::RangeEquals(std::array{0.8F, 0.8F, 0.4F}, test::Tolerance{1e-3}));
    }
}

TEST_CASE("A part past the edge of its picture and facings without a shape are refused by the name of their control", "[analysis]") {
    const auto [region, wanted, control] = GENERATE(table<Sample_region, imaging_light_role, std::string_view>(
        {{Sample_region{.left = 2, .top = 0, .right = 9, .bottom = 8}, imaging_light_role_readings, "region.right"}, {Sample_region{}, imaging_light_role_facings, "facings"}}));
    const scheduling_request request{.width = 8U, .height = 8U, .held = 1ULL << imaging_light_role_scene, .wanted = 1ULL << wanted};
    auto lighting = settings;
    lighting.region = region;
    scheduling_refusal refusal{};
    CHECK(imaging_lighting_plan(&lighting, &request, nullptr, 0U, &refusal) == 0U);
    CHECK(std::string_view{refusal.control} == control);
}

}
