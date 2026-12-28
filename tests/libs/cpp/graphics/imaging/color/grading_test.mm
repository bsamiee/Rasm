#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <simd/common.h>
#include <simd/geometry.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "graphics/imaging/masks/chains.hpp"
#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/channels.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/program.h"
#include "graphics/imaging/masks/selection.h"
}

namespace imaging {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr Imaging_selective_grade untouched{
    .chroma = 1, .space = imaging_hue_space_hexagonal, .light = {.rgb = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F}}, .style = {.saturation_scale = 1, .style = grading_style_code_video}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto step(const auto& record, std::span<const std::byte> trailing = {}, float kept = 0) -> std::vector<std::byte> {
    constexpr auto unit = sizeof(imaging_color_step);
    const auto body = std::as_bytes(std::span{&record, 1UZ});
    const auto padding = std::views::repeat(std::byte{}, (unit - body.size() % unit) % unit);
    const imaging_color_step header{.stride = static_cast<std::uint32_t>(unit + body.size() + padding.size() + trailing.size()), .kept = kept};
    return std::views::concat(std::as_bytes(std::span{&header, 1UZ}), body, padding, trailing) | std::ranges::to<std::vector>();
}

auto worked(const Image& image, std::string function, std::span<const std::byte> steps, std::span<const std::array<float, 4>> colors) {
    return image.color_program(std::vector{std::move(function)}, checked(image.gpu.upload(steps)), colors);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Each step of a program reads its own record and leaves the share of the color it keeps", "[gpu][color]") {
    constexpr auto input = std::to_array<std::array<float, 4>>({{0.125F, 0.25F, 0.5F, 0.5F}});
    with_image(input.size(), 1, [&](const Image& image) {
        const auto second = image.solid({0.625F, 0.75F, 0.875F, 1.0F});
        const auto routed = step(Channels_parameters{
            .source = std::bit_cast<metal_table_texture>(second.gpuResourceID),
            .red = channel_source_code_source_green,
            .green = channel_source_code_input_red,
            .blue = channel_source_code_input_blue,
            .alpha = channel_source_code_source_alpha
        });
        const auto exposed = step(Imaging_exposure{.stops = {.x = 1, .y = 0, .z = -1}}, {}, 0.25F);
        const auto steps = std::views::concat(routed, exposed) | std::ranges::to<std::vector>();
        const auto actual = image.color_program(std::vector<std::string>{"imaging_channels", "imaging_exposure"}, checked(image.gpu.upload(steps)), input, {second});
        CHECK_THAT(actual.front(), Catch::Matchers::RangeEquals(std::array{1.3125F, 0.125F, 0.3125F, 1.0F}, test::Tolerance{1e-6}));
    });
}

TEST_CASE("A selective grade turns the hues it picks at constant luminance, and shows its selection alone or beside a gray rest", "[gpu][color]") {
    constexpr std::array weights{1.0F, 0.896484375F, 0.103515625F, 0.0F, 0.103515625F, 0.896484375F};
    auto grade = untouched;
    grade.turn = 1.0F / 3;
    grade.chroma = 0.5F;
    grade.stops = 1;
    grade.fields = 1U;
    grade.shown = GENERATE(imaging_selective_view_graded, imaging_selective_view_isolated, imaging_selective_view_matte);
    const auto picked = chained(picture_field(nil), window_key(1U, imaging_measure_hue, -0.25F, 0.25F, 1.0F / 6));
    with_image(hue_wheel.size(), 1, [&](const Image& image) {
        image.each_pixel(worked(image, "imaging_selective_grade", step(grade, picked), hue_wheel), [&](NSUInteger x, NSUInteger, const auto& pixel) {
            constexpr simd_float3 luma{untouched.light.rgb.x, untouched.light.rgb.y, untouched.light.rgb.z};
            const auto [red, green, blue, alpha] = hue_wheel[x];
            const simd_float3 rgb{red, green, blue};
            const simd_float3 gray = simd_dot(luma, rgb);
            const auto turned = rgb.zxy - simd_dot(luma, rgb.zxy);
            const auto graded = 2 * (gray + grade.chroma * simd_norm_one(rgb - gray) / simd_norm_one(turned) * turned);
            const simd_float3 weight = weights[x];
            const auto expected = grade.shown == imaging_selective_view_matte ? weight : grade.shown == imaging_selective_view_graded ? simd_mix(rgb, graded, weight) : simd_mix(gray, rgb, weight);
            CAPTURE(grade.shown, hue_wheel[x], weights[x]);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{expected.x, expected.y, expected.z, alpha}, test::Tolerance{5e-6, 5e-6}));
        });
    });
}

TEST_CASE("Dye added to a red darkens it, dye taken away leaves its light white, and a gray holds none", "[gpu][color]") {
    constexpr auto colors = std::to_array<std::array<float, 4>>({{0.6F, 0.08F, 0.06F, 1}, {0.4F, 0.4F, 0.4F, 1}});
    constexpr auto bleached = std::to_array<std::array<float, 4>>({{0.6F, 0.6F, 0.6F, 1}, {0.4F, 0.4F, 0.4F, 1}});
    with_image(colors.size(), 1, [&](const Image& image) {
        const auto dyed = [&](float density) {
            auto grade = untouched;
            grade.density = density;
            return worked(image, "imaging_selective_grade", step(grade), colors);
        };
        const auto deeper = dyed(1);
        CHECK(deeper[0][0] < colors[0][0]);
        CHECK(deeper[0][1] < colors[0][1]);
        CHECK_THAT(deeper[1], Catch::Matchers::RangeEquals(colors[1], test::Tolerance{1e-4}));
        CHECK_THAT(dyed(-1) | std::views::join, Catch::Matchers::RangeEquals(bleached | std::views::join, test::Tolerance{1e-4}));
    });
}

TEST_CASE("A color carried far lands on its goal, passes no color it meets, and leaves what is held or lies beyond its reach", "[gpu][color]") {
    constexpr auto gray = [](float lightness) static { return std::array{lightness * lightness * lightness, lightness * lightness * lightness, lightness * lightness * lightness, 1.0F}; };
    constexpr std::array colors{gray(0.3F), gray(0.4F), gray(0.5F), gray(0.8F)};
    constexpr std::array moves{
        Imaging_color_move{.from = {.x = 0.3F, .y = 0, .z = 0}, .to = {.x = 0.6F, .y = 0, .z = 0}, .reach = {.x = 0.15F, .y = 0.15F, .z = 0.15F}},
        Imaging_color_move{.from = {.x = 0.5F, .y = 0, .z = 0}, .to = {.x = 0.5F, .y = 0, .z = 0}, .reach = {.x = 0.05F, .y = 0.05F, .z = 0.05F}}
    };
    const auto held = GENERATE(false, true);
    CAPTURE(held);
    with_image(colors.size(), 1, [&](const Image& image) {
        const auto stated = std::span{moves}.first(held ? 2UZ : 1UZ);
        const auto carried = worked(image, "imaging_color_moves", step(Imaging_color_moves{.count = static_cast<std::uint32_t>(stated.size()), .share = 1}, std::as_bytes(stated)), colors);
        CHECK(std::ranges::adjacent_find(carried, std::ranges::greater_equal{}, [](const auto& color) static { return color[0]; }) == carried.end());
        CHECK_THAT(carried[held ? 2UZ : 0UZ], Catch::Matchers::RangeEquals(held ? colors[2] : gray(0.6F), test::Tolerance{1e-5}));
        CHECK(carried[3] == colors[3]);
    });
}

}
