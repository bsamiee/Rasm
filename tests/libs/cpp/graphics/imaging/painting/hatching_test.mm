#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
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

template <std::size_t Count>
auto drawn_light(const Image& image, float darkness, const std::array<Hatch_layer, Count>& layers, float toning) -> std::vector<float> {
    const float light = 1.0F - darkness;
    const Hatching record{
        .ink = {0, 0, 0, 1},
        .paper = {1, 1, 1, 1},
        .luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F},
        .hand = 0.3F,
        .following = 0,
        .toning = toning,
        .bend = 0,
        .relief = hatch_relief_none,
        .layers = Count,
        .seed = 5U
    };
    const auto pixels = image.pass("imaging_hatching", {image.solid({light, light, light, 1}, image.extent.width, image.extent.height)}, {image.uniform(record), image.uniform(layers)});
    return pixels | std::views::transform([](const std::array<float, 4>& texel) static { return texel[0]; }) | std::ranges::to<std::vector>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Toned layers lay as much ink as the picture is dark, crossed lines, loose strokes and dashes in the gaps alike", "[gpu][painting]") {
    const float darkness = GENERATE(0.1F, 0.3F, 0.5F, 0.7F, 0.9F);
    with_image(240, 240, [&](const Image& image) {
        const auto mean = [](std::span<const float> light) static { return std::ranges::fold_left(light, 0.0F, std::plus{}) / static_cast<float>(light.size()); };
        const std::array loose{hatch_layer_pen, std::invoke([] static {
                                   Hatch_layer crossing = hatch_layer_pen;
                                   crossing.angle = 0.9F;
                                   crossing.marks.onset = 0.25F;
                                   return crossing;
                               })};
        const std::array gapped{hatch_layer_engraved, std::invoke([] static {
                                    Hatch_layer crossing = hatch_layer_engraved_crossing;
                                    crossing.marks.onset = 0.0F;
                                    crossing.marks.breaking = 0.7F;
                                    crossing.counted = 1U;
                                    return crossing;
                                })};
        CAPTURE(darkness);
        CHECK_THAT(1.0F - mean(drawn_light(image, darkness, std::array{hatch_layer_engraved, hatch_layer_engraved_crossing}, 1.0F)), Catch::Matchers::WithinAbs(darkness, 0.01));
        CHECK_THAT(1.0F - mean(drawn_light(image, darkness, loose, 1.0F)), Catch::Matchers::WithinAbs(darkness, 0.02));
        CHECK_THAT(1.0F - mean(drawn_light(image, darkness, gapped, 1.0F)), Catch::Matchers::WithinAbs(darkness, 0.02));
    });
}

TEST_CASE("White lines cut out of solid ink, or out of the lines of other layers, leave as much ink as the picture is dark", "[gpu][painting]") {
    const float darkness = GENERATE(0.1F, 0.3F, 0.5F, 0.7F, 0.9F);
    with_image(240, 240, [&](const Image& image) {
        const auto ink = [&](const auto& layers) {
            const auto light = drawn_light(image, darkness, layers, 1.0F);
            return 1.0F - (std::ranges::fold_left(light, 0.0F, std::plus{}) / static_cast<float>(light.size()));
        };
        const std::array parted{hatch_layer_engraved, std::invoke([] static {
                                    Hatch_layer dash = hatch_layer_cut;
                                    dash.marks.breaking = 0.7F;
                                    dash.counted = 1U;
                                    return dash;
                                })};
        CAPTURE(darkness);
        CHECK_THAT(ink(std::array{hatch_layer_cut}), Catch::Matchers::WithinAbs(darkness, 0.01));
        CHECK_THAT(ink(std::array{hatch_layer_engraved, hatch_layer_cut}), Catch::Matchers::WithinAbs(darkness, 0.01));
        CHECK_THAT(ink(std::array{hatch_layer_cut, hatch_layer_engraved}), Catch::Matchers::WithinAbs(darkness, 0.01));
        CHECK_THAT(ink(parted), Catch::Matchers::WithinAbs(darkness, 0.02));
    });
}

TEST_CASE("Lines as wide as their spacing leave no paper between them", "[gpu][painting]") {
    with_image(48, 48, [](const Image& image) static {
        Hatch_layer solid = hatch_layer_engraved;
        solid.marks.width = 1.0F;
        solid.marks.full = 1.0F;
        solid.spacing = 7.3F;
        CHECK_THAT(std::ranges::max(drawn_light(image, 1.0F, std::array{solid}, 0.0F)), Catch::Matchers::WithinAbs(0.0, 1e-4));
    });
}

TEST_CASE("Lines cross a jump of whole rows and a turn of direction unbroken, and keep their ink around a bend", "[gpu][painting]") {
    with_image(96, 96, [](const Image& image) static {
        constexpr float spacing = 6.0F;
        constexpr float darkness = 0.4F;
        constexpr NSUInteger texels = 64;
        const float texel = static_cast<float>(image.extent.width) / static_cast<float>(texels);
        const auto away = [&](NSUInteger x, NSUInteger y) { return std::array{(static_cast<float>(x) + 0.5F) * texel + 40.0F, (static_cast<float>(y) + 0.5F) * texel + 25.0F}; };
        const auto drawn = [&](bool jumps) {
            const auto sign = [&](NSUInteger y) { return jumps && y > texels / 2U ? -1.0F : 1.0F; };
            const auto stripes = image.plane(texels, texels, [&](NSUInteger x, NSUInteger y) {
                const auto [across, down] = away(x, y);
                const float seam = jumps && x > texels / 3U ? 7.0F : 0.0F;
                return std::array{sign(y) * ((std::hypot(across, down) / spacing) + seam), 0.0F, 0.0F, 0.0F};
            });
            const auto waves = image.plane(texels, texels, [&](NSUInteger x, NSUInteger y) {
                const auto [across, down] = away(x, y);
                const float rate = sign(y) * texel / (spacing * std::hypot(across, down));
                return std::array{across * rate, down * rate, texel / spacing, 1.0F};
            });
            Hatch_layer layer = hatch_layer_engraved;
            layer.marks.width = darkness;
            layer.marks.full = 0.0F;
            layer.spacing = spacing;
            const Hatching record{
                .ink = {0, 0, 0, 1},
                .paper = {1, 1, 1, 1},
                .luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F},
                .hand = 0,
                .following = 1,
                .toning = 0,
                .bend = 0,
                .relief = hatch_relief_none,
                .layers = 1U,
                .seed = 5U
            };
            return image.pass(
                {.entry = "imaging_hatching",
                    .buffers = {{.index = 0U, .buffer = image.uniform(record)}, {.index = 1U, .buffer = image.uniform(layer)}},
                    .textures = {
                        {.index = 1U, .texture = image.solid({0.5F, 0.5F, 0.5F, 1}, image.extent.width, image.extent.height)}, {.index = 3U, .texture = stripes}, {.index = 19U, .texture = waves}
                    }});
        };
        const auto whole = drawn(false);
        const auto seamed = drawn(true);
        const float light = std::ranges::fold_left(whole, 0.0F, [](float held, const std::array<float, 4>& pixel) static { return held + pixel[0]; }) / static_cast<float>(whole.size());
        CHECK_THAT(1.0F - light, Catch::Matchers::WithinAbs(darkness, 0.015));
        image.each_pixel(seamed, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& pixel) {
            CAPTURE(x, y);
            CHECK_THAT(pixel[0], Catch::Matchers::WithinAbs(whole[y * image.extent.width + x][0], 2e-3));
        });
    });
}

TEST_CASE("Every layer of strokes stays on a cloth that moves", "[gpu][painting]") {
    constexpr std::uint32_t side = 96U;
    constexpr std::uint32_t step = 3U;
    constexpr std::uint32_t moves = 5U;
    @autoreleasepool {
        test::metal::Operation_stage stage{side, side};
        stage.stream.reset(graphics_stream_create());
        const std::array layers{hatch_layer_engraved, hatch_layer_engraved_crossing};
        const imaging_hatching_work work{
            .hatching =
                {.ink = {0, 0, 0, 1},
                    .paper = {1, 1, 1, 1},
                    .luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F},
                    .hand = 0.3F,
                    .following = 1,
                    .toning = 0,
                    .bend = 0,
                    .relief = hatch_relief_none,
                    .layers = 0U,
                    .seed = 5U},
            .layers = layers.data(),
            .layer_count = layers.size(),
            .structure = {.deviation = 2.0F, .faint = imaging_structure_faint},
            .slack = 0.5F,
            .interval = 1.0F,
            .motion = {.across = {1, 0}, .down = {0, 1}, .span = -1.0F, .moment = 0, .confident = 0U, .fit = picture_fit_stretched}
        };
        const auto cloth = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{0.3F, 0.3F, 0.3F, 1.0F}; });
        const auto motion = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{-static_cast<float>(step), 0.0F, 0.0F, 0.0F}; });
        const auto frames = std::views::indices(moves + 1U) | std::views::transform([&](std::uint32_t) {
            return stage.picture(
                imaging_hatching_plan, work, imaging_hatching_role_drawing, {{.role = imaging_hatching_role_picture, .object = cloth}, {.role = imaging_hatching_role_motion, .object = motion}});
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
