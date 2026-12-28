#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>
#include <vector>

#include "graphics/effects/layers/body.h"
#include "graphics/effects/layers/drawing.h"
#include "graphics/effects/layers/finishes.h"
#include "graphics/effects/layers/forms.h"
#include "graphics/effects/layers/presets.h"
#include "graphics/effects/layers/regions.h"
#include "graphics/effects/layers/styles.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/textures.h"
#include "metal/operation.hpp"

namespace effects {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 96U;

struct Outline {
    effect_layer_region region;
    std::vector<effect_layer_side> sides;
    float swept;
    double area;
    double tolerance;
};

auto body_of(const metal_surface_properties& material) -> effect_layer_drawing {
    effect_layer_drawing drawing{};
    drawing.pixel = 1;
    drawing.reads = 24;
    drawing.across = metal_wrap_mode_code_clamp;
    drawing.down = metal_wrap_mode_code_clamp;
    drawing.layer.body.material = material;
    drawing.layer.body.backing = {.saturation = 1, .brightness = 1, .opacity = 1};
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

auto even(std::array<float, 4> color) {
    return [color](std::uint32_t, std::uint32_t) -> std::array<float, 4> { return color; };
}

auto page_edge(std::uint32_t column, std::uint32_t) -> std::array<float, 4> { return {column < side / 2U ? 0.0F : 1.0F, 0, 0, 1}; }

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
    const auto picture = drawn(drawing, page_edge);
    const auto level = [&](std::uint32_t column) {
        return std::ranges::fold_left(std::views::indices(side), 0.0, [&](double sum, std::uint32_t row) { return sum + at(picture, column, row)[0]; }) / double{side};
    };
    const double whole = level(side - 1U);
    return std::ranges::fold_left(std::views::indices(side), 0.0, [&](double sum, std::uint32_t column) { return sum + std::abs(level(column) / whole - (column < side / 2U ? 0.0 : 1.0)); });
}

auto beaded(std::uint32_t grades) -> effect_layer_drawing {
    auto drawing = body_of(metal_surface_properties_dielectric);
    drawing.layer.body.front.beading = {.size = 8, .share = 0.3F, .grades = grades, .contact = 1.2F, .evenness = 1, .bare = 1, .seed = 5};
    return drawing;
}

auto foiled(effect_layer_drawing drawing, const metal_light& lamp, float strength) -> std::vector<std::array<float, 4>> {
    const effect_layer_finish finish{.foil = {.grating = {.period = 1.5F, .depth = 0.1373F, .duty = 0.5F}, .hues = {0, 1}, .span = float{side}, .strength = strength, .roughness = 0.15F}};
    drawing.layer.lamps = &lamp;
    drawing.layer.body.light.lamps = 1;
    drawing.finish = &finish;
    return drawn(drawing, even({}));
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [OUTLINES]

TEST_CASE("An arc one point wide, a ring drawn by round sides and a wall swept from its plate each cover the area they enclose", "[gpu][layers]") {
    const auto outline = GENERATE(values<Outline>(
        {{.region = {.rectangle = {8, 8, 80, 80}, .radii = {40, 40, 40, 40}, .arc = {0, 0.2F}, .hole = 0.975F, .rounding = 6},
             .sides = {},
             .swept = 0,
             .area = 0.2 * std::numbers::pi * (40 * 40 - 39 * 39),
             .tolerance = 0.05},
            {.region = {.rectangle = {0, 0, float{side}, float{side}}, .sides = 6},
                .sides =
                    {{.corner = {8, 48}, .bulge = 1, .opens = 1},
                        {.corner = {88, 48}, .bulge = 1},
                        {.corner = {8, 48}},
                        {.corner = {28, 48}, .bulge = 1, .opens = 1},
                        {.corner = {68, 48}, .bulge = 1},
                        {.corner = {28, 48}}},
                .swept = 0,
                .area = std::numbers::pi * (40 * 40 - 20 * 20),
                .tolerance = 0.005},
            {.region = {.rectangle = {0, 0, 32, float{side}}}, .sides = {}, .swept = 24, .area = 56 * double{side}, .tolerance = 0.005}}));
    CAPTURE(outline.area);
    auto wall = effect_layer_style_wall;
    wall.offset = {outline.swept, 0};
    auto drawing = body_of(metal_surface_properties_dielectric);
    drawing.layer.regions = &outline.region;
    drawing.layer.sides = outline.sides.data();
    drawing.layer.side_count = static_cast<std::uint32_t>(outline.sides.size());
    drawing.layer.styles = &wall;
    drawing.layer.body.regions = 1;
    drawing.layer.body.styles = outline.swept > 0 ? 1U : 0U;
    drawing.layer.body.outline.source = effect_layer_outline_source_regions;
    const auto covered = std::ranges::fold_left(drawn(drawing, even({})), 0.0, [](double sum, const std::array<float, 4>& texel) static { return sum + double{texel[3]}; });
    CHECK_THAT(covered, WithinRel(outline.area, outline.tolerance));
}

TEST_CASE("An outline or a layer that covers half a pixel holds half the color of the body and none of the layer's, in linear light and encoded", "[gpu][layers]") {
    const auto transfer = GENERATE(shading_color_transfer_linear, shading_color_transfer_srgb);
    const auto source = GENERATE(effect_layer_outline_source_regions, effect_layer_outline_source_alpha);
    CAPTURE(transfer, source);
    const bool own = source == effect_layer_outline_source_alpha;
    auto glowing = metal_surface_properties_dielectric;
    glowing.emission = {1, 1, 1, 50};
    const effect_layer_region plate{.rectangle = {0, 0, 10.5F, float{side}}};
    auto drawing = body_of(glowing);
    drawing.encoding.transfer = transfer;
    drawing.layer.regions = &plate;
    drawing.layer.body.regions = own ? 0U : 1U;
    drawing.layer.body.outline.source = source;
    const auto picture = drawn(drawing, [own](std::uint32_t column, std::uint32_t) -> std::array<float, 4> {
        const auto cover = own ? std::clamp(10.5F - static_cast<float>(column), 0.0F, 1.0F) : 0.0F;
        return {0.5F * cover, 0.2F * cover, 0.1F * cover, cover};
    });
    const auto whole = at(picture, 5U, side / 2U);
    const auto half = at(picture, 10U, side / 2U);
    REQUIRE(whole[0] > 0.4);
    CHECK_THAT(half[3], WithinAbs(0.5, 0.01));
    CHECK_THAT(half[0], WithinRel(0.5 * whole[0], 0.02));
    CHECK_THAT(whole[2], WithinRel(whole[0], 0.01));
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
        const auto picture = drawn(drawing, page_edge);
        return at(picture, side / 2U, side / 2U)[0] / at(picture, side - 1U, side / 2U)[0];
    };
    CHECK(beside_edge(0) < 0.7);
    CHECK(beside_edge(1) > 0.95);
}

TEST_CASE("The side wall of a thick pane that leans mirrors the page beneath it", "[gpu][layers]") {
    const effect_layer_region plate{.rectangle = {0, 0, 48, float{side}}};
    auto drawing = pane();
    drawing.layer.regions = &plate;
    drawing.layer.body.regions = 1;
    drawing.layer.body.outline.source = effect_layer_outline_source_regions;
    drawing.layer.body.backing.thickness = 40;
    drawing.layer.body.lean = {0.5F, 0};
    const auto picture = drawn(drawing, [](std::uint32_t column, std::uint32_t) static -> std::array<float, 4> { return {static_cast<float>(column) + 0.5F, 0, 1, 1}; });
    const auto seen = [&](std::uint32_t column) {
        const auto texel = at(picture, column, side / 2U);
        return texel[0] / texel[2];
    };
    const double shift = seen(24) - 24.5;
    REQUIRE(shift > 5.0);
    CHECK_THAT(seen(45), WithinAbs(96 - (45.5 + shift), 0.1));
}

TEST_CASE("A hollow pane shows nothing, the last pixel, the page again or its mirror image past the edge of the page, sharp and rough", "[gpu][layers]") {
    const auto roughness = GENERATE(0.0F, 0.2F);
    CAPTURE(roughness);
    auto drawing = pane();
    drawing.layer.body.outline.dome = -10;
    drawing.layer.body.backing.thickness = 16;
    drawing.layer.body.backing.distance = 80;
    drawing.layer.body.backing.roughness = roughness;
    const auto seen = [&](metal_wrap_mode_code beyond) {
        drawing.across = beyond;
        const auto picture = drawn(drawing, [](std::uint32_t column, std::uint32_t) static -> std::array<float, 4> { return {static_cast<float>(column) + 0.5F, 0, 1, 1}; });
        return at(picture, 4U, side / 2U);
    };
    const auto place = [&](metal_wrap_mode_code beyond) {
        const auto texel = seen(beyond);
        return texel[0] / texel[2];
    };
    const double depth = place(metal_wrap_mode_code_mirror);
    REQUIRE(depth > 6);
    CHECK_THAT(place(metal_wrap_mode_code_periodic), WithinAbs(double{side} - depth, 0.5));
    CHECK_THAT(place(metal_wrap_mode_code_clamp), WithinAbs(0.5, 0.1));
    CHECK(seen(metal_wrap_mode_code_black)[3] < 0.2);
}

TEST_CASE("An opaque layer throws a shadow that fades past its sides", "[gpu][layers]") {
    constexpr float room = 24;
    auto shadow = effect_layer_style_shadow;
    shadow.color = {0, 0, 0, 1};
    shadow.radius = 12;
    shadow.offset = {0, 0};
    auto drawing = body_of(metal_surface_properties_dielectric);
    drawing.margin = {room, room, room, room};
    drawing.layer.styles = &shadow;
    drawing.layer.body.styles = 1;
    drawing.layer.body.backing.opacity = 0;
    drawing.layer.body.outline.source = effect_layer_outline_source_alpha;
    const auto picture = drawn(drawing, [](std::uint32_t column, std::uint32_t row) static -> std::array<float, 4> {
        const auto within = [](std::uint32_t place) static { return place >= 24U && place < 72U; };
        return {0, 0, 0, within(column) && within(row) ? 1.0F : 0.0F};
    });
    const auto thrown = [&](float distance) {
        const double deviation = double{shadow.radius} / effect_layer_style_deviations;
        return 0.5 * std::erfc(double{distance} / (deviation * std::numbers::sqrt2));
    };
    CHECK_THAT(at(picture, 73U, side / 2U)[3], WithinAbs(thrown(1.5F), 0.03));
    CHECK_THAT(at(picture, 79U, side / 2U)[3], WithinAbs(thrown(7.5F), 0.03));
}

// --- [DROPS]

TEST_CASE("Drops alone cover the share of a layer stated for them, whether a pixel shows each or holds many", "[gpu][layers]") {
    const auto grades = GENERATE(1U, 3U, 6U);
    CAPTURE(grades);
    const auto drawing = beaded(grades);
    const auto picture = drawn(drawing, even({}));
    const double covered = std::ranges::fold_left(picture, 0.0, [](double sum, const std::array<float, 4>& texel) static { return sum + double{texel[3]}; }) / double{side * side};
    const double each = double{drawing.layer.body.front.beading.share} / static_cast<double>(grades);
    CHECK_THAT(covered, WithinAbs(1.0 - std::pow(1.0 - each, static_cast<double>(grades)), 0.04));
}

TEST_CASE("Drops grow and dry up without a jump from one life to the next, and a loop of lives closes", "[gpu][layers]") {
    const auto living = [](float age, std::uint32_t lives) {
        auto drawing = beaded(1);
        auto& drops = drawing.layer.body.front.beading;
        drops.passing = {0.25F, 0.1F};
        drops.age = age;
        drops.lives = lives;
        drops.round = 7;
        return drawn(drawing, even({}));
    };
    const auto apart = [](const auto& first, const auto& second) {
        return std::ranges::max(std::views::zip_transform([](const auto& one, const auto& other) { return double{std::abs(one[3] - other[3])}; }, first, second));
    };
    const auto next = living(0, 5);
    CHECK_THAT(apart(living(1, 4), next), WithinAbs(0.0, 0.001));
    CHECK_THAT(apart(living(1, 6), living(0, 0)), WithinAbs(0.0, 0.001));
    CHECK(apart(living(0, 4), next) > 0.5);
}

// --- [LIGHT]

TEST_CASE("The highlight on foil lies under its lamp and falls with the square of the distance", "[gpu][layers]") {
    const auto [across, down] = GENERATE(table<float, float>({{24.5F, 30.5F}, {70.5F, 60.5F}}));
    CAPTURE(across, down);
    auto foil = metal_surface_properties_dielectric;
    foil.conductor = {0.9F, 0.9F, 0.9F, 1};
    foil.roughness = 0.6F;
    const auto lit_from = [&](float height) {
        const metal_light lamp{.shape = metal_light_shape_sphere, .center = {across, -down, height}, .across = {2, 0, 0}, .up = {0, 2, 0}, .radiance = {100, 100, 100}};
        auto drawing = body_of(foil);
        drawing.layer.lamps = &lamp;
        drawing.layer.body.light.lamps = 1;
        return drawn(drawing, even({}));
    };
    const auto red = [](const std::array<float, 4>& texel) static { return double{texel[0]}; };
    const auto near = lit_from(24);
    const auto brightest = std::ranges::max_element(near, {}, red);
    const auto place = static_cast<std::uint32_t>(brightest - near.begin());
    CHECK_THAT(place % side + 0.5, WithinAbs(double{across}, 1.5));
    CHECK_THAT(place / side + 0.5, WithinAbs(double{down}, 1.5));
    CHECK_THAT(std::ranges::max(lit_from(48) | std::views::transform(red)), WithinRel(0.25 * red(*brightest), 0.1));
}

TEST_CASE("A long lamp blurs the rainbow of foil across the grooves and not along them", "[gpu][layers]") {
    auto bare = body_of(metal_surface_properties_dielectric);
    bare.layer.body.backing.opacity = 0;
    const auto red_shares = [&](metal_light_shape shape, packed_float3 across) {
        const metal_light lamp{.shape = shape, .center = {float{side} / 2, -float{side} / 2 - 0.5F, 60}, .across = across, .up = {0, 0, 0.5F}, .radiance = {1e5F, 1e5F, 1e5F}};
        const auto picture = foiled(bare, lamp, 1);
        const auto share = [&](std::uint32_t column) {
            const auto seen = at(picture, column, side / 2U);
            return seen[0] / (seen[0] + seen[1] + seen[2]);
        };
        return std::array{share(67), share(77)};
    };
    const auto small = red_shares(metal_light_shape_sphere, {0.5F, 0, 0});
    const auto along = red_shares(metal_light_shape_tube, {0, 30, 0});
    const auto across = red_shares(metal_light_shape_tube, {30, 0, 0});
    CHECK_THAT(along[0], WithinAbs(small[0], 0.03));
    CHECK_THAT(along[1], WithinAbs(small[1], 0.03));
    CHECK(std::abs(across[1] - across[0]) < 0.5 * std::abs(small[1] - small[0]));
}

TEST_CASE("Foil takes from the paper beneath it the light its grooves send aside", "[gpu][layers]") {
    const metal_light lamp{.shape = metal_light_shape_distant, .center = {0, 0, 1}, .angular_radius = 0.01F, .radiance = {1e4F, 1e4F, 1e4F}};
    auto paper = metal_surface_properties_dielectric;
    paper.roughness = 1;
    const auto green = [&](float strength) { return at(foiled(body_of(paper), lamp, strength), side / 2U, side / 2U)[1]; };
    CHECK_THAT(green(0.5F), WithinRel(0.5 * green(0), 0.02));
}

}
