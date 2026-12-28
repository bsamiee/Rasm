#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <simd/common.h>
#include <simd/geometry.h>
#include <simd/vector_types.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/program.h"
#include "graphics/imaging/masks/selection.h"
}

namespace imaging {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array weights{1.0F, 0.896484375F, 0.103515625F, 0.0F, 0.103515625F, 0.896484375F};
constexpr Imaging_selective_grade untouched{
    .tint = {},
    .turn = 0,
    .chroma = 1,
    .density = 0,
    .stops = 0,
    .space = imaging_hue_space_hexagonal,
    .shown = imaging_selective_view_graded,
    .terms = 0,
    .light = {.rgb = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F}},
    .style = {.saturation_scale = 1, .style = grading_style_code_video, .encoding = {}}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto stepped(const Image& image, std::string function, const auto& record, std::span<const std::byte> trailing, std::span<const std::array<float, 4>> colors, float kept = 0) {
    constexpr auto unit = sizeof(Imaging_color_step);
    const auto body = std::as_bytes(std::span{&record, 1UZ});
    const auto padding = std::views::repeat(std::byte{}, (unit - body.size() % unit) % unit);
    const Imaging_color_step header{.stride = static_cast<std::uint32_t>(unit + body.size() + padding.size() + trailing.size()), .code = {}, .space = {}, .kept = kept};
    const auto bytes = std::views::concat(std::as_bytes(std::span{&header, 1UZ}), body, padding, trailing) | std::ranges::to<std::vector>();
    return image.color_program(std::vector{std::move(function)}, checked(image.gpu.upload(bytes)), colors);
}

constexpr auto hue_term(Selection_measure measure, float low, float high, float softness) -> Instruction<Selection_term> {
    return {
        .parameters = {
            .key = {.picture = {}, .measure = measure, .answer = selection_answer_window, .low = low, .high = high, .softness = softness, .axis = {}},
            .join = selection_join_start,
            .from = 0,
            .earlier = 0,
            .share = 1,
            .inverted = 0,
            .place = selection_place_canvas
        }
    };
}

auto selective(const Image& image, Imaging_selective_grade grade, const Instruction<Selection_term>& term, std::span<const std::array<float, 4>> colors) {
    grade.terms = 1;
    return stepped(image, "imaging_selective_grade", grade, std::as_bytes(std::span{&term, 1UZ}), colors);
}

auto carried(const Image& image, std::span<const Imaging_color_move> moves, std::span<const std::array<float, 4>> colors) {
    return stepped(image, "imaging_color_moves", Imaging_color_moves{.count = static_cast<std::uint32_t>(moves.size()), .share = 1}, std::as_bytes(moves), colors);
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A selection shown as a matte keeps hues inside its window, fades through its softness by smootherstep, and wraps around the hue circle", "[gpu][color]") {
    auto matte = untouched;
    matte.shown = imaging_selective_view_matte;
    with_image(hue_wheel.size(), 1, [&](const Image& image) {
        image.each_pixel(selective(image, matte, hue_term(selection_measure_hue, -0.25F, 0.25F, 1.0F / 6), hue_wheel), [](NSUInteger x, NSUInteger, const auto& pixel) static {
            const float weight = weights[x];
            CAPTURE(x, hue_wheel[x]);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{weight, weight, weight, 1.0F}, test::Tolerance{1e-6}));
        });
    });
}

TEST_CASE("A selective grade fades the rest to gray when isolated and otherwise turns hue at constant luminance", "[gpu][color]") {
    const auto isolated = GENERATE(false, true);
    auto grade = untouched;
    grade.turn = 1.0F / 3;
    grade.chroma = 0.5F;
    grade.stops = 1;
    grade.shown = isolated ? imaging_selective_view_isolated : imaging_selective_view_graded;
    with_image(hue_wheel.size(), 1, [&](const Image& image) {
        image.each_pixel(selective(image, grade, hue_term(selection_measure_hue, -0.25F, 0.25F, 1.0F / 6), hue_wheel), [&](NSUInteger x, NSUInteger, const auto& pixel) {
            constexpr simd_float3 luma{untouched.light.rgb.x, untouched.light.rgb.y, untouched.light.rgb.z};
            const auto [red, green, blue, alpha] = hue_wheel[x];
            const simd_float3 rgb{red, green, blue};
            const simd_float3 gray = simd_dot(luma, rgb);
            const auto turned = rgb.zxy - simd_dot(luma, rgb.zxy);
            const auto scale = grade.chroma * simd_norm_one(rgb - gray) / simd_norm_one(turned);
            const auto graded = 2 * (gray + scale * turned);
            const simd_float3 weight = weights[x];
            const auto expected = isolated ? simd_mix(gray, rgb, weight) : simd_mix(rgb, graded, weight);
            CAPTURE(isolated, hue_wheel[x], weights[x]);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{expected.x, expected.y, expected.z, alpha}, test::Tolerance{5e-6, 5e-6}));
        });
    });
}

TEST_CASE("A step mixes in light with the share of the color it keeps", "[gpu][color]") {
    constexpr auto colors = std::to_array<std::array<float, 4>>({{0.25F, 0.5F, 1, 1}});
    constexpr Imaging_exposure exposure{.stops = {.x = 1, .y = 0, .z = -1}};
    with_image(colors.size(), 1, [&](const Image& image) {
        CHECK_THAT(stepped(image, "imaging_exposure", exposure, {}, colors)[0], Catch::Matchers::RangeEquals(std::array{0.5F, 0.5F, 0.5F, 1.0F}, test::Tolerance{1e-6}));
        CHECK_THAT(stepped(image, "imaging_exposure", exposure, {}, colors, 0.25F)[0], Catch::Matchers::RangeEquals(std::array{0.4375F, 0.5F, 0.625F, 1.0F}, test::Tolerance{1e-6}));
    });
}

TEST_CASE("Dye added to a picked red darkens it, dye taken away leaves its light white, and the orange beside it and grays stay", "[gpu][color]") {
    constexpr auto colors = std::to_array<std::array<float, 4>>({{0.6F, 0.08F, 0.06F, 1}, {0.75F, 0.28F, 0.05F, 1}, {0.4F, 0.4F, 0.4F, 1}});
    const auto around_red = hue_term(selection_measure_perceived_hue, 0.04F, 0.1F, 0.01F);
    const auto dyed = [&](float density) {
        auto grade = untouched;
        grade.density = density;
        return with_image(colors.size(), 1, [&](const Image& image) { return selective(image, grade, around_red, colors); });
    };
    const auto deeper = dyed(1);
    const auto bare = dyed(-1);
    CHECK(deeper[0][0] < colors[0][0]);
    CHECK(deeper[0][1] < colors[0][1]);
    CHECK_THAT(bare[0], Catch::Matchers::RangeEquals(std::array{0.6F, 0.6F, 0.6F, 1.0F}, test::Tolerance{1e-3}));
    CHECK(deeper[1] == colors[1]);
    CHECK(deeper[2] == colors[2]);
}

TEST_CASE("A color carried far lands on its goal, passes no color it meets, and leaves what lies beyond its reach", "[gpu][color]") {
    constexpr auto gray = [](float lightness) static { return std::array{lightness * lightness * lightness, lightness * lightness * lightness, lightness * lightness * lightness, 1.0F}; };
    constexpr packed_float3 reach{.x = 0.15F, .y = 0.15F, .z = 0.15F};
    constexpr Imaging_color_move lifted{.from = {.x = 0.3F, .y = 0, .z = 0}, .to = {.x = 0.6F, .y = 0, .z = 0}, .reach = reach};
    constexpr Imaging_color_move held{.from = {.x = 0.5F, .y = 0, .z = 0}, .to = {.x = 0.5F, .y = 0, .z = 0}, .reach = {.x = 0.05F, .y = 0.05F, .z = 0.05F}};
    constexpr std::array colors{gray(0.3F), gray(0.4F), gray(0.5F), gray(0.8F)};
    with_image(colors.size(), 1, [&](const Image& image) {
        const auto alone = carried(image, std::array{lifted}, colors);
        CHECK_THAT(alone[0], Catch::Matchers::RangeEquals(gray(0.6F), test::Tolerance{1e-5}));
        CHECK(alone[0][0] < alone[1][0]);
        CHECK(alone[1][0] < alone[2][0]);
        CHECK(alone[3] == colors[3]);
        const auto beside = carried(image, std::array{lifted, held}, colors);
        CHECK_THAT(beside[2], Catch::Matchers::RangeEquals(colors[2], test::Tolerance{1e-5}));
        CHECK(beside[0][0] < beside[1][0]);
        CHECK(beside[1][0] < beside[2][0]);
    });
}

}
}
