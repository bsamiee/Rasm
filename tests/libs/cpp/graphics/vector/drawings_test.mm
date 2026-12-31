#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <numbers>
#include <numeric>
#include <ranges>
#include <span>
#include <string_view>
#include <vector>

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <simd/simd.h>

#include "data/parameters/vectors.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/textures.h"
#include "graphics/vector/canvas.hxx"
#include "graphics/vector/drawings.h"
#include "graphics/vector/paints.h"
#include "graphics/vector/paths.h"
#include "graphics/vector/picture.h"
#include "metal/buffer.hxx"
#include "metal/drawing.hxx"
#include "testing/tolerance.hxx"

namespace {

using Catch::Matchers::RangeEquals;
using test::Tolerance;
using test::vector::Canvas;
using test::vector::Drawing;
using test::vector::Outline;
using test::vector::unmoved;

// --- [VALUES] --------------------------------------------------------------------------

constexpr Tolerance exact{.absolute = 1e-5};
constexpr Tolerance sampled{.absolute = 0.04};

// --- [TYPES] ---------------------------------------------------------------------------

struct Filled {
    std::string_view name;
    Outline outline;
    vector_fill_rule rule;
    std::vector<simd_double2> boundary;
};

struct Bounded {
    std::string_view name;
    std::function<void(Drawing&)> draw;
    std::function<double(simd_double2)> depth;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto overlap = [](float pixel, float start, float end) static { return std::max(0.0F, std::min(pixel + 1, end) - std::max(pixel, start)); };

auto cubic_at(const std::array<simd_double2, 4>& controls, double t) -> simd_double2 {
    const double left = 1 - t;
    return left * left * left * controls[0] + 3 * left * left * t * controls[1] + 3 * left * t * t * controls[2] + t * t * t * controls[3];
}

auto traced(const std::array<simd_double2, 4>& controls) -> std::vector<simd_double2> {
    constexpr int steps = 384;
    return std::views::indices(steps + 1) | std::views::transform([&](int step) { return cubic_at(controls, static_cast<double>(step) / steps); }) | std::ranges::to<std::vector>();
}

auto wound(std::span<const simd_double2> line, vector_fill_rule rule) {
    return [line, rule](simd_double2 at) {
        const auto crossed = line | std::views::adjacent_transform<2>([at](simd_double2 start, simd_double2 end) {
            const int direction = (end.y > at.y) - (start.y > at.y);
            return direction != 0 && start.x + (at.y - start.y) / (end.y - start.y) * (end.x - start.x) < at.x ? direction : 0;
        });
        const auto winding = std::ranges::fold_left(crossed, 0, std::plus{});
        return rule == vector_fill_rule_even_odd ? winding % 2 != 0 : winding != 0;
    };
}

auto from_segment(simd_double2 at, simd_double2 start, simd_double2 end) -> double {
    const simd_double2 along = end - start;
    return simd_distance(at, start + std::clamp(simd_dot(at - start, along) / simd_length_squared(along), 0.0, 1.0) * along);
}

template <auto Output = &vector_results::color>
auto rendered(const Drawing& drawing) {
    @autoreleasepool {
        const auto& [width, height] = drawing.view.extent;
        const Canvas canvas{width, height};
        const auto picture = canvas.prepared(drawing);
        const auto target = canvas.target();
        vector_results results{};
        results.*Output = target;
        Canvas::draw(*picture, results);
        return test::metal::texels(target);
    }
}

template <int Side = 32>
auto share_of(simd_double2 corner, const auto& inside) -> double {
    const auto inked = std::ranges::count_if(std::views::indices(Side * Side), [&](int sample) {
        const int lane = sample / Side;
        return inside(corner + simd_double2{sample % Side + 0.5, lane + 0.5} / double{Side});
    });
    return static_cast<double>(inked) / (Side * Side);
}

template <int Side = 32>
auto check_alpha(const Drawing& drawing, const auto& inside, Tolerance tolerance = sampled) -> void {
    const auto& [width, height] = drawing.view.extent;
    const auto alpha = rendered(drawing) | std::views::elements<3>;
    const auto expected = test::metal::sampled(width, height, [&](std::uint32_t x, std::uint32_t y) { return share_of<Side>(simd_double2{static_cast<double>(x), static_cast<double>(y)}, inside); });
    CHECK_THAT(alpha, RangeEquals(expected, tolerance));
}

auto check_colors(const Drawing& drawing, const auto& color, Tolerance tolerance = exact) -> void {
    const auto& [width, height] = drawing.view.extent;
    const auto expected = test::metal::sampled(width, height, [&](std::uint32_t x, std::uint32_t y) { return color(static_cast<float>(x), static_cast<float>(y)); });
    CHECK_THAT(rendered(drawing) | std::views::join, RangeEquals(expected | std::views::join, tolerance));
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto painted(std::uint32_t width, std::uint32_t height, vector_paint ink) -> Drawing {
    ink.tint = {1, 1, 1, 1};
    ink.mixing = shading_color_mixing_linear;
    Drawing drawing{width, height};
    drawing.draw(Outline::rectangle(0, 0, width, height), Drawing::append(drawing.paints, ink));
    return drawing;
}

auto fills() -> std::vector<Filled> {
    constexpr std::array<simd_double2, 4> loop{{{6.3, 4.2}, {58.1, 12.7}, {9.4, 61.6}, {6.3, 4.2}}};
    const auto star = std::views::indices(6) | std::views::transform([](int at) static {
        const double turn = at * 4 * std::numbers::pi / 5 + 0.3;
        return simd_double2{24.3 + 21 * std::cos(turn), 23.6 + 21 * std::sin(turn)};
    }) | std::ranges::to<std::vector>();
    const auto starred = [&](vector_fill_rule rule) { return Filled{.name = "star", .outline = Outline::line(std::span{star}.first(5U), true), .rule = rule, .boundary = star}; };
    return {
        starred(vector_fill_rule_nonzero),
        starred(vector_fill_rule_even_odd),
        {.name = "one curve that ends where it starts", .outline = Outline::cubic(loop), .rule = vector_fill_rule_nonzero, .boundary = traced(loop)}
    };
}

auto bounded_drawings() -> std::vector<Bounded> {
    constexpr simd_double2 center{24, 23};
    constexpr double reach = 17;
    constexpr double half_width = 4;
    const simd_double2 across{std::cos(0.42), std::sin(0.42)};
    const simd_double2 down{-across.y, across.x};
    const auto boxes = [](Drawing& drawing) static {
        const auto ink = drawing.solid({1, 1, 1, 0.5F});
        drawing.group({.clip = drawing.path(Outline::rectangle(8, 6, 32, 34))}, [&] {
            drawing.draw(Outline::rectangle(2, 10, 14, 20), ink);
            drawing.draw(Outline::rectangle(16, 10, 36, 20), ink);
            drawing.draw(Outline::rectangle(12, 14, 8, 8), ink);
        });
    };
    const auto cross = [=](Drawing& drawing) {
        const auto arm = [=](simd_double2 way) { return Outline::line(std::array{center - reach * way, center + reach * way}); };
        drawing.stroke(arm(across) + arm(down), drawing.solid(), {.width = 2 * static_cast<float>(half_width), .start = {.cap = vector_cap_round}, .end = {.cap = vector_cap_round}});
    };
    return {
        {.name = "boxes that overlap in a clip",
            .draw = boxes,
            .depth =
                [](simd_double2 at) static {
                    const simd_double2 beyond = simd_max(simd_double2{8, 10} - at, at - simd_double2{40, 30});
                    return simd_length(simd_max(beyond, simd_double2{0, 0})) + std::min(simd_reduce_max(beyond), 0.0);
                }},
        {.name = "strokes that cross", .draw = cross, .depth = [=](simd_double2 at) {
             const simd_double2 from = simd_abs(simd_double2{simd_dot(at - center, across), simd_dot(at - center, down)});
             const double along = simd_reduce_max(from);
             const double aside = simd_reduce_min(from);
             return along < half_width ? -std::hypot(half_width - along, half_width - aside) : std::hypot(std::max(along - reach, 0.0), aside) - half_width;
         }}
    };
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [OUTLINES]

TEST_CASE("Fill and stroke share the exact area their edges cut from a pixel", "[native][gpu][vector]") {
    const float width = GENERATE(0.25F, 1.0F, 3.0F);
    const float edge = GENERATE(2.0F, 2.25F, 2.5F);
    CAPTURE(width, edge);
    Drawing drawing{13U, 16U, simd_float4{0, 0, 1, 0.25F}};
    const auto box = drawing.path(Outline::rectangle(static_cast<double>(edge), 4, 8, 8));
    drawing.draw(box, drawing.solid({1, 0, 0, 0.5F}));
    drawing.stroke(box, drawing.solid({0, 1, 0, 0.5F}), {.width = width, .miter_limit = 4});
    const auto pixels = rendered(drawing);
    std::ranges::for_each(std::views::indices(6UZ), [&](std::size_t column) {
        const auto left = static_cast<float>(column);
        const float green = 0.5F * overlap(left, edge - width / 2, edge + width / 2);
        const float red = 0.5F * std::clamp(left + 1 - edge, 0.0F, 1.0F) - 0.25F * overlap(left, edge, edge + width / 2);
        const float blue = (1 - red - green) / 4;
        CAPTURE(column);
        CHECK_THAT(pixels[8UZ * drawing.view.extent[0] + column], RangeEquals(std::array{red, green, blue, red + green + blue}, Tolerance{.absolute = 0.024}));
    });
}

TEST_CASE("A fill covers what its rule says of its outline", "[gpu][vector]") {
    const auto [name, outline, rule, boundary] = GENERATE(from_range(fills()));
    CAPTURE(name, rule);
    Drawing drawing{48U, 48U};
    drawing.draw(outline, drawing.solid()).fill_rule = rule;
    check_alpha(drawing, wound(boundary, rule));
}

// --- [STROKES]

TEST_CASE("A path drawn over itself is covered once, level runs included", "[native][gpu][vector]") {
    constexpr std::array<simd_double2, 4> bend{{{2, 7.1}, {11.4, 8.47}, {20, 8.47}, {29, 12}}};
    Drawing drawing{32U, 16U};
    drawing.stroke(Outline::line(bend) + Outline::line(bend), drawing.solid(), {.width = 2.2F, .start = {.cap = vector_cap_round}, .end = {.cap = vector_cap_round}, .join = vector_join_round});
    check_alpha(drawing, [&](simd_double2 at) {
        return std::ranges::contains(bend | std::views::adjacent_transform<2>([at](simd_double2 start, simd_double2 end) { return from_segment(at, start, end) <= 1.1; }), true);
    });
}

TEST_CASE("Strokes set to one side of a sharp outline fill the band between it and its parallel", "[native][gpu][vector]") {
    const double side = GENERATE(1.0, -1.0);
    CAPTURE(side);
    constexpr std::array<simd_double2, 3> corners{{{4.3, 5.2}, {59.6, 9.1}, {8.7, 30.4}}};
    Drawing drawing{72U, 40U};
    drawing.stroke(Outline::line(corners, true), drawing.solid(), {.width = 5, .miter_limit = 10, .tip = {.offset = 2.5F * static_cast<float>(side)}});
    const auto normals = std::views::indices(corners.size()) | std::views::transform([&](std::size_t index) {
        const simd_double2 along = simd_normalize(corners[(index + 1U) % corners.size()] - corners[index]);
        return simd_double2{-along.y, along.x};
    }) | std::ranges::to<std::vector>();
    check_alpha(drawing, [&](simd_double2 at) {
        const double depth = side * std::ranges::min(std::views::zip_transform([at](simd_double2 start, simd_double2 normal) { return simd_dot(at - start, normal); }, corners, normals));
        return depth >= 0 && depth <= 5;
    });
}

TEST_CASE("Dashes keep their arc length around a circle", "[native][gpu][vector]") {
    constexpr simd_double2 center{24.3, 23.8};
    constexpr double radius = 20;
    constexpr double periods = 12;
    constexpr double period = 2 * std::numbers::pi * radius / periods;
    Drawing drawing{48U, 48U};
    drawing.stroke(Outline::circle(center, radius), drawing.solid(), {.width = 5}, {static_cast<float>(period * 0.6), static_cast<float>(period * 0.4)});
    check_alpha(
        drawing,
        [&](simd_double2 at) {
            const simd_double2 from = at - center;
            const double phase = periods * (std::atan2(from.y, from.x) / (2 * std::numbers::pi));
            return std::abs(simd_length(from) - radius) <= 2.5 && phase - std::floor(phase) < 0.6;
        },
        Tolerance{.absolute = 0.05});
}

TEST_CASE("Dashes follow arc length along a curve, drawing nothing where only its hull is in view", "[native][gpu][vector]") {
    const auto controls =
        GENERATE(values<std::array<simd_double2, 4>>({{{{-30, 40}, {-30, -30}, {-30, -30}, {40, -30}}}, {{{-6, 64}, {-6, -6}, {-6, -6}, {64, -6}}}, {{{2, 8}, {4, 8}, {6, 8}, {62, 8}}}}));
    constexpr double on = 5;
    constexpr double off = 3;
    CAPTURE(controls[0].x, controls[0].y);
    Drawing drawing{64U, 48U};
    drawing.stroke(Outline::cubic(controls), drawing.solid(), {.width = 3}, {static_cast<float>(on), static_cast<float>(off)});
    const auto line = traced(controls);
    const auto pieces = line | std::views::adjacent_transform<2>([](simd_double2 one, simd_double2 other) static { return simd_distance(one, other); });
    std::vector<double> traveled(line.size());
    std::partial_sum(pieces.begin(), pieces.end(), std::next(traveled.begin()));
    check_alpha<8>(
        drawing,
        [&](simd_double2 at) {
            const auto near = static_cast<std::size_t>(std::ranges::min_element(line, {}, [at](simd_double2 point) { return simd_distance_squared(at, point); }) - line.begin());
            const simd_double2 way = simd_normalize(line[std::min(near + 1U, line.size() - 1U)] - line[near - std::min(near, 1UZ)]);
            const simd_double2 from = at - line[near];
            const double along = traveled[near] + simd_dot(from, way);
            return along >= 0 && along <= traveled.back() && std::abs(way.x * from.y - way.y * from.x) <= 1.5 && std::fmod(along, on + off) < on;
        },
        Tolerance{.absolute = 0.08});
}

TEST_CASE("Dashes of no length leave a round dot at every period, corners included", "[native][gpu][vector]") {
    Drawing drawing{24U, 24U};
    drawing.stroke(Outline::rectangle(6, 6, 12, 12), drawing.solid(), {.width = 3, .start = {.cap = vector_cap_round}, .end = {.cap = vector_cap_round}}, {0, 6});
    check_alpha(drawing, [](simd_double2 at) static {
        return std::ranges::any_of(std::views::indices(9), [at](int dot) {
            const int row = dot / 3;
            return dot != 4 && simd_distance(at, simd_double2{6.0 + 6 * (dot % 3), 6.0 + 6 * row}) <= 1.5;
        });
    });
}

// --- [GROUPS]

TEST_CASE("Overlapping shapes give the formulas of ISO 32000 in each kind of group", "[native][gpu][vector]") {
    struct Element {
        simd_double4 box;
        simd_double3 color;
        double opacity;
    };

    const bool isolated = GENERATE(false, true);
    const bool knockout = GENERATE(false, true);
    CAPTURE(isolated, knockout);
    constexpr double group_opacity = 0.75;
    constexpr simd_double3 page{0.8, 0.6, 0.4};
    const std::array<Element, 4> elements{{
        {.box = {2, 2, 9, 9}, .color = {1, 0.5, 0.25}, .opacity = 0.5},
        {.box = {5, 1, 9, 6}, .color = {0.25, 1, 0.5}, .opacity = 0.8},
        {.box = {1, 6, 12, 5}, .color = {0.5, 0.25, 1}, .opacity = 0.6},
        {.box = {7, 4, 6, 10}, .color = {0.9, 0.9, 0.2}, .opacity = 1.0},
    }};
    Drawing drawing{16U, 16U, simd_make_float4(simd_float(page), 1)};
    drawing
        .group({.clip = vector_none, .knockout = knockout ? vector_knockout_on : vector_knockout_off, .isolated = static_cast<std::uint16_t>(isolated)},
            [&] {
                std::ranges::for_each(elements, [&](const Element& element) {
                    const auto [box, tone, opacity] = element;
                    drawing.draw(Outline::rectangle(box.x, box.y, box.z, box.w), drawing.solid(simd_make_float4(simd_float(tone), static_cast<float>(opacity))), shading_blend_mode_multiply);
                });
            })
        .opacity = static_cast<float>(group_opacity);
    const simd_double4 initial = isolated ? simd_double4{} : simd_make_double4(page, 1);
    check_colors(drawing, [&](float x, float y) {
        const simd_double2 at{static_cast<double>(x) + 0.5, static_cast<double>(y) + 0.5};
        const auto covers = [at](const Element& element) { return simd_all((at > element.box.xy) & (at < element.box.xy + element.box.zw)); };
        const auto group = std::ranges::fold_left(elements | std::views::filter(covers), initial, [&](simd_double4 held, const Element& element) {
            const auto behind = knockout ? initial : held;
            const simd_double3 mixed = element.color * (1 - behind.w + behind.xyz);
            return (1 - element.opacity) * behind + element.opacity * simd_make_double4(mixed, 1);
        });
        const simd_float3 result = simd_float((1 - group_opacity * group.w) * page + group_opacity * group.xyz);
        return std::array{result.x, result.y, result.z, 1.0F};
    });
}

TEST_CASE("A mask of colors weighs them as PDF, as CSS or as its group says", "[native][gpu][vector]") {
    struct Weighed {
        simd_double3 share;
        packed_float3 weights;
        vector_mask_source source;
        bool light;
    };

    const auto [share, weights, source, light] = GENERATE(values<Weighed>(
        {{{0.3, 0.59, 0.11}, {.x = 0, .y = 0, .z = 0}, vector_mask_source_luminosity, false},
            {{0.2126, 0.7152, 0.0722}, {.x = 0, .y = 0, .z = 0}, vector_mask_source_luminance, true},
            {{1, 0, 0}, {.x = 1, .y = 0, .z = 0}, vector_mask_source_luminosity, false},
            {{0, 0.5, 0.5}, {.x = 0, .y = 0.5F, .z = 0.5F}, vector_mask_source_luminance, true}}));
    CAPTURE(source, weights.x, weights.y);
    constexpr simd_double3 color{0.2, 0.6, 0.9};
    const auto linear = [](double encoded) static { return encoded > 0.04045 ? std::pow((encoded + 0.055) / 1.055, 2.4) : encoded / 12.92; };
    const auto expected = static_cast<float>(0.5 * simd_dot(share, light ? simd_double3{linear(color.x), linear(color.y), linear(color.z)} : color));
    Drawing drawing{16U, 16U};
    drawing.encoding = {.primaries = shading_color_primaries_rec709, .transfer = shading_color_transfer_srgb};
    const auto sheet = drawing.path(Outline::rectangle(0, 0, 16, 16));
    drawing.group({.clip = vector_none, .mask_source = source, .mask_count = 1U, .mask_weights = weights}, [&] {
        drawing.draw(sheet, drawing.solid(simd_make_float4(simd_float(color), 0.5F)));
        drawing.draw(sheet, drawing.solid());
    });
    check_colors(drawing, [=](float, float) { return std::array{expected, expected, expected, expected}; }, Tolerance{.absolute = 1e-4});
}

TEST_CASE("Masks multiply their opacity over the area all shapes share", "[native][gpu][vector]") {
    const float opacity = GENERATE(0.0F, 0.375F, 1.0F);
    CAPTURE(opacity);
    Drawing drawing{12U, 8U, simd_float4{0, 0, 1, 0.25F}};
    drawing.group({.clip = vector_none, .mask_count = 3U}, [&] {
        drawing.group({.clip = vector_none, .mask_count = 1U}, [&] {
            drawing.draw(Outline::rectangle(0, 1.25, 12, 4), drawing.solid({1, 1, 1, 0.5F}));
            drawing.draw(Outline::rectangle(2.25, 0, 6, 8), drawing.solid({1, 1, 1, opacity}));
        });
        drawing.draw(Outline::rectangle(0, 0, 12, 8), drawing.solid({1, 0, 0, 0.5F}));
    });
    check_colors(
        drawing,
        [=](float x, float y) {
            const float red = 0.25F * opacity * overlap(x, 2.25F, 8.25F) * overlap(y, 1.25F, 5.25F);
            return std::array{red, 0.0F, (1 - red) / 4, red + (1 - red) / 4};
        },
        Tolerance{.absolute = 0.012});
}

TEST_CASE("Shapes show nothing in tiles their mask surrounds without reaching", "[native][gpu][vector]") {
    Drawing drawing{40U, 40U};
    const auto ink = drawing.solid();
    drawing.group({.clip = vector_none, .mask_count = 1U}, [&] {
        drawing.draw(Outline::line(std::array{simd_double2{0, 0}, simd_double2{40, 40}, simd_double2{0, 40}}, true), ink);
        drawing.draw(Outline::rectangle(0, 0, 40, 40), ink);
    });
    check_colors(
        drawing,
        [](float x, float y) static {
            const float share = std::clamp(y - x + 0.5F, 0.0F, 1.0F);
            return std::array{share, share, share, share};
        },
        Tolerance{.absolute = 0.012});
}

TEST_CASE("Strokes stay above an opaque layer in tiles their fill leaves empty", "[native][gpu][vector]") {
    Drawing drawing{40U, 24U};
    drawing.draw(Outline::rectangle(0, 0, 40, 24), drawing.solid({0, 0, 1, 1}));
    const auto box = drawing.path(Outline::rectangle(16, 8, 8, 8));
    drawing.draw(box, drawing.solid({1, 0, 0, 1}));
    drawing.stroke(box, drawing.solid({0, 1, 0, 1}), {.width = 4, .miter_limit = 4});
    check_colors(drawing, [](float x, float y) static {
        const auto within = [=](float margin) { return x >= 16 - margin && x < 24 + margin && y >= 8 - margin && y < 16 + margin; };
        return within(-2) ? std::array<float, 4>{1, 0, 0, 1} : within(2) ? std::array<float, 4>{0, 1, 0, 1} : std::array<float, 4>{0, 0, 1, 1};
    });
}

TEST_CASE("Painter order holds past the shapes of one group, the steps of one dispatch and tiles an opaque shape hides", "[native][gpu][vector]") {
    constexpr std::uint32_t strong = 33;
    const auto layers = GENERATE(31U, 33U, 16'384U);
    CAPTURE(layers);
    const auto level = [](std::uint32_t layer) static { return static_cast<float>(layer * 37U % 101U) / 100.0F; };
    const auto opacity = [](std::uint32_t layer) static { return layer >= strong ? 0x1p-10F : layer % 3U == 0U ? 1.0F : 0.5F; };
    const auto corner = [](std::uint32_t layer) static { return simd_float2{static_cast<float>(layer * 11U % 40U), static_cast<float>(layer * 7U % 24U)}; };
    Drawing drawing{45U, 29U, simd_float4{0, 0, 0, 1}};
    std::ranges::for_each(std::views::indices(layers), [&](std::uint32_t layer) {
        const auto at = simd_double(corner(layer));
        const auto grey = level(layer);
        drawing.draw(Outline::rectangle(at.x, at.y, 32, 24), drawing.solid({grey, grey, grey, opacity(layer)}));
    });
    check_colors(
        drawing,
        [&](float x, float y) {
            const auto value = static_cast<float>(std::ranges::fold_left(std::views::indices(layers), 0.0, [&](double under, std::uint32_t layer) {
                const simd_float2 from = simd_float2{x, y} - corner(layer);
                const bool inside = from.x >= 0 && from.x < 32 && from.y >= 0 && from.y < 24;
                return inside ? std::lerp(under, static_cast<double>(level(layer)), static_cast<double>(opacity(layer))) : under;
            }));
            return std::array{value, value, value, 1.0F};
        },
        Tolerance{.absolute = 1e-5 + 0x1p-24 * layers});
}

TEST_CASE("Dissolve shows whole ink or the untouched page, at the rate of its opacity", "[native][gpu][vector]") {
    Drawing drawing{64U, 64U, simd_float4{0, 0, 1, 1}};
    drawing.draw(Outline::rectangle(0, 0, 64, 64), drawing.solid({1, 0, 0, 0.25F}), shading_blend_mode_dissolve);
    const auto pixels = rendered(drawing);
    const auto marked = std::ranges::count(pixels, std::array<float, 4>{1, 0, 0, 1});
    CHECK(marked + std::ranges::count(pixels, std::array<float, 4>{0, 0, 1, 1}) == std::ssize(pixels));
    CHECK(std::abs(marked - 1024) <= 139);
}

// --- [PAINTS]

TEST_CASE("Radial gradients take the larger circle through each point, focus inside or outside", "[native][gpu][vector]") {
    constexpr double unit = 0.0625;
    constexpr double least = 0.1;
    constexpr double growth = 1 - least;
    const auto focus = GENERATE(simd_double2{0, 0}, simd_double2{0.6, 0.3}, simd_double2{1.8, 0.3});
    CAPTURE(focus.x);
    auto drawing = painted(40U,
        40U,
        {.frame = {.rows = {{static_cast<float>(unit), 0}, {0, static_cast<float>(unit)}, {-1.25F, -1.25F}}},
            .focal_point = {static_cast<float>(focus.x), static_cast<float>(focus.y)},
            .focal_radius = static_cast<float>(least),
            .count = 2U,
            .across = shading_texture_wrap_clamp,
            .kind = vector_paint_kind_radial});
    drawing.stops = {{.color = {0, 0, 0, 1}, .position = 0}, {.color = {1, 1, 1, 1}, .position = 1}};
    test::metal::each_texel(rendered(drawing), drawing.view.extent[0], [&](std::uint32_t x, std::uint32_t y, const auto& pixel) {
        const simd_double2 at = (simd_double2{static_cast<double>(x), static_cast<double>(y)} + 0.5) * unit - 1.25;
        const auto beside = [&](double t) { return std::abs(simd_distance(at, focus * (1 - t)) - (least + t * growth)) < unit; };
        const double square = simd_length_squared(focus) - growth * growth;
        const double half = simd_dot(at - focus, focus) - least * growth;
        const double apart = half * half - square * (simd_length_squared(at - focus) - least * least);
        const double turn = std::sqrt(std::max(apart, 0.0));
        const double larger = std::max((-half - turn) / square, (-half + turn) / square);
        const double radius = least + larger * growth;
        const bool met = apart > 0 && radius > 0;
        const bool settled = !beside(0) && !beside(1) && std::abs(apart) > 0.2 && std::abs(radius) > unit;
        CAPTURE(x, y, larger, pixel[0], pixel[3]);
        CHECK((!settled || exact(pixel[3], met ? 1.0F : 0.0F)));
        CHECK((!settled || !met || std::abs(static_cast<double>(pixel[0]) - std::clamp(larger, 0.0, 1.0)) * turn / radius < 0.01));
    });
}

TEST_CASE("Gradients average a hard stop and the seam of a turn over the pixels they cross", "[native][gpu][vector]") {
    struct Edged {
        std::vector<vector_stop> stops;
        packed_float3x2 frame;
        std::array<float, 3> levels;
        vector_paint_kind kind;
    };

    constexpr auto grey = [](float level, float position) static { return vector_stop{.color = {level, level, level, 1}, .position = position}; };
    const auto [stops, frame, levels, kind] = GENERATE_COPY(values<Edged>(
        {{{grey(0, 0), grey(0, 0.5F), grey(1, 0.5F), grey(1, 1)}, {.rows = {{0, 0}, {1 / 16.5F, 0}, {0, 0}}}, {0, 0.75F, 1}, vector_paint_kind_linear},
            {{grey(0, 0), grey(1, 1)}, {.rows = {{1, 0}, {0, 1}, {0, -8.25F}}}, {1, 0.25F, 0}, vector_paint_kind_conic}}));
    CAPTURE(kind);
    auto drawing = painted(64U, 16U, {.frame = frame, .sweep = 1, .count = static_cast<std::uint32_t>(stops.size()), .across = shading_texture_wrap_clamp, .kind = kind});
    drawing.stops = stops;
    const auto width = drawing.view.extent[0];
    const auto column = rendered(drawing) | std::views::drop(8U * width - 1U) | std::views::stride(width) | std::views::take(levels.size()) | std::views::elements<0>;
    CHECK_THAT(column, RangeEquals(levels, Tolerance{.absolute = 0.01}));
}

TEST_CASE("Mesh gradients return the color of the patch point under each pixel", "[native][gpu][vector]") {
    constexpr std::array<simd_float2, 4> corners{{{2, 3}, {30, 1}, {4, 29}, {27, 31}}};
    constexpr simd_float2 bulge{3, 5};
    const auto point = [&](std::size_t index) {
        const simd_float2 along = (corners[index | 1U] - corners[index & 2U]) / 3 + bulge;
        const simd_float2 down = (corners[index | 2U] - corners[index & 1U]) / 3;
        return vector_mesh_point{
            .position = corners[index],
            .leading = corners[index] - along,
            .top = corners[index] - down,
            .trailing = corners[index] + along,
            .bottom = corners[index] + down,
            .color = {static_cast<float>(index & 1U), static_cast<float>(index >> 1U), 0, 1}
        };
    };
    auto drawing = painted(32U, 32U, {.frame = unmoved, .count = 4U, .across = shading_texture_wrap_clamp, .kind = vector_paint_kind_mesh, .columns = 2U});
    drawing.mesh = {point(0), point(1), point(2), point(3)};
    const auto pixels = rendered(drawing);
    const auto& mesh = drawing.mesh;
    const auto surface = [&](double u, double v) {
        const auto boundary = [&](std::size_t from, std::size_t to, auto first, auto last, double t) {
            return cubic_at({simd_double(mesh[from].position), simd_double(mesh[from].*first), simd_double(mesh[to].*last), simd_double(mesh[to].position)}, t);
        };
        const auto edge = [&](std::size_t from) { return boundary(from, from + 1U, &vector_mesh_point::trailing, &vector_mesh_point::leading, u); };
        const auto side = [&](std::size_t from) { return boundary(from, from + 2U, &vector_mesh_point::bottom, &vector_mesh_point::top, v); };
        const auto flat = simd_mix(
            simd_mix(simd_double(corners[0]), simd_double(corners[1]), simd_double2{u, u}), simd_mix(simd_double(corners[2]), simd_double(corners[3]), simd_double2{u, u}), simd_double2{v, v});
        return edge(0) * (1 - v) + edge(2) * v + side(0) * (1 - u) + side(1) * u - flat;
    };
    std::ranges::for_each(std::views::indices(256), [&](int at) {
        const int x = 8 + at % 16;
        const int y = 8 + at / 16;
        const auto& color = pixels[static_cast<std::size_t>(y) * drawing.view.extent[0] + static_cast<std::size_t>(x)];
        CAPTURE(x, y, color[0], color[1]);
        CHECK(simd_distance(surface(static_cast<double>(color[0]), static_cast<double>(color[1])), simd_double2{x + 0.5, y + 0.5}) < 0.01);
    });
}

// --- [RESULTS]

TEST_CASE("Distance, direction and coverage are those of the outline all nodes leave together", "[native][gpu][vector]") {
    constexpr std::uint32_t side = 48;
    constexpr double reach = 24;
    const auto [name, draw, depth] = GENERATE(from_range(bounded_drawings()));
    CAPTURE(name);
    Drawing drawing{side, side};
    draw(drawing);
    drawing.view.spread = static_cast<float>(reach);
    test::metal::each_texel(rendered<&vector_results::distance>(drawing), side, [&](std::uint32_t x, std::uint32_t y, const auto& pixel) {
        const simd_double2 corner{static_cast<double>(x), static_cast<double>(y)};
        const auto [away, right, down, covered] = pixel;
        const simd_double4 found = simd_double(simd_float4{away, right, down, covered});
        const double expected = depth(corner + 0.5);
        CAPTURE(corner.x, corner.y, found.x, expected);
        CHECK(std::abs(found.x - std::clamp(expected, -reach, reach)) < 0.02);
        CHECK(std::abs(found.w - share_of(corner, [&](simd_double2 at) { return depth(at) < 0; })) < 0.04);
        CHECK((std::abs(expected) > reach - 0.1 || std::abs(depth(corner + 0.5 - found.x * found.yz)) < 0.03));
    });
}

}
