#include <array>
#include <cstdint>

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <simd/common.h>
#include <simd/geometry.h>
#include <simd/vector_types.h>

#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/imaging/color/program.h"
#include "graphics/imaging/masks/chains.hxx"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/color/spaces.h"
#include "metal/image.hxx"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Removing chroma from Rec.2020 red preserves its Oklab lightness", "[native][gpu][color]") {
    const auto working = shading_color_gamut_rec2020;
    const auto rgb = shading_transformed(shading_color_gamut_rec709.from_xyz, working.to_xyz.c0);
    const auto gray = shading_oklab_to_rgb({.x = shading_rgb_to_oklab(rgb).x, .y = 0.0F, .z = 0.0F});
    const Instruction<imaging_selective_grade, imaging_color_step> step{
        .header = {.stride = sizeof(step), .code = imaging_color_step_code_selective_grade}, .parameters = {.chroma = 0.0F, .space = imaging_hue_space_perceived, .working = working}
    };
    const auto steps = graphics::scheduling::Record{step}.bytes;
    const imaging_color_work work{.steps = steps.data(), .bytes = steps.size(), .step_count = 1U, .given = shading_color_alpha_straight, .taken = shading_color_alpha_straight};
    test::metal::with_stage(1U, 1U, [&](const test::metal::Operation_stage& stage) {
        const auto pixels = stage.picture(imaging_color_plan, work, imaging_color_role_shown, {{.role = imaging_color_role_picture, .object = stage.solid({1.0F, 0.0F, 0.0F, 1.0F})}});
        CHECK_THAT(pixels.front(), Catch::Matchers::RangeEquals(std::array{gray.x, gray.y, gray.z, 1.0F}, test::Tolerance{.absolute = 5e-6, .relative = 5e-6}));
    });
}

TEST_CASE("A selective grade turns the hues it picks at constant luminance, and shows its selection alone or beside a gray rest", "[native][gpu][color]") {
    constexpr std::array weights{1.0F, 0.896484375F, 0.103515625F, 0.0F, 0.103515625F, 0.896484375F};
    const auto [view, reference] = GENERATE(table<imaging_selective_view, simd_float3 (*)(simd_float3, simd_float3, simd_float3, simd_float3)>(
        {{imaging_selective_view_graded, [](simd_float3 rgb, simd_float3, simd_float3 graded, simd_float3 weight) { return simd_mix(rgb, graded, weight); }},
            {imaging_selective_view_isolated, [](simd_float3 rgb, simd_float3 gray, simd_float3, simd_float3 weight) { return simd_mix(gray, rgb, weight); }},
            {imaging_selective_view_matte, [](simd_float3, simd_float3, simd_float3, simd_float3 weight) { return weight; }}}));
    constexpr simd_float3 luma{0.2126F, 0.7152F, 0.0722F};
    const imaging_selective_grade grade{
        .turn = 1.0F / 3,
        .chroma = 0.5F,
        .stops = 1,
        .space = imaging_hue_space_hexagonal,
        .shown = view,
        .fields = 1U,
        .light = {.rgb = {.x = luma.x, .y = luma.y, .z = luma.z}},
        .working = shading_color_gamut_rec709,
        .style = {.saturation_scale = 1, .style = imaging_grading_style_video}
    };
    const auto picked = chained(picture_field(nil), window_key(1U, imaging_measure_hue, -0.25F, 0.25F, 1.0F / 6));
    const Instruction<imaging_selective_grade, imaging_color_step> step{
        .header = {.stride = static_cast<std::uint32_t>(sizeof(step) + picked.size()), .code = imaging_color_step_code_selective_grade}, .parameters = grade
    };
    const auto steps = graphics::scheduling::Record{step, picked}.bytes;
    const imaging_color_work work{.steps = steps.data(), .bytes = steps.size(), .step_count = 1U, .given = shading_color_alpha_straight, .taken = shading_color_alpha_straight};
    test::metal::with_stage(hue_wheel.size(), 1U, [&](const test::metal::Operation_stage& stage) {
        const auto pixels = stage.picture(imaging_color_plan, work, imaging_color_role_shown, {{.role = imaging_color_role_picture, .object = stage.plane(hue_wheel)}});
        stage.each_pixel(pixels, [&](std::uint32_t x, std::uint32_t, const std::array<float, 4>& pixel) {
            const auto [red, green, blue, alpha] = hue_wheel[x];
            const simd_float3 rgb{red, green, blue};
            const simd_float3 gray = simd_dot(luma, rgb);
            const auto turned = rgb.zxy - simd_dot(luma, rgb.zxy);
            const auto graded = 2 * (gray + grade.chroma * simd_norm_one(rgb - gray) / simd_norm_one(turned) * turned);
            const simd_float3 weight = weights[x];
            const auto expected = reference(rgb, gray, graded, weight);
            CAPTURE(grade.shown, hue_wheel[x], weights[x]);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{expected.x, expected.y, expected.z, alpha}, test::Tolerance{.absolute = 5e-6, .relative = 5e-6}));
        });
    });
}

}
