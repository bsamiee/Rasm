#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <simd/common.h>
#include <simd/geometry.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/program.h"
#include "graphics/imaging/masks/chains.hxx"
#include "graphics/imaging/masks/selection.h"
#include "graphics/shading/color/spaces.h"
#include "metal/image.hxx"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr imaging_selective_grade untouched{
    .chroma = 1, .space = imaging_hue_space_hexagonal, .light = {.rgb = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F}}, .style = {.saturation_scale = 1, .style = imaging_grading_style_video}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto step(imaging_color_step_code code, const auto& record, std::span<const std::byte> trailing) -> std::vector<std::byte> {
    constexpr auto unit = sizeof(imaging_color_step);
    const auto body = std::as_bytes(std::span{&record, 1UZ});
    const auto padding = std::views::repeat(std::byte{}, (unit - body.size() % unit) % unit);
    const imaging_color_step header{.stride = static_cast<std::uint32_t>(unit + body.size() + padding.size() + trailing.size()), .code = code};
    return std::views::concat(std::as_bytes(std::span{&header, 1UZ}), body, padding, trailing) | std::ranges::to<std::vector>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A selective grade turns the hues it picks at constant luminance, and shows its selection alone or beside a gray rest", "[native][gpu][color]") {
    constexpr std::array weights{1.0F, 0.896484375F, 0.103515625F, 0.0F, 0.103515625F, 0.896484375F};
    const auto [view, reference] = GENERATE(table<imaging_selective_view, simd_float3 (*)(simd_float3, simd_float3, simd_float3, simd_float3)>(
        {{imaging_selective_view_graded, [](simd_float3 rgb, simd_float3, simd_float3 graded, simd_float3 weight) { return simd_mix(rgb, graded, weight); }},
            {imaging_selective_view_isolated, [](simd_float3 rgb, simd_float3 gray, simd_float3, simd_float3 weight) { return simd_mix(gray, rgb, weight); }},
            {imaging_selective_view_matte, [](simd_float3, simd_float3, simd_float3, simd_float3 weight) { return weight; }}}));
    auto grade = untouched;
    grade.turn = 1.0F / 3;
    grade.chroma = 0.5F;
    grade.stops = 1;
    grade.fields = 1U;
    grade.shown = view;
    const auto picked = chained(picture_field(nil), window_key(1U, imaging_measure_hue, -0.25F, 0.25F, 1.0F / 6));
    const auto steps = step(imaging_color_step_code_selective_grade, grade, picked);
    const imaging_color_work work{.steps = steps.data(), .bytes = steps.size(), .step_count = 1U, .given = shading_color_alpha_straight, .taken = shading_color_alpha_straight};
    @autoreleasepool {
        const test::metal::Operation_stage stage{hue_wheel.size(), 1U};
        const auto wheel = stage.plane([](std::uint32_t x, std::uint32_t) static { return hue_wheel[x]; });
        const auto pixels = stage.picture(imaging_color_plan, work, imaging_color_role_shown, {{.role = imaging_color_role_picture, .object = wheel}});
        REQUIRE(pixels.size() == hue_wheel.size());
        std::ranges::for_each(std::views::indices(pixels.size()), [&](std::size_t x) {
            constexpr simd_float3 luma{untouched.light.rgb.x, untouched.light.rgb.y, untouched.light.rgb.z};
            const auto [red, green, blue, alpha] = hue_wheel[x];
            const simd_float3 rgb{red, green, blue};
            const simd_float3 gray = simd_dot(luma, rgb);
            const auto turned = rgb.zxy - simd_dot(luma, rgb.zxy);
            const auto graded = 2 * (gray + grade.chroma * simd_norm_one(rgb - gray) / simd_norm_one(turned) * turned);
            const simd_float3 weight = weights[x];
            const auto expected = reference(rgb, gray, graded, weight);
            CAPTURE(grade.shown, hue_wheel[x], weights[x]);
            CHECK_THAT(pixels[x], Catch::Matchers::RangeEquals(std::array{expected.x, expected.y, expected.z, alpha}, test::Tolerance{5e-6, 5e-6}));
        });
    }
}

}
