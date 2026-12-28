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
#include <vector>

#include "graphics/effects/layers/body.h"
#include "graphics/effects/layers/drawing.h"
#include "graphics/effects/layers/forms.h"
#include "graphics/effects/layers/regions.h"
#include "graphics/effects/layers/styles.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/surfaces/properties.h"
#include "metal/operation.hpp"

namespace effects {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 96U;

auto body_of(metal_surface_properties material) -> effect_layer_drawing {
    effect_layer_drawing drawing{};
    drawing.pixel = 1;
    drawing.reads = 24;
    drawing.layer.body.material = material;
    drawing.layer.body.backing = {.thickness = 0, .distance = 0, .roughness = 0, .saturation = 1, .brightness = 1, .opacity = 1, .legibility = 0, .contrast = {}};
    drawing.layer.body.light.white = 100;
    drawing.layer.body.outline.center = {0.5F, 0.5F};
    drawing.layer.body.outline.stretch = {1, 1};
    return drawing;
}

auto pane(simd_float4 passing = {1, 1, 1, 1}) -> effect_layer_drawing {
    auto glass = metal_surface_properties_dielectric;
    glass.roughness = 0;
    glass.transmission = passing;
    glass.transmission_depth = 8;
    auto drawing = body_of(glass);
    drawing.layer.body.backing.thickness = 8;
    return drawing;
}

auto cut_to(effect_layer_drawing drawing, const effect_layer_region& region [[clang::lifetimebound]]) -> effect_layer_drawing {
    drawing.layer.regions = &region;
    drawing.layer.body.regions = 1;
    drawing.layer.body.outline.source = effect_layer_outline_source_regions;
    return drawing;
}

auto box(float width) -> effect_layer_region {
    return {
        .rectangle = {0, 0, width, float{side}},
        .radii = {},
        .part = {},
        .arc = {},
        .hole = 0,
        .rounding = 0,
        .smoothness = 0,
        .range = 0,
        .growth = 0,
        .tracing = effect_layer_tracing_none,
        .first_side = 0,
        .sides = 0,
        .reserved = {}
    };
}

auto ribs(float turn) -> field_pressing { return {.corners = {}, .pitch = {16, 0}, .origin = {}, .turn = turn, .depth = 2, .fillet = 0, .crossing = 1, .alternation = 0, .skew = 0, .path = 0}; }

auto even(std::array<float, 4> color) {
    return [color](std::uint32_t, std::uint32_t) -> std::array<float, 4> { return color; };
}

template <typename Layer>
auto drawn(const effect_layer_drawing& drawing, Layer layer) -> std::vector<std::array<float, 4>> {
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        return stage.picture(effect_layer_plan, drawing, effect_layer_role_picture, {{.role = effect_layer_role_layer, .object = stage.plane(layer)}});
    }
}

auto at(const std::vector<std::array<float, 4>>& picture, std::uint32_t column, std::uint32_t row) -> std::array<double, 4> {
    const auto& texel = picture[(std::size_t{row} * side) + column];
    return {double{texel[0]}, double{texel[1]}, double{texel[2]}, double{texel[3]}};
}

auto edge_width(const effect_layer_drawing& drawing) -> double {
    const auto step = [](std::uint32_t column, std::uint32_t) static -> std::array<float, 4> { return {column < side / 2U ? 0.0F : 1.0F, 0, 0, 1}; };
    const auto picture = drawn(drawing, step);
    const auto level = [&](std::uint32_t column) {
        return std::ranges::fold_left(std::views::indices(side), 0.0, [&](double sum, std::uint32_t row) { return sum + at(picture, column, row)[0]; }) / double{side};
    };
    const double whole = level(side - 1U);
    return std::ranges::fold_left(std::views::indices(side), 0.0, [&](double sum, std::uint32_t column) { return sum + std::abs(level(column) / whole - (column < side / 2U ? 0.0 : 1.0)); });
}

auto farthest_moves(const effect_layer_drawing& drawing) -> std::array<double, 2> {
    constexpr std::uint32_t margin = 16U;
    const auto places = [](std::uint32_t column, std::uint32_t row) static -> std::array<float, 4> { return {static_cast<float>(column) + 0.5F, static_cast<float>(row) + 0.5F, 1, 1}; };
    const auto picture = drawn(drawing, places);
    const auto inside = std::views::cartesian_product(std::views::iota(margin, side - margin), std::views::iota(margin, side - margin));
    return std::ranges::fold_left(inside, std::array{0.0, 0.0}, [&](std::array<double, 2> most, const auto& place) {
        const auto [column, row] = place;
        const auto seen = at(picture, column, row);
        return std::array{std::max(most[0], std::abs(seen[0] / seen[2] - column - 0.5)), std::max(most[1], std::abs(seen[1] / seen[2] - row - 0.5))};
    });
}

struct Highlight {
    double level;
    double across;
    double down;
};

auto highlight(float across, float down, float height) -> Highlight {
    auto foil = metal_surface_properties_dielectric;
    foil.conductor = {0.9F, 0.9F, 0.9F, 1};
    foil.roughness = 0.6F;
    metal_light lamp{};
    lamp.shape = metal_light_shape_sphere;
    lamp.center = {across, -down, height};
    lamp.across = {2, 0, 0};
    lamp.up = {0, 2, 0};
    lamp.radiance = {100, 100, 100};
    auto drawing = body_of(foil);
    drawing.layer.lamps = &lamp;
    drawing.layer.body.light.lamps = 1;
    const auto picture = drawn(drawing, even({}));
    const auto brightest = std::ranges::max_element(picture, {}, [](const std::array<float, 4>& texel) static { return texel[0]; });
    const auto place = static_cast<std::uint32_t>(brightest - picture.begin());
    return {.level = double{(*brightest)[0]}, .across = place % side + 0.5, .down = place / side + 0.5};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [OUTLINES]

TEST_CASE("A segment of a ring one point wide keeps its area under rounder ends than it is wide", "[gpu][layers]") {
    const effect_layer_region segment{
        .rectangle = {8, 8, 80, 80},
        .radii = {40, 40, 40, 40},
        .part = {},
        .arc = {0, 0.2F},
        .hole = 0.975F,
        .rounding = 6,
        .smoothness = 0,
        .range = 0,
        .growth = 0,
        .tracing = effect_layer_tracing_none,
        .first_side = 0,
        .sides = 0,
        .reserved = {}
    };
    const auto covered = std::ranges::fold_left(
        drawn(cut_to(body_of(metal_surface_properties_dielectric), segment), even({})), 0.0, [](double sum, const std::array<float, 4>& texel) static { return sum + double{texel[3]}; });
    CHECK_THAT(covered, WithinRel(std::numbers::pi * (40.0 * 40.0 - 39.0 * 39.0) * 0.2, 0.05));
}

TEST_CASE("Two circles drawn by round sides keep the ground between them open", "[gpu][layers]") {
    constexpr std::array<effect_layer_side, 6> circles{{
        {.corner = {8, 48}, .bulge = 1, .opens = 1},
        {.corner = {88, 48}, .bulge = 1, .opens = 0},
        {.corner = {8, 48}, .bulge = 0, .opens = 0},
        {.corner = {28, 48}, .bulge = 1, .opens = 1},
        {.corner = {68, 48}, .bulge = 1, .opens = 0},
        {.corner = {28, 48}, .bulge = 0, .opens = 0},
    }};
    auto ring = box(float{side});
    ring.sides = circles.size();
    auto drawing = cut_to(body_of(metal_surface_properties_dielectric), ring);
    drawing.layer.sides = circles.data();
    drawing.layer.side_count = circles.size();
    const auto picture = drawn(drawing, even({}));
    const auto covered = std::ranges::fold_left(picture, 0.0, [](double sum, const std::array<float, 4>& texel) static { return sum + double{texel[3]}; });
    CHECK_THAT(covered, WithinRel(std::numbers::pi * (40.0 * 40.0 - 20.0 * 20.0), 0.005));
    CHECK_THAT(at(picture, side / 2U, side / 2U)[3], WithinAbs(0.0, 0.001));
}

TEST_CASE("A wall runs from its shape as far as it is offset", "[gpu][layers]") {
    const auto plate = box(32);
    auto wall = effect_layer_style_wall;
    wall.offset = {24, 0};
    auto drawing = cut_to(body_of(metal_surface_properties_dielectric), plate);
    drawing.layer.styles = &wall;
    drawing.layer.body.styles = 1;
    const auto picture = drawn(drawing, even({}));
    CHECK_THAT(at(picture, 44U, side / 2U)[3], WithinAbs(1.0, 0.001));
    CHECK_THAT(at(picture, 54U, side / 2U)[3], WithinAbs(1.0, 0.001));
    CHECK_THAT(at(picture, 58U, side / 2U)[3], WithinAbs(0.0, 0.001));
}

TEST_CASE("A body in the shape of its layer is as opaque as the layer", "[gpu][layers]") {
    auto drawing = body_of(metal_surface_properties_dielectric);
    drawing.layer.body.outline.source = effect_layer_outline_source_alpha;
    const auto seen = at(drawn(drawing, even({0.25F, 0.1F, 0.05F, 0.5F})), side / 2U, side / 2U);
    CHECK_THAT(seen[3], WithinAbs(0.5, 0.001));
    CHECK_THAT(seen[0], WithinAbs(0.0, 0.001));
}

TEST_CASE("An edge that covers half a pixel holds half the color of the body, in linear light and encoded", "[gpu][layers]") {
    const auto transfer = GENERATE(shading_color_transfer_linear, shading_color_transfer_srgb);
    CAPTURE(transfer);
    auto glowing = metal_surface_properties_dielectric;
    glowing.emission = {1, 1, 1, 50};
    const auto plate = box(10.5F);
    auto drawing = cut_to(body_of(glowing), plate);
    drawing.encoding.transfer = transfer;
    const auto picture = drawn(drawing, even({}));
    const auto whole = at(picture, 5U, side / 2U);
    const auto half = at(picture, 10U, side / 2U);
    REQUIRE(whole[0] > 0.4);
    CHECK_THAT(half[3], WithinAbs(0.5, 0.01));
    CHECK_THAT(half[0], WithinRel(0.5 * whole[0], 0.02));
}

// --- [GLASS]

TEST_CASE("Smoked glass dims a white page alike in its layer and behind a clear one", "[gpu][layers]") {
    const auto smoked = pane({0.5F, 0.5F, 0.5F, 1});
    const auto within = at(drawn(smoked, even({1, 1, 1, 1})), side / 2U, side / 2U);
    const auto over = at(drawn(smoked, even({})), side / 2U, side / 2U);
    REQUIRE(within[0] < 0.6);
    CHECK_THAT(over[0] + 1.0 - over[3], WithinAbs(within[0], 0.01));
}

TEST_CASE("A pane with a rough back is clear on the page and clouds as far as it is lifted", "[gpu][layers]") {
    constexpr float radius = 10;
    constexpr float lift = 40;
    auto drawing = pane();
    drawing.layer.body.backing.roughness = effect_layer_roughness(radius, lift, drawing.layer.body.material.ior, 1);
    const auto lifted = [&](float distance) {
        drawing.layer.body.backing.distance = distance;
        return edge_width(drawing);
    };
    const double across = std::sqrt(2.0 * std::numbers::inv_pi) * 0.5 * double{radius};
    CHECK(lifted(0) < 0.1);
    CHECK_THAT(lifted(lift), WithinRel(across, 0.2));
    CHECK_THAT(lifted(2 * lift), WithinRel(2.0 * across, 0.2));
}

TEST_CASE("An edge of a letter stays sharp behind glass frosted on both faces where legibility is full", "[gpu][layers]") {
    auto drawing = pane();
    drawing.layer.body.material.roughness = 0.6F;
    drawing.layer.body.backing.roughness = 0.6F;
    drawing.layer.body.backing.distance = 40;
    drawing.layer.body.backing.contrast = {0.1F, 0.4F};
    const auto beside_edge = [&](float legibility) {
        drawing.layer.body.backing.legibility = legibility;
        const auto picture = drawn(drawing, [](std::uint32_t column, std::uint32_t) static -> std::array<float, 4> { return {column < side / 2U ? 0.0F : 1.0F, 0, 0, 1}; });
        return at(picture, side / 2U, side / 2U)[0] / at(picture, side - 1U, side / 2U)[0];
    };
    CHECK(beside_edge(0) < 0.7);
    CHECK(beside_edge(1) > 0.95);
}

TEST_CASE("Ribs on one face of a glass block bend the view across them, and crossed ribs on the other face bend it along as well", "[gpu][layers]") {
    auto drawing = pane();
    drawing.layer.body.backing.distance = 40;
    drawing.layer.body.front.pressing = ribs(0);
    const auto [across, along] = farthest_moves(drawing);
    CHECK(across > 2.0);
    CHECK(along < 0.25);
    drawing.layer.body.back.pressing = ribs(std::numbers::pi_v<float> / 2);
    const auto crossed = farthest_moves(drawing);
    CHECK(crossed[0] > 2.0);
    CHECK(crossed[1] > 2.0);
}

// --- [LIGHT]

TEST_CASE("The highlight on foil lies under its lamp and falls with the square of the distance", "[gpu][layers]") {
    const auto [across, down] = GENERATE(table<float, float>({{24.5F, 30.5F}, {70.5F, 60.5F}}));
    CAPTURE(across, down);
    const auto near = highlight(across, down, 24);
    CHECK_THAT(near.across, WithinAbs(double{across}, 1.5));
    CHECK_THAT(near.down, WithinAbs(double{down}, 1.5));
    CHECK_THAT(highlight(across, down, 48).level, WithinRel(0.25 * near.level, 0.1));
}

}
