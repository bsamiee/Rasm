#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <initializer_list>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/session/session.h"
#include "metal/image.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/painting/hatching.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

using test::metal::Operation_stage;

constexpr auto guide(imaging_guide held) -> std::uint32_t { return std::uint32_t{imaging_hatching_role_guides} + held; }

auto black_on_white(float following, float toning) -> Hatching {
    return {
        .ink = {0, 0, 0, 1},
        .paper = {1, 1, 1, 1},
        .luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F},
        .course = {.hand = 0.3F, .following = following, .smoothing = 0.01F, .faint = imaging_structure_faint, .slack = 0.5F, .interval = 1.0F, .motion = motion_field_displacement(-1.0F)},
        .toning = toning,
        .relief = hatch_relief_none,
        .seed = 5U
    };
}

auto drawn(const Operation_stage& stage, const Hatching& record, std::span<const Hatch_layer> layers, std::initializer_list<test::metal::Supplied> supplied) -> std::vector<std::array<float, 4>> {
    const imaging_hatching_work work{.hatching = record, .layers = layers.data(), .layer_count = static_cast<std::uint32_t>(layers.size())};
    return stage.picture(imaging_hatching_plan, work, imaging_hatching_role_drawing, supplied);
}

auto light_of(std::span<const std::array<float, 4>> pixels) -> float {
    return std::ranges::fold_left(pixels, 0.0F, [](float held, const std::array<float, 4>& pixel) static { return held + pixel[0]; }) / static_cast<float>(pixels.size());
}

auto families() -> std::vector<std::vector<Hatch_layer>> {
    auto crossing = hatch_layer_pen;
    crossing.angle = 0.9F;
    crossing.marks.onset = 0.25F;
    auto dashes = hatch_layer_engraved_crossing;
    dashes.marks.onset = 0.0F;
    dashes.marks.breaking = 0.7F;
    dashes.counted = 1U;
    auto cuts = hatch_layer_cut;
    cuts.marks.breaking = 0.7F;
    cuts.counted = 1U;
    return {
        {hatch_layer_engraved, hatch_layer_engraved_crossing},
        {hatch_layer_pen, crossing},
        {hatch_layer_engraved, dashes},
        {hatch_layer_cut},
        {hatch_layer_engraved, hatch_layer_cut},
        {hatch_layer_cut, hatch_layer_engraved},
        {hatch_layer_engraved, cuts}
    };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Toned layers leave as much ink as the picture is dark, in crossed lines, loose strokes, dashes and white cuts, straight or around a bend", "[gpu][painting]") {
    const auto following = GENERATE(0.0F, 1.0F);
    @autoreleasepool {
        const Operation_stage stage{240U, 240U};
        const auto rings = stage.plane([](std::uint32_t x, std::uint32_t y) static {
            const auto [across, down] = std::array{static_cast<float>(x) + 40.5F, static_cast<float>(y) + 25.5F};
            const float squared = (across * across) + (down * down);
            return std::array{across * across / squared, across * down / squared, down * down / squared, 1.0F};
        });
        std::ranges::for_each(std::views::enumerate(families()), [&](const auto& row) {
            const auto& [family, layers] = row;
            std::ranges::for_each(std::array{0.1F, 0.3F, 0.5F, 0.7F, 0.9F}, [&](float darkness) {
                CAPTURE(following, family, darkness);
                const auto picture = stage.plane([light = 1.0F - darkness](std::uint32_t, std::uint32_t) { return std::array{light, light, light, 1.0F}; });
                const auto shown = drawn(stage, black_on_white(following, 1.0F), layers, {{imaging_hatching_role_picture, picture}, {guide(imaging_guide_form), rings}});
                CHECK_THAT(1.0F - light_of(shown), Catch::Matchers::WithinAbs(double{darkness}, 0.02));
            });
        });
    }
}

TEST_CASE("Lines as wide as their spacing leave no paper between them", "[gpu][painting]") {
    @autoreleasepool {
        const Operation_stage stage{48U, 48U};
        auto solid = hatch_layer_engraved;
        solid.marks.width = 1.0F;
        solid.marks.full = 1.0F;
        solid.spacing = 7.3F;
        const auto picture = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{0.0F, 0.0F, 0.0F, 1.0F}; });
        CHECK_THAT(light_of(drawn(stage, black_on_white(0.0F, 0.0F), std::array{solid}, {{imaging_hatching_role_picture, picture}})), Catch::Matchers::WithinAbs(0.0, 1e-4));
    }
}

TEST_CASE("Lines cross a jump of whole rows and a turn of direction unbroken", "[gpu][painting]") {
    with_image(96, 96, [](const Image& image) static {
        constexpr NSUInteger texels = 64;
        constexpr std::array rate{0.2F, 0.15F};
        auto layer = hatch_layer_engraved;
        layer.marks.width = 0.4F;
        layer.marks.full = 0.0F;
        auto record = black_on_white(1.0F, 0.0F);
        record.layers = 1U;
        const auto ruled = [&](bool jumps) {
            const auto sign = [&](NSUInteger y) { return jumps && y > texels / 2U ? -1.0F : 1.0F; };
            const auto stripes = image.plane(texels, texels, [&](NSUInteger x, NSUInteger y) {
                const float rows = (rate[0] * static_cast<float>(x)) + (rate[1] * static_cast<float>(y));
                return std::array{sign(y) * (rows + (jumps && x > texels / 3U ? 7.0F : 0.0F)), 0.0F, 0.0F, 0.0F};
            });
            const auto waves = image.plane(texels, texels, [&](NSUInteger, NSUInteger y) { return std::array{sign(y) * rate[0], sign(y) * rate[1], 0.25F, 1.0F}; });
            return image.pass(
                {.entry = "imaging_hatching",
                    .buffers = {{.index = 0U, .buffer = image.uniform(record)}, {.index = 1U, .buffer = image.uniform(layer)}},
                    .textures = {
                        {.index = 1U, .texture = image.solid({0.5F, 0.5F, 0.5F, 1}, 96, 96)},
                        {.index = 2U, .texture = nil},
                        {.index = 3U, .texture = stripes},
                        {.index = 19U, .texture = waves},
                        {.index = 35U, .texture = nil},
                        {.index = 36U, .texture = nil}
                    }});
        };
        const auto whole = ruled(false);
        CHECK_THAT(light_of(whole), Catch::Matchers::WithinAbs(0.6, 0.015));
        image.each_pixel(ruled(true), [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& pixel) {
            CAPTURE(x, y);
            CHECK_THAT(pixel[0], Catch::Matchers::WithinAbs(double{whole[(y * 96U) + x][0]}, 2e-3));
        });
    });
}

TEST_CASE("Every layer of strokes stays on a cloth that moves", "[gpu][painting]") {
    constexpr std::uint32_t side = 96U;
    constexpr std::uint32_t step = 3U;
    constexpr std::uint32_t moves = 5U;
    @autoreleasepool {
        Operation_stage stage{side, side};
        stage.stream.reset(graphics_stream_create());
        const std::array layers{hatch_layer_engraved, hatch_layer_engraved_crossing};
        const auto cloth = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{0.3F, 0.3F, 0.3F, 1.0F}; });
        const auto motion = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{-float{step}, 0.0F, 1.0F, 0.0F}; });
        const auto frames = std::views::indices(moves + 1U) | std::views::transform([&](std::uint32_t) {
            return drawn(stage, black_on_white(1.0F, 0.0F), layers, {{imaging_hatching_role_picture, cloth}, {guide(imaging_guide_motion), motion}});
        }) | std::ranges::to<std::vector>();
        const auto apart = [&](std::uint32_t shift) {
            constexpr auto shown = side - (step * moves);
            const auto differences = std::views::indices(side * shown) | std::views::transform([&](std::uint32_t place) {
                const auto at = (place / shown * side) + (place % shown);
                return std::abs(frames.front()[at][0] - frames.back()[at + shift][0]);
            });
            return std::ranges::fold_left(differences, 0.0F, std::plus{}) / static_cast<float>(side * shown);
        };
        CHECK_THAT(apart(step * moves), Catch::Matchers::WithinAbs(0.0, 0.02));
        CHECK(apart(0U) > 0.1F);
    }
}

}
