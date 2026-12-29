#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <limits>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/imaging/masks/chains.hxx"
#include "graphics/imaging/masks/selection.h"
#include "metal/image.hxx"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

using test::metal::Operation_stage;
using test::metal::Supplied;

auto matte(const Operation_stage& stage, std::span<const std::byte> chain, std::initializer_list<Supplied> pictures, packed_float2 lengths = {}) -> std::vector<float> {
    return stage.picture(imaging_selection_plan, imaging_selection{.canvas = {.extent = lengths}, .fields = chain.data()}, imaging_selection_role_matte, pictures)
           | std::views::elements<0>
           | std::ranges::to<std::vector>();
}

auto row(const Operation_stage& stage, std::span<const std::array<float, 4>> colors) -> id<MTLTexture> _Nonnull {
    return stage.plane({.width = static_cast<std::uint32_t>(colors.size()), .height = 1U}, [colors](std::uint32_t x, std::uint32_t) { return colors[x]; });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A window on hue covers the primaries inside it and every hue across a full turn", "[gpu][masks]") {
    const auto [low, high, kept] =
        GENERATE(table<float, float, std::array<float, hue_wheel.size()>>({{0.0F, 1.0F, {1, 1, 1, 1, 1, 1}}, {0.25F, 0.75F, {0, 0, 1, 1, 1, 0}}, {0.75F, 1.25F, {1, 1, 0, 0, 0, 1}}}));
    CAPTURE(low, high);
    @autoreleasepool {
        const Operation_stage stage{hue_wheel.size(), 1U};
        const auto wheel = row(stage, hue_wheel);
        const auto key = window_key(1U, imaging_measure_hue, low, high);
        CHECK_THAT(matte(stage, chained(picture_field(wheel), key), {{.role = imaging_selection_role_followed, .object = wheel}}), Catch::Matchers::RangeEquals(kept));
        CHECK_THAT(matte(stage, chained(picture_field(nil), key), {{.role = imaging_selection_role_picture, .object = wheel}}), Catch::Matchers::RangeEquals(kept));
    }
}

TEST_CASE("A hue, a depth and a painted holdout, each a picture of its own size, make one selection", "[gpu][masks]") {
    constexpr std::array skin{0.6F, 0.3F, 0.2F, 1.0F};
    constexpr std::array wall{0.2F, 0.3F, 0.6F, 1.0F};
    constexpr std::array shot{skin, wall, skin, skin, skin, wall};
    constexpr std::array depth{std::array{1.5F, 0.0F, 0.0F, 0.0F}, std::array{9.0F, 0.0F, 0.0F, 0.0F}};
    constexpr std::array rig{std::array{0.75F, 0.0F, 0.0F, 1.0F}, std::array{0.0F, 0.0F, 0.0F, 1.0F}, std::array{0.0F, 0.0F, 0.0F, 1.0F}};
    @autoreleasepool {
        const Operation_stage stage{shot.size(), 1U};
        const auto light = row(stage, shot);
        const auto meters = row(stage, depth);
        const auto holdout = row(stage, rig);
        const auto chain = chained(picture_field(light),
            window_key(1U, imaging_measure_hue, 0.17F, 0.3F),
            picture_field(meters),
            window_key(3U, imaging_measure_distance, 1.0F, 2.0F, 0.0F, shading_color_alpha_opaque),
            field_combination{.operation = field_operation_product, .first = 2U, .second = 4U, .share = 1.0F},
            picture_field(holdout),
            field_combination{.operation = field_operation_over, .first = 5U, .second = 0U, .mask = 6U, .share = 1.0F});
        const auto held = matte(stage,
            chain,
            {{.role = imaging_selection_role_followed, .object = light},
                {.role = imaging_selection_role_followed + 1U, .object = meters},
                {.role = imaging_selection_role_followed + 2U, .object = holdout}});
        CHECK_THAT(held, Catch::Matchers::RangeEquals(std::array{0.25F, 0.0F, 1.0F, 0.0F, 0.0F, 0.0F}, test::Tolerance{1.0 / 65535}));
    }
}

TEST_CASE("A key answers for the light a pixel holds, however much of it is covered, for black in stops, and with nothing where there is none", "[gpu][masks]") {
    constexpr float open = std::numeric_limits<float>::infinity();
    constexpr auto value = imaging_key_answer_value;
    constexpr auto window = imaging_key_answer_window;
    constexpr auto outside = imaging_key_answer_outside;
    constexpr auto color = shading_color_alpha_premultiplied;
    constexpr auto numbers = shading_color_alpha_opaque;
    const auto [measure, answer, alpha, stops, low, high, stored, kept] =
        GENERATE_COPY(table<imaging_measure, imaging_key_answer, shading_color_alpha, std::uint32_t, float, float, std::array<float, 4>, float>(
            {{imaging_measure_light, value, numbers, 0U, 0, 0, {0.5F, 0.25F, 0.125F, 0.5F}, 0.25F},
                {imaging_measure_light, window, color, 0U, 0.375F, 0.625F, {0.25F, 0.25F, 0.25F, 0.5F}, 1},
                {imaging_measure_light, window, color, 0U, 0, 1, {0.5F, 0.5F, 0.5F, 0}, 0},
                {imaging_measure_light, window, color, 1U, -24.5F, open, {0, 0, 0, 1}, 1},
                {imaging_measure_light, window, color, 1U, -23.5F, open, {0, 0, 0, 1}, 0},
                {imaging_measure_coverage, value, color, 0U, 0, 0, {0.5F, 0.5F, 0.5F, 0.25F}, 0.25F},
                {imaging_measure_peak, outside, color, 0U, -open, 0.875F, {0.25F, 0.25F, 0.46875F, 0.5F}, 1},
                {imaging_measure_hue, outside, color, 0U, 0.1F, 0.2F, {0.5F, 0.5F, 0.5F, 1}, 0},
                {imaging_measure_distance, window, numbers, 0U, 0, open, {0, 0, 0, 0}, 0}}));
    CAPTURE(measure, answer, stops, low, high, stored);
    @autoreleasepool {
        const Operation_stage stage{1U, 1U};
        const auto pixel = row(stage, std::views::single(stored));
        auto key = window_key(1U, measure, low, high, 0.0F, alpha);
        key.answer = answer;
        key.stops = stops;
        CHECK_THAT(matte(stage, chained(picture_field(pixel), key), {{.role = imaging_selection_role_followed, .object = pixel}}),
            Catch::Matchers::RangeEquals(std::array{kept}, test::Tolerance{1.0 / 65535}));
    }
}

}
