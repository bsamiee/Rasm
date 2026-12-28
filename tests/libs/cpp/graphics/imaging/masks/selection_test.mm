#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/imaging/masks/chains.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "metal/image.hpp"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/masks/selection.h"
}

namespace imaging {
namespace {

using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [VALUES] --------------------------------------------------------------------------

constexpr float open = std::numeric_limits<float>::infinity();

// --- [OPERATIONS] ----------------------------------------------------------------------

auto matte(const Operation_stage& stage, std::span<const std::byte> chain, std::initializer_list<Supplied> pictures, packed_float2 lengths = {}) -> std::vector<float> {
    const imaging_selection selection{.canvas = {.extent = lengths, .time = 0, .shutter = 0}, .fields = chain.data()};
    return stage.picture(imaging_selection_plan, selection, imaging_selection_role_matte, pictures)
           | std::views::transform([](const auto& texel) static { return texel[0]; })
           | std::ranges::to<std::vector>();
}

auto row(const Operation_stage& stage, std::span<const std::array<float, 4>> colors) -> id<MTLTexture> _Nonnull {
    return stage.plane({.width = static_cast<std::uint32_t>(colors.size()), .height = 1U}, [colors](std::uint32_t x, std::uint32_t) { return colors[x]; });
}

constexpr auto rising(float start) -> field_ramp {
    return {
        .shape = field_ramp_shape_linear,
        .past = field_repeat_continued,
        .basis = field_basis_site,
        .start = {.x = start, .y = 0, .z = 0},
        .end = {.x = start + 1, .y = 0, .z = 0},
        .clock = 0U,
        .begin = 0,
        .duration = 0
    };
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
        const auto own = chained(picture_field(wheel), window_key(1U, imaging_measure_hue, low, high));
        const auto canvas = chained(picture_field(nil), window_key(1U, imaging_measure_hue, low, high));
        CHECK_THAT(matte(stage, own, {{imaging_selection_role_followed, wheel}}), Catch::Matchers::RangeEquals(kept));
        CHECK_THAT(matte(stage, canvas, {{imaging_selection_role_picture, wheel}}), Catch::Matchers::RangeEquals(kept));
    }
}

TEST_CASE("A face held by hue, by a depth of another size and by what a stroke adds keeps the holdout cut from it", "[gpu][masks]") {
    constexpr auto skin = std::array{0.6F, 0.3F, 0.2F, 1.0F};
    constexpr auto wall = std::array{0.2F, 0.3F, 0.6F, 1.0F};
    constexpr std::array shot{skin, skin, wall, skin, skin, wall};
    constexpr std::array depth{std::array{1.5F, 0.0F, 0.0F, 0.0F}, std::array{9.0F, 0.0F, 0.0F, 0.0F}};
    constexpr std::array drawn{
        std::array{0.0F, 0.0F, 0.0F, 1.0F},
        std::array{0.0F, 0.0F, 0.0F, 1.0F},
        std::array{0.0F, 0.0F, 0.0F, 1.0F},
        std::array{0.0F, 0.0F, 0.0F, 1.0F},
        std::array{0.0F, 0.0F, 0.0F, 1.0F},
        std::array{0.5F, 0.0F, 0.0F, 1.0F}
    };
    constexpr std::array rig{std::array{0.75F, 0.0F, 0.0F, 1.0F}, std::array{0.0F, 0.0F, 0.0F, 1.0F}, std::array{0.0F, 0.0F, 0.0F, 1.0F}};
    @autoreleasepool {
        const Operation_stage stage{shot.size(), 1U};
        const auto light = row(stage, shot);
        const auto meters = row(stage, depth);
        const auto stroke = row(stage, drawn);
        const auto holdout = row(stage, rig);
        const auto chain = chained(picture_field(light),
            window_key(1U, imaging_measure_hue, 0.17F, 0.3F),
            picture_field(meters),
            window_key(3U, imaging_measure_distance, 1, 2, 0, metal_pixel_alpha_opaque),
            joined(field_operation_product, 2U, 4U),
            picture_field(stroke),
            joined(field_operation_united, 5U, 6U),
            picture_field(holdout),
            joined(field_operation_over, 7U, 0U, 0.0F, 8U));
        const auto held = matte(stage,
            chain,
            {{imaging_selection_role_followed, light},
                {imaging_selection_role_followed + 1U, meters},
                {imaging_selection_role_followed + 2U, stroke},
                {imaging_selection_role_followed + 3U, holdout}});
        CHECK_THAT(held, Catch::Matchers::RangeEquals(std::array{0.25F, 0.25F, 0.0F, 0.0F, 0.0F, 0.5F}, test::Tolerance{1.0 / 65535}));
    }
}

TEST_CASE("Each measure answers for the light a pixel holds, however much of it is covered, and nothing where there is none", "[gpu][masks]") {
    constexpr auto light = imaging_measure_light;
    constexpr auto value = imaging_key_answer_value;
    constexpr auto window = imaging_key_answer_window;
    constexpr auto outside = imaging_key_answer_outside;
    constexpr auto clear = metal_pixel_alpha_premultiplied;
    constexpr auto numbers = metal_pixel_alpha_opaque;
    const auto [measure, answer, alpha, low, high, stored, kept] = GENERATE_COPY(table<imaging_measure, imaging_key_answer, metal_pixel_alpha, float, float, std::array<float, 4>, float>(
        {{light, value, numbers, 0, 0, {0.5F, 0.25F, 0.125F, 0.5F}, 0.25F},
            {light, window, clear, 0.5F, 1, {0.5F, 0.5F, 0.5F, 1}, 1},
            {light, window, clear, 0.5625F, 1, {0.5F, 0.5F, 0.5F, 1}, 0},
            {light, window, clear, 0.375F, 0.625F, {0.25F, 0.25F, 0.25F, 0.5F}, 1},
            {light, window, clear, 0, 1, {0.5F, 0.5F, 0.5F, 0}, 0},
            {imaging_measure_coverage, value, clear, 0, 0, {0.5F, 0.5F, 0.5F, 0.25F}, 0.25F},
            {imaging_measure_least, outside, clear, 0.125F, open, {0.5F, 0.0625F, 0.5F, 1}, 1},
            {imaging_measure_peak, outside, clear, -open, 0.8125F, {0.5F, 0.5F, 0.75F, 1}, 0},
            {imaging_measure_peak, outside, clear, -open, 0.875F, {0.25F, 0.25F, 0.46875F, 0.5F}, 1},
            {imaging_measure_hue, outside, clear, 0.1F, 0.2F, {0.5F, 0.5F, 0.5F, 1}, 0},
            {imaging_measure_distance, window, numbers, 0, open, {0, 0, 0, 0}, 0},
            {imaging_measure_facing, window, numbers, 0.4F, open, {0, 0, 3, 0}, 1}}));
    CAPTURE(measure, answer, low, high, stored);
    @autoreleasepool {
        const Operation_stage stage{1U, 1U};
        const auto pixel = row(stage, std::array{stored});
        auto key = window_key(1U, measure, low, high, 0, alpha);
        key.answer = answer;
        CHECK_THAT(matte(stage, chained(picture_field(pixel), key), {{imaging_selection_role_followed, pixel}}), Catch::Matchers::RangeEquals(std::array{kept}, test::Tolerance{1.0 / 65535}));
    }
}

TEST_CASE("Black lies at the level of the least light a half stores, so a window in stops holds both or neither", "[gpu][masks]") {
    constexpr float least = 0x1p-24F;
    constexpr std::array dark{std::array{0.0F, 0.0F, 0.0F, 1.0F}, std::array{least, least, least, 1.0F}, std::array{4 * least, 4 * least, 4 * least, 1.0F}};
    const auto [low, high, kept] = GENERATE(table<float, float, std::array<float, dark.size()>>({{-open, -23.5F, {1, 1, 0}}, {-24, open, {1, 1, 1}}, {-23.5F, open, {0, 0, 1}}}));
    CAPTURE(low, high);
    @autoreleasepool {
        const Operation_stage stage{dark.size(), 1U};
        const auto shot = row(stage, dark);
        auto key = window_key(1U, imaging_measure_light, low, high);
        key.stops = 1U;
        CHECK_THAT(matte(stage, chained(picture_field(shot), key), {{imaging_selection_role_followed, shot}}), Catch::Matchers::RangeEquals(kept));
    }
}

TEST_CASE("An edge that runs through a pixel covers its share, and stands at one place at every size of the picture", "[gpu][masks]") {
    constexpr std::uint32_t height = 1U;
    const auto width = GENERATE(5U, 10U, 25U);
    CAPTURE(width);
    @autoreleasepool {
        const Operation_stage stage{width, height};
        const auto held = matte(stage, chained(rising(2.5F), window_key(1U, imaging_measure_red, 0, open, 0, metal_pixel_alpha_opaque)), {}, {5, 1});
        const auto place = [width](std::size_t x) { return (static_cast<float>(x) + 0.5F) * 5 / static_cast<float>(width) - 2.5F; };
        std::ranges::for_each(std::views::indices(held.size()), [&](std::size_t x) {
            const auto apart = place(x);
            CAPTURE(x, apart);
            CHECK(std::abs(held[x] - (std::abs(apart) < 1e-3F ? 0.5F : apart > 0 ? 1.0F : 0.0F)) <= 1e-3F);
        });
    }
}

TEST_CASE("Each picture of a chain takes the role of its slot and a handle behind the bytes of the chain, and a shutter that runs back is refused", "[masks]") {
    constexpr std::array<std::byte, 2> pictures{};
    auto shot = picture_field(nil);
    auto depth = shot;
    shot.picture.texture = const_cast<std::byte*>(&pictures[0]);
    depth.picture.texture = const_cast<std::byte*>(&pictures[1]);
    const auto chain = chained(shot, window_key(1U, imaging_measure_hue, 0, 0.5F), depth, window_key(3U, imaging_measure_distance, 1, 2), joined(field_operation_product, 2U, 4U));
    const auto roles = std::array{imaging_selection_role_followed + 0U, imaging_selection_role_followed + 1U};
    const scheduling_request request{.width = 7680U, .height = 4320U, .kept = 0U, .held = (1ULL << roles[0]) | (1ULL << roles[1]), .wanted = 0U};
    imaging_selection selection{.canvas = {}, .fields = chain.data()};
    std::vector<std::byte> storage(imaging_selection_plan(&selection, &request, nullptr, 0U, nullptr));
    REQUIRE(imaging_selection_plan(&selection, &request, storage.data(), storage.size(), nullptr) == storage.size());
    const auto& plan = *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan)));
    const auto resources = data::outcomes::borrowed(plan.resources, plan.resource_count);
    const auto passes = data::outcomes::borrowed(plan.passes, plan.pass_count);
    REQUIRE(passes.size() == 1U);
    const auto handles = data::outcomes::borrowed(passes[0].arguments, passes[0].argument_count)
                         | std::views::filter([](const scheduling_argument& argument) static { return argument.kind == scheduling_argument_kind_handle; })
                         | std::views::transform([&](const scheduling_argument& argument) { return std::pair{resources[argument.resource - 1U].role, argument.offset}; });
    CHECK_THAT(handles, Catch::Matchers::RangeEquals(std::array{std::pair{roles[0], std::uint64_t{chain.size()}}, std::pair{roles[1], std::uint64_t{chain.size()} + sizeof(metal_table_texture)}}));
    scheduling_refusal refusal{};
    selection.canvas.shutter = -1;
    CHECK(imaging_selection_plan(&selection, &request, nullptr, 0U, &refusal) == 0U);
    CHECK(refusal.value < refusal.least);
}

}
