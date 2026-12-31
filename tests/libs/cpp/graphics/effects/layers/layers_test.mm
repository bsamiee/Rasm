#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <ranges>
#include <span>

#include "graphics/effects/layers/body.h"
#include "graphics/effects/layers/drawing.h"
#include "graphics/effects/layers/forms.h"
#include "graphics/effects/layers/regions.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/textures.h"
#include "metal/operation.hxx"

namespace effects {

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 96U;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto middle(std::span<const std::array<float, 4>> picture, std::uint32_t column = side / 2U) -> std::array<double, 4> {
    const auto& texel = picture[side / 2U * side + column];
    return {double{texel[0]}, double{texel[1]}, double{texel[2]}, double{texel[3]}};
}

auto edge_width(std::span<const std::array<float, 4>> picture) -> double {
    const auto level = [&](std::uint32_t column) {
        const auto red = picture | std::views::drop(column) | std::views::stride(side) | std::views::elements<0>;
        return std::ranges::fold_left(red, 0.0, std::plus{}) / double{side};
    };
    const double whole = level(side - 1U);
    return std::ranges::fold_left(std::views::indices(side), 0.0, [&](double sum, std::uint32_t column) { return sum + std::abs(level(column) / whole - (column < side / 2U ? 0.0 : 1.0)); });
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto body_of(const shading_surface_properties& material, float thickness = 0) -> effect_layer_drawing {
    return {
        .layer =
            {.body =
                    {.material = material,
                        .backing = {.thickness = thickness, .saturation = 1, .brightness = 1, .opacity = 1},
                        .light = {.white = 100},
                        .outline = {.center = {0.5F, 0.5F}, .stretch = {1, 1}}}},
        .size = {static_cast<float>(side), static_cast<float>(side)},
        .reads = 24,
        .across = shading_texture_wrap_clamp,
        .down = shading_texture_wrap_clamp
    };
}

auto pane(simd_float4 passing = {1, 1, 1, 1}) -> effect_layer_drawing {
    auto glass = shading_surface_properties_dielectric;
    glass.roughness = 0;
    glass.transmission = passing;
    glass.transmission_depth = 8;
    return body_of(glass, glass.transmission_depth);
}

auto page_edge(std::uint32_t column, std::uint32_t) -> std::array<float, 4> { return {column < side / 2U ? 0.0F : 1.0F, 0, 0, 1}; }

auto drawn(const test::metal::Operation_stage& stage, const effect_layer_drawing& drawing, id<MTLTexture> layer) {
    return stage.picture(effect_layer_plan, drawing, effect_layer_role_picture, {{.role = effect_layer_role_layer, .object = layer}});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [OUTLINES]

TEST_CASE("A segment of a ring one point wide keeps its area under rounder ends than it is wide", "[native][gpu][layers]") {
    test::metal::with_stage(side, side, [](const test::metal::Operation_stage& stage) static {
        constexpr effect_layer_region arc{.rectangle = {8, 8, 80, 80}, .radii = {40, 40, 40, 40}, .arc = {0, 0.2F}, .hole = 0.975F, .rounding = 6};
        auto drawing = body_of(shading_surface_properties_dielectric);
        drawing.layer.regions = &arc;
        drawing.layer.body.regions = 1;
        drawing.layer.body.outline.source = effect_layer_outline_source_regions;
        const auto covered = std::ranges::fold_left(drawn(stage, drawing, stage.solid({})) | std::views::elements<3>, 0.0, std::plus{});
        CHECK_THAT(covered, WithinRel(0.2 * std::numbers::pi * (40 * 40 - 39 * 39), 0.05));
    });
}

TEST_CASE("An outline or a layer that covers half a pixel holds half the color of the body and none of the layer's, in linear light and encoded", "[native][gpu][layers]") {
    const auto transfer = GENERATE(shading_color_transfer_linear, shading_color_transfer_srgb);
    const auto source = GENERATE(effect_layer_outline_source_regions, effect_layer_outline_source_alpha);
    CAPTURE(transfer, source);
    test::metal::with_stage(side, side, [&](const test::metal::Operation_stage& stage) {
        const bool own = source == effect_layer_outline_source_alpha;
        auto glowing = shading_surface_properties_dielectric;
        glowing.emission = {1, 1, 1, 50};
        const effect_layer_region plate{.rectangle = {0, 0, 10.5F, float{side}}};
        auto drawing = body_of(glowing);
        drawing.encoding.transfer = transfer;
        drawing.layer.regions = &plate;
        drawing.layer.body.regions = own ? 0U : 1U;
        drawing.layer.body.outline.source = source;
        const auto layer = stage.plane([own](std::uint32_t column, std::uint32_t) -> std::array<float, 4> {
            const auto cover = own ? std::clamp(10.5F - static_cast<float>(column), 0.0F, 1.0F) : 0.0F;
            return {0.5F * cover, 0.2F * cover, 0.1F * cover, cover};
        });
        const auto picture = drawn(stage, drawing, layer);
        const auto whole = middle(picture, 5U);
        const auto half = middle(picture, 10U);
        REQUIRE(whole[0] > 0.4);
        CHECK_THAT(half[3], WithinAbs(0.5, 0.01));
        CHECK_THAT(half[0], WithinRel(0.5 * whole[0], 0.02));
        CHECK_THAT(whole[2], WithinRel(whole[0], 0.01));
    });
}

// --- [GLASS]

TEST_CASE("Smoked glass dims a white page alike in its layer and behind a clear one", "[native][gpu][layers]") {
    test::metal::with_stage(side, side, [](const test::metal::Operation_stage& stage) static {
        const auto smoked = pane(simd_float4{0.5F, 0.5F, 0.5F, 1});
        const auto within = middle(drawn(stage, smoked, stage.solid({1, 1, 1, 1})));
        const auto over = middle(drawn(stage, smoked, stage.solid({})));
        REQUIRE(within[0] < 0.6);
        CHECK_THAT(over[0] + 1.0 - over[3], WithinAbs(within[0], 0.01));
    });
}

TEST_CASE("A pane with a rough back is clear on the page and clouds as far as it is lifted", "[native][gpu][layers]") {
    test::metal::with_stage(side, side, [](const test::metal::Operation_stage& stage) static {
        constexpr float radius = 10;
        constexpr float lift = 40;
        auto drawing = pane();
        drawing.layer.body.backing.roughness = std::sqrt(0.5F * radius / (effect_layer_face_spread * lift * (drawing.layer.body.material.ior - 1)));
        const auto page = stage.plane(page_edge);
        const auto lifted = [&](float distance) {
            drawing.layer.body.backing.distance = distance;
            return edge_width(drawn(stage, drawing, page));
        };
        const double across = std::sqrt(2.0 * std::numbers::inv_pi) * 0.5 * double{radius};
        CHECK(lifted(0) < 0.1);
        CHECK_THAT(lifted(lift), WithinRel(across, 0.2));
        CHECK_THAT(lifted(2 * lift), WithinRel(2.0 * across, 0.2));
    });
}

TEST_CASE("An edge of a letter stays sharp behind glass frosted on both faces where legibility is full", "[native][gpu][layers]") {
    test::metal::with_stage(side, side, [](const test::metal::Operation_stage& stage) static {
        auto drawing = pane();
        drawing.layer.body.material.roughness = 0.6F;
        drawing.layer.body.backing.roughness = 0.6F;
        drawing.layer.body.backing.distance = 40;
        drawing.layer.body.backing.contrast = {0.1F, 0.4F};
        const auto page = stage.plane(page_edge);
        const auto beside_edge = [&](float legibility) {
            drawing.layer.body.backing.legibility = legibility;
            const auto picture = drawn(stage, drawing, page);
            return middle(picture)[0] / middle(picture, side - 1U)[0];
        };
        CHECK(beside_edge(0) < 0.7);
        CHECK(beside_edge(1) > 0.95);
    });
}

// --- [LIGHT]

TEST_CASE("The highlight on foil lies under its lamp and falls with the square of the distance", "[native][gpu][layers]") {
    const auto [across, down] = GENERATE(table<float, float>({{24.5F, 30.5F}, {70.5F, 60.5F}}));
    CAPTURE(across, down);
    test::metal::with_stage(side, side, [&](const test::metal::Operation_stage& stage) {
        auto foil = shading_surface_properties_dielectric;
        foil.conductor = {0.9F, 0.9F, 0.9F, 1};
        foil.roughness = 0.6F;
        const auto page = stage.solid({});
        const auto lit_from = [&](float height) {
            const shading_light lamp{
                .shape = shading_light_shape_sphere,
                .center = {.x = across, .y = -down, .z = height},
                .across = {.x = 2, .y = 0, .z = 0},
                .up = {.x = 0, .y = 2, .z = 0},
                .radiance = {.x = 100, .y = 100, .z = 100}
            };
            auto drawing = body_of(foil);
            drawing.layer.lamps = &lamp;
            drawing.layer.body.light.lamps = 1;
            return drawn(stage, drawing, page);
        };
        const auto red = [](const std::array<float, 4>& texel) static { return double{texel[0]}; };
        const auto near = lit_from(24);
        const auto brightest = std::ranges::max_element(near, {}, red);
        const auto place = static_cast<std::uint32_t>(brightest - near.begin());
        const auto row = place / side;
        CHECK_THAT(place % side + 0.5, WithinAbs(double{across}, 1.5));
        CHECK_THAT(row + 0.5, WithinAbs(double{down}, 1.5));
        CHECK_THAT(std::ranges::max(lit_from(48) | std::views::transform(red)), WithinRel(0.25 * red(*brightest), 0.1));
    });
}

}
