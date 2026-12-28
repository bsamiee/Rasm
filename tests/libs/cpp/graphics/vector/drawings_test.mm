#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <simd/simd.h>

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
#include <utility>
#include <vector>

#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "graphics/vector/drawing.hpp"
#include "graphics/vector/drawings.h"
#include "graphics/vector/paints.h"
#include "graphics/vector/paths.h"
#include "graphics/vector/picture.h"
#include "metal/buffer.hpp"
#include "testing/tolerance.hpp"

namespace {

using Catch::Matchers::RangeEquals;
using test::Tolerance;
using test::vector::Canvas;
using test::vector::cubic_at;
using test::vector::Drawing;
using test::vector::Outline;
using test::vector::rendered;
using test::vector::unmoved;

// --- [VALUES] --------------------------------------------------------------------------

constexpr Tolerance exact{.absolute = 1e-5};
constexpr Tolerance sampled{.absolute = 0.04};

// --- [TYPES] ---------------------------------------------------------------------------

struct Filled {
    std::string_view name;
    Outline outline;
    vector_fill_rule rule;
    std::function<bool(simd_double2)> inside;
};

struct Dashed {
    std::string_view name;
    Outline outline;
    std::function<simd_double2(double)> place;
    std::vector<float> dashes{5, 3};
    float phase{};
    vector_width_space space{vector_width_space_path};
    metal_packed_float3x3 scene{.c0 = {.x = 1, .y = 0, .z = 0}, .c1 = {.x = 0, .y = 1, .z = 0}, .c2 = {.x = 0, .y = 0, .z = 1}};
};

struct Bounded {
    std::string_view name;
    std::function<void(Drawing&)> draw;
    std::function<double(simd_double2)> depth;
};

struct Changed {
    std::string_view name;
    void (*change)(Drawing&);
    simd_float4 bounds;
    float margin{};
};

struct Followed {
    std::string_view name;
    Outline outline;
    double whole;
    metal_packed_float3x3 scene;
    std::function<simd_double4(simd_double2)> place;
};

struct Hit {
    std::uint32_t id;
    float distance;
    float right;
    float down;

    static auto of(const vector_hit& hit) -> Hit {
        const auto rounded = [](float value) static { return std::round(value * 64) / 64 + 0.0F; };
        return {hit.copy == vector_none ? std::uint32_t{vector_none} : hit.id, rounded(hit.distance), rounded(hit.direction.x), rounded(hit.direction.y)};
    }

    auto operator==(const Hit&) const -> bool = default;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto overlap = [](float pixel, float start, float end) static { return std::max(0.0F, std::min(pixel + 1, end) - std::max(pixel, start)); };

auto traced(const std::function<simd_double2(double)>& place) -> std::vector<simd_double2> {
    constexpr int steps = 384;
    return std::views::indices(steps + 1) | std::views::transform([&](int step) { return place(static_cast<double>(step) / steps); }) | std::ranges::to<std::vector>();
}

auto wound(std::vector<simd_double2> line, vector_fill_rule rule) {
    return [line = std::move(line), rule](simd_double2 at) {
        const auto crossed = line | std::views::adjacent_transform<2>([at](simd_double2 start, simd_double2 end) {
            const bool spans = (start.y <= at.y) != (end.y <= at.y);
            return spans && start.x + (at.y - start.y) / (end.y - start.y) * (end.x - start.x) < at.x ? (start.y < end.y ? 1 : -1) : 0;
        });
        const auto winding = std::ranges::fold_left(crossed, 0, std::plus{});
        return rule == vector_fill_rule_evenodd ? winding % 2 != 0 : winding != 0;
    };
}

auto from_segment(simd_double2 at, simd_double2 start, simd_double2 end) -> double {
    const simd_double2 along = end - start;
    return simd_distance(at, start + std::clamp(simd_dot(at - start, along) / simd_length_squared(along), 0.0, 1.0) * along);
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
    const auto width = drawing.view.extent[0];
    const auto alpha = rendered(drawing) | std::views::transform([](const auto& pixel) static { return static_cast<double>(pixel[3]); }) | std::ranges::to<std::vector>();
    const auto expected = std::views::indices(alpha.size()) | std::views::transform([&](std::size_t pixel) {
        const auto row = pixel / width;
        return share_of<Side>(simd_double2{static_cast<double>(pixel % width), static_cast<double>(row)}, inside);
    }) | std::ranges::to<std::vector>();
    CHECK_THAT(alpha, RangeEquals(expected, tolerance));
}

auto check_colors(const Drawing& drawing, const auto& color, Tolerance tolerance = exact) -> void {
    const auto width = drawing.view.extent[0];
    const auto expected = std::views::indices(std::size_t{width} * drawing.view.extent[1]) | std::views::transform([&](std::size_t pixel) -> std::array<float, 4> {
        const auto row = pixel / width;
        return color(static_cast<float>(pixel % width), static_cast<float>(row));
    }) | std::ranges::to<std::vector>();
    CHECK_THAT(rendered(drawing) | std::views::join, RangeEquals(expected | std::views::join, tolerance));
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto painted(std::uint32_t width, std::uint32_t height, vector_paint ink) -> Drawing {
    ink.tint = {1, 1, 1, 1};
    ink.interpolation = vector_interpolation_encoded;
    Drawing drawing{width, height};
    drawing.draw(drawing.path(Outline::rectangle(0, 0, width, height)), drawing.paint(ink));
    return drawing;
}

auto fills() -> std::vector<Filled> {
    constexpr std::array<simd_double2, 4> loop{{{6.3, 4.2}, {58.1, 12.7}, {9.4, 61.6}, {6.3, 4.2}}};
    constexpr double radius = 8'000;
    const simd_double2 center = 16 - radius * simd_double2{std::cos(0.33), std::sin(0.33)};
    const auto star = std::views::indices(6) | std::views::transform([](int at) static {
        const double turn = at * 4 * std::numbers::pi / 5 + 0.3;
        return simd_double2{24.3 + 21 * std::cos(turn), 23.6 + 21 * std::sin(turn)};
    }) | std::ranges::to<std::vector>();
    const auto starred = [&](vector_fill_rule rule) { return Filled{"star", Outline::line(std::span{star}.first(5U), true), rule, wound(star, rule)}; };
    return {
        starred(vector_fill_rule_nonzero),
        starred(vector_fill_rule_evenodd),
        {"one curve that ends where it starts", Outline::cubic(loop), vector_fill_rule_nonzero, wound(traced([=](double t) { return cubic_at(loop, t); }), vector_fill_rule_nonzero)},
        {"circle of conics four cubics miss by two pixels", Outline::circle(center, radius), vector_fill_rule_nonzero, [=](simd_double2 at) { return simd_distance(at, center) <= radius; }}
    };
}

auto dashed_lines() -> std::vector<Dashed> {
    const auto curved = [](std::string_view name, const std::array<simd_double2, 4>& controls) {
        return Dashed{.name = name, .outline = Outline::cubic(controls), .place = [=](double t) { return cubic_at(controls, t); }};
    };
    const auto receding = [&](std::string_view name, const std::array<simd_double2, 4>& controls) {
        auto made = curved(name, controls);
        made.space = vector_width_space_pixels;
        made.scene = {.c0 = {.x = 1, .y = 0, .z = 0}, .c1 = {.x = 32 * 0.03F, .y = 4 * 0.03F + 1.6F, .z = 0.03F}, .c2 = {.x = 32, .y = 4, .z = 1}};
        made.place = [=](double t) {
            const simd_double2 at = cubic_at(controls, t);
            const double depth = 1 + 0.03 * at.y;
            return simd_double2{at.x / depth + 32, 1.6 * at.y / depth + 4};
        };
        return made;
    };
    const auto ruled = [](std::string_view name, std::vector<float> dashes, float phase) {
        constexpr std::array<simd_double2, 2> ends{{{4, 6}, {60, 6}}};
        return Dashed{.name = name, .outline = Outline::line(ends), .place = [=](double t) { return ends[0] + t * (ends[1] - ends[0]); }, .dashes = std::move(dashes), .phase = phase};
    };
    constexpr simd_double2 center{24.3, 23.8};
    constexpr double radius = 20;
    constexpr double period = 2 * std::numbers::pi * radius / 12;
    return {
        curved("curve with its hull alone in view", std::array<simd_double2, 4>{{{-30, 40}, {-30, -30}, {-30, -30}, {40, -30}}}),
        curved("curve through the view", std::array<simd_double2, 4>{{{-6, 64}, {-6, -6}, {-6, -6}, {64, -6}}}),
        curved("straight curve that starts slowly", std::array<simd_double2, 4>{{{2, 8}, {4, 8}, {6, 8}, {62, 8}}}),
        curved("straight curve that ends slowly", std::array<simd_double2, 4>{{{2, 8}, {50, 8}, {60, 8}, {62, 8}}}),
        receding("receding line", std::array<simd_double2, 4>{{{-20, 2}, {-8, 14}, {4, 26}, {16, 38}}}),
        receding("receding curve", std::array<simd_double2, 4>{{{-24, 2}, {30, 6}, {-20, 40}, {24, 44}}}),
        {.name = "circle of conics",
            .outline = Outline::circle(center, radius),
            .place = [=](double t) { return center + radius * simd_double2{std::cos(2 * std::numbers::pi * t), std::sin(2 * std::numbers::pi * t)}; },
            .dashes = {static_cast<float>(period * 0.6), static_cast<float>(period * 0.4)}},
        ruled("pattern longer than its line",
            std::views::indices(70) | std::views::transform([](int at) static { return at % 2 == 0 ? 1.0F + static_cast<float>(at % 3) : 1.0F; }) | std::ranges::to<std::vector>(),
            0),
        ruled("dash that ends where the line starts", {5, 3}, 5)
    };
}

auto bounded_drawings() -> std::vector<Bounded> {
    constexpr simd_double2 center{24, 23};
    constexpr double reach = 17;
    constexpr double half_width = 4;
    const simd_double2 across{std::cos(0.42), std::sin(0.42)};
    const simd_double2 down{-across.y, across.x};
    const auto boxes = [](Drawing& drawing) static {
        const auto ink = drawing.solid(1, 1, 1, 0.5F);
        drawing.group({.clip = drawing.path(Outline::rectangle(8, 6, 32, 34))}, [&] {
            drawing.draw(drawing.path(Outline::rectangle(2, 10, 14, 20)), ink);
            drawing.draw(drawing.path(Outline::rectangle(16, 10, 36, 20)), ink);
            drawing.draw(drawing.path(Outline::rectangle(12, 14, 8, 8)), ink);
        });
    };
    const auto cross = [=](Drawing& drawing) {
        const auto arm = [=](simd_double2 way) { return Outline::line(std::array{center - reach * way, center + reach * way}); };
        drawing.draw(drawing.path(arm(across) + arm(down)), drawing.solid()).stroke =
            drawing.stroke({.width = 2 * static_cast<float>(half_width), .start = {.cap = vector_cap_round}, .end = {.cap = vector_cap_round}});
    };
    return {
        {"boxes that overlap in a clip",
            boxes,
            [](simd_double2 at) static {
                const simd_double2 beyond = simd_max(simd_double2{8, 10} - at, at - simd_double2{40, 30});
                return simd_length(simd_max(beyond, simd_double2{0, 0})) + std::min(simd_reduce_max(beyond), 0.0);
            }},
        {"strokes that cross", cross, [=](simd_double2 at) {
             const simd_double2 from = simd_abs(simd_double2{simd_dot(at - center, across), simd_dot(at - center, down)});
             const double along = simd_reduce_max(from);
             const double aside = simd_reduce_min(from);
             return along < half_width ? -std::hypot(half_width - along, half_width - aside) : std::hypot(std::max(along - reach, 0.0), aside) - half_width;
         }}
    };
}

auto map() -> Drawing {
    Drawing drawing{96U, 64U};
    const auto box = drawing.path(Outline::rectangle(0, 0, 8, 8));
    drawing.draw(box, drawing.solid(1, 0, 0));
    drawing.nodes.back().transform.rows[2] = {4, 4};
    drawing.draw(box, drawing.solid(0, 1, 0));
    drawing.nodes.back().transform.rows[2] = {20, 4};
    drawing.draw(drawing.path(Outline::line(std::array{simd_double2{4, 30}, simd_double2{40, 30}})), drawing.solid()).stroke =
        drawing.stroke({.width = 3, .miter_limit = 1, .space = vector_width_space_pixels});
    drawing.group({.clip = drawing.path(Outline::rectangle(0, 0, 60, 64))}, [&] { drawing.draw(drawing.path(Outline::rectangle(30, 40, 50, 10)), drawing.solid(0, 0, 1, 0.5F)); });
    drawing.placements = {{.transform = {.rows = {{1, 0}, {0, 1}, {60, 2}}}, .tint = {1, 1, 1, 1}}, {.transform = {.rows = {{1, 0}, {0, 1}, {72, 2}}}, .tint = {1, 1, 1, 1}}};
    drawing.copies({.placement_count = 2U}, [&] { drawing.draw(box, 3U); });
    return drawing;
}

auto changes() -> std::vector<Changed> {
    constexpr auto none = std::numeric_limits<float>::infinity();
    return {
        {"nothing", [](Drawing&) static {}, {none, none, -none, -none}},
        {"a row nobody draws", [](Drawing& drawing) static { drawing.solid(0.5F); }, {none, none, -none, -none}},
        {"a color", [](Drawing& drawing) static { drawing.paints[1].tint = {0, 1, 1, 1}; }, {20, 4, 28, 12}},
        {"a place", [](Drawing& drawing) static { drawing.nodes[0].transform.rows[2] = {6, 7}; }, {4, 4, 14, 15}},
        {"the order of painting", [](Drawing& drawing) static { std::ranges::rotate(drawing.nodes.begin(), drawing.nodes.begin() + 1, drawing.nodes.begin() + 3); }, {4, 4, 12, 12}},
        {"a node below all others",
            [](Drawing& drawing) static {
                drawing.draw(drawing.path(Outline::rectangle(50, 2, 4, 4)), 0U);
                std::ranges::rotate(drawing.nodes, std::prev(drawing.nodes.end()));
            },
            {50, 2, 54, 6}},
        {"a node gone", [](Drawing& drawing) static { drawing.nodes.erase(drawing.nodes.begin() + 1); }, {20, 4, 28, 12}},
        {"a line sized in pixels", [](Drawing& drawing) static { drawing.strokes[0].width = 4; }, {4, 30, 40, 30}, 2 * std::numbers::sqrt2_v<float>},
        {"a node within its clip", [](Drawing& drawing) static { drawing.nodes[4].transform.rows[2] = {4, 0}; }, {30, 40, 60, 50}},
        {"one of its copies", [](Drawing& drawing) static { drawing.placements[1].transform.rows[2] = {74, 5}; }, {72, 2, 82, 13}}
    };
}

auto followed_strokes() -> std::vector<Followed> {
    constexpr simd_double2 center{24, 23};
    constexpr double radius = 15;
    constexpr metal_packed_float3x3 plain{.c0 = {.x = 1, .y = 0, .z = 0}, .c1 = {.x = 0, .y = 1, .z = 0}, .c2 = {.x = 0, .y = 0, .z = 1}};
    constexpr metal_packed_float3x3 mirrored{.c0 = {.x = -1, .y = 0, .z = 0}, .c1 = {.x = 0, .y = 1, .z = 0}, .c2 = {.x = 48, .y = 0, .z = 1}};
    const auto line = Outline::line(std::array{simd_double2{6, 20}, simd_double2{42, 20}});
    return {
        {"line", line, 36, plain, [](simd_double2 at) static { return simd_double4{at.x - 6, 20 - at.y, 1, 0}; }},
        {"line in a view that mirrors it", line, 36, mirrored, [](simd_double2 at) static { return simd_double4{42 - at.x, 20 - at.y, -1, 0}; }},
        {"circle", Outline::circle(center, radius), 2 * std::numbers::pi * radius, plain, [=](simd_double2 at) {
             const simd_double2 from = at - center;
             const double turn = std::atan2(from.y, from.x);
             return simd_double4{radius * (turn < 0 ? turn + 2 * std::numbers::pi : turn), simd_length(from) - radius, -std::sin(turn), std::cos(turn)};
         }}
    };
}

auto hits_of(const Drawing& drawing, std::span<const packed_float2> points, std::uint32_t hit_count, float reach) -> std::vector<vector_hit> {
    @autoreleasepool {
        const Canvas canvas{drawing.view.extent[0], drawing.view.extent[1]};
        const auto picture = canvas.picture(drawing);
        const auto places = canvas.buffer(points);
        const auto hits = canvas.buffer(std::vector<vector_hit>(points.size() * hit_count));
        const vector_query query{.view = 0U, .point_count = static_cast<std::uint32_t>(points.size()), .hit_count = hit_count, .reach = reach};
        Canvas::prepare(*picture, std::span{&drawing.view, 1UZ});
        test::vector::done([&](void** error) { return vector_picture_query(picture.get(), &query, places, hits, nullptr, nullptr, error); });
        return test::metal::buffer_span<const vector_hit>(hits) | std::ranges::to<std::vector>();
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [OUTLINES]

TEST_CASE("Fill and stroke share the exact area their edges cut from a pixel", "[gpu][vector]") {
    const float width = GENERATE(0.25F, 3.0F);
    const float edge = GENERATE(2.0F, 2.25F);
    CAPTURE(width, edge);
    Drawing drawing{13U, 16U, simd_float4{0, 0, 1, 0.25F}};
    const auto box = drawing.path(Outline::rectangle(static_cast<double>(edge), 4, 8, 8));
    drawing.draw(box, drawing.solid(1, 0, 0, 0.5F));
    drawing.draw(box, drawing.solid(0, 1, 0, 0.5F)).stroke = drawing.stroke({.width = width, .miter_limit = 4});
    const auto pixels = rendered(drawing);
    std::ranges::for_each(std::views::indices(6UZ), [&](std::size_t column) {
        const auto left = static_cast<float>(column);
        const float green = 0.5F * overlap(left, edge - width / 2, edge + width / 2);
        const float red = 0.5F * std::clamp(left + 1 - edge, 0.0F, 1.0F) - 0.25F * overlap(left, edge, edge + width / 2);
        const float blue = (1 - red - green) / 4;
        CAPTURE(column);
        CHECK_THAT(pixels[8UZ * 13U + column], RangeEquals(std::array{red, green, blue, red + green + blue}, Tolerance{.absolute = 0.024}));
    });
}

TEST_CASE("A fill covers what its rule says of its outline", "[gpu][vector]") {
    const auto [name, outline, rule, inside] = GENERATE(from_range(fills()));
    CAPTURE(name, rule);
    Drawing drawing{48U, 48U};
    drawing.draw(drawing.path(outline), drawing.solid()).fill_rule = rule;
    check_alpha(drawing, inside);
}

TEST_CASE("Shapes that share a slanted edge leave no trace of the page", "[gpu][vector]") {
    Drawing drawing{32U, 32U, simd_float4{0, 0, 1, 0.25F}};
    const auto red = drawing.solid(1, 0, 0, 1);
    drawing.draw(drawing.path(Outline::line(std::array{simd_double2{0, 0}, simd_double2{3.3, 0}, simd_double2{28.7, 32}, simd_double2{0, 32}}, true)), red);
    drawing.draw(drawing.path(Outline::line(std::array{simd_double2{3.3, 0}, simd_double2{32, 0}, simd_double2{32, 32}, simd_double2{28.7, 32}}, true)), red);
    check_colors(drawing, [](float, float) static { return std::array<float, 4>{1, 0, 0, 1}; });
}

// --- [STROKES]

TEST_CASE("A path drawn over itself is covered once, level runs included", "[gpu][vector]") {
    constexpr std::array<simd_double2, 4> bend{{{2, 7.1}, {11.4, 8.47}, {20, 8.47}, {29, 12}}};
    Drawing drawing{32U, 16U};
    drawing.draw(drawing.path(Outline::line(bend) + Outline::line(bend)), drawing.solid()).stroke =
        drawing.stroke({.width = 2.2F, .start = {.cap = vector_cap_round}, .end = {.cap = vector_cap_round}, .join = vector_join_round});
    check_alpha(drawing, [&](simd_double2 at) {
        return std::ranges::any_of(bend | std::views::adjacent_transform<2>([at](simd_double2 start, simd_double2 end) { return from_segment(at, start, end) <= 1.1; }), std::identity{});
    });
}

TEST_CASE("Strokes set to one side of a sharp outline fill the band between it and its parallel", "[gpu][vector]") {
    const double side = GENERATE(1.0, -1.0);
    CAPTURE(side);
    constexpr std::array<simd_double2, 3> corners{{{4.3, 5.2}, {59.6, 9.1}, {8.7, 30.4}}};
    Drawing drawing{72U, 40U};
    drawing.draw(drawing.path(Outline::line(corners, true)), drawing.solid()).stroke = drawing.stroke({.width = 5, .offset = 2.5F * static_cast<float>(side), .miter_limit = 10});
    check_alpha(drawing, [&](simd_double2 at) {
        const double depth = side * std::ranges::min(std::views::indices(corners.size()) | std::views::transform([&](std::size_t index) {
            const simd_double2 along = simd_normalize(corners[(index + 1U) % corners.size()] - corners[index]);
            return simd_dot(at - corners[index], simd_double2{-along.y, along.x});
        }));
        return depth >= 0 && depth <= 5;
    });
}

TEST_CASE("Dashes keep the lengths of their pattern along a path, on the page and in a view that recedes", "[gpu][vector]") {
    const auto [name, outline, place, dashes, phase, space, scene] = GENERATE(from_range(dashed_lines()));
    CAPTURE(name);
    Drawing drawing{64U, 48U};
    drawing.view.transform = scene;
    drawing.dashes = dashes;
    drawing.draw(drawing.path(outline), drawing.solid()).stroke = drawing.stroke({.width = 3, .dash_phase = phase, .dash_count = static_cast<std::uint32_t>(dashes.size()), .space = space});
    const auto line = traced(place);
    const auto pieces = line | std::views::adjacent_transform<2>([](simd_double2 one, simd_double2 other) static { return simd_distance(one, other); }) | std::ranges::to<std::vector>();
    std::vector<double> traveled(line.size());
    std::partial_sum(pieces.begin(), pieces.end(), std::next(traveled.begin()));
    std::vector<double> ends(dashes.size());
    std::partial_sum(dashes.begin(), dashes.end(), ends.begin());
    check_alpha<8>(
        drawing,
        [&](simd_double2 at) {
            const auto near = static_cast<std::size_t>(std::ranges::min_element(line, {}, [at](simd_double2 point) { return simd_distance_squared(at, point); }) - line.begin());
            const simd_double2 way = simd_normalize(line[std::min(near + 1U, line.size() - 1U)] - line[near - std::min(near, 1UZ)]);
            const simd_double2 from = at - line[near];
            const double along = traveled[near] + simd_dot(from, way);
            const auto entry = std::ranges::upper_bound(ends, std::fmod(along + static_cast<double>(phase), ends.back())) - ends.begin();
            return along >= 0 && along <= traveled.back() && std::abs(way.x * from.y - way.y * from.x) <= 1.5 && entry % 2 == 0;
        },
        Tolerance{.absolute = 0.08});
}

TEST_CASE("Dots stand in every corner of a closed path, and on both ends of a line where the pattern is fitted", "[gpu][vector]") {
    const auto fitted = GENERATE(0U, 1U);
    CAPTURE(fitted);
    Drawing drawing{40U, 32U};
    drawing.dashes = {0, fitted != 0U ? 5.7F : 6.0F};
    const auto line = std::array{simd_double2{6, 26}, simd_double2{fitted != 0U ? 36.0 : 38.0, 26}};
    drawing.draw(drawing.path(Outline::rectangle(6, 6, 12, 12) + Outline::line(line)), drawing.solid()).stroke =
        drawing.stroke({.width = 3, .start = {.cap = vector_cap_round}, .end = {.cap = vector_cap_round}, .dash_count = 2U, .dash_fit = fitted});
    check_alpha(drawing, [](simd_double2 at) static {
        const auto near = [at](double x, double y) { return simd_distance(at, simd_double2{x, y}) <= 1.5; };
        return std::ranges::any_of(std::array{6.0, 12.0, 18.0}, [&](double y) { return near(6, y) || near(18, y) || (y != 12 && near(12, y)); })
               || std::ranges::any_of(std::views::indices(6), [&](int dot) { return near(6.0 + 6 * dot, 26); });
    });
}

TEST_CASE("A flat nib drawn around a circle covers every place its ellipse passes", "[gpu][vector]") {
    constexpr simd_double2 center{32, 32};
    constexpr double radius = 20;
    constexpr double broad = 4;
    constexpr double narrow = 0.3;
    constexpr double angle = 0.6;
    const simd_double2 along{std::cos(angle), std::sin(angle)};
    const auto passed = traced([=](double t) { return center + radius * simd_double2{std::cos(2 * std::numbers::pi * t), std::sin(2 * std::numbers::pi * t)}; });
    Drawing drawing{64U, 64U};
    drawing.draw(drawing.path(Outline::circle(center, radius)), drawing.solid()).stroke =
        drawing.stroke({.width = static_cast<float>(2 * broad), .nib = {.flattening = static_cast<float>(1 - narrow), .angle = static_cast<float>(angle)}, .join = vector_join_round});
    check_alpha<16>(drawing, [&](simd_double2 at) {
        return std::ranges::any_of(passed, [&](simd_double2 place) {
            const simd_double2 away = at - place;
            return std::hypot(simd_dot(away, along), simd_dot(away, simd_double2{-along.y, along.x}) / narrow) <= broad;
        });
    });
}

// --- [GROUPS]

TEST_CASE("Overlapping shapes give the formulas of ISO 32000 in each kind of group", "[gpu][vector]") {
    struct Element {
        simd_double4 box;
        simd_double3 color;
        double opacity;
    };

    struct Group_state {
        simd_double3 color;
        double alpha;
        double group_alpha;
    };

    const bool isolated = GENERATE(false, true);
    const bool knockout = GENERATE(false, true);
    CAPTURE(isolated, knockout);
    constexpr double group_opacity = 0.75;
    constexpr simd_double3 page{0.8, 0.6, 0.4};
    const std::array<Element, 4> elements{{
        {{2, 2, 9, 9}, {1, 0.5, 0.25}, 0.5},
        {{5, 1, 9, 6}, {0.25, 1, 0.5}, 0.8},
        {{1, 6, 12, 5}, {0.5, 0.25, 1}, 0.6},
        {{7, 4, 6, 10}, {0.9, 0.9, 0.2}, 1.0},
    }};
    Drawing drawing{16U, 16U, simd_make_float4(simd_float(page), 1)};
    drawing
        .group({.clip = vector_none, .knockout = knockout ? vector_knockout_on : vector_knockout_off, .isolated = static_cast<std::uint16_t>(isolated)},
            [&] {
                std::ranges::for_each(elements, [&](const Element& element) {
                    const auto [box, tone, opacity] = element;
                    const auto color = simd_float(tone);
                    drawing.draw(drawing.path(Outline::rectangle(box.x, box.y, box.z, box.w)), drawing.solid(color.x, color.y, color.z, static_cast<float>(opacity)), blending_mode_code_multiply);
                });
            })
        .opacity = static_cast<float>(group_opacity);
    const double initial = isolated ? 0.0 : 1.0;
    check_colors(drawing, [&](float x, float y) {
        const simd_double2 at{static_cast<double>(x) + 0.5, static_cast<double>(y) + 0.5};
        const auto painted = [&](const Group_state& held, const Element& element) {
            const Group_state behind = knockout ? Group_state{.color = page, .alpha = initial, .group_alpha = 0} : held;
            const double shape = simd_all((at > element.box.xy) & (at < element.box.xy + element.box.zw)) ? 1.0 : 0.0;
            const double source = shape * element.opacity;
            const double group_alpha = (1 - shape) * held.group_alpha + (shape - source) * behind.group_alpha + source;
            const double alpha = initial + group_alpha - initial * group_alpha;
            const simd_double3 mixed = (1 - behind.alpha) * element.color + behind.alpha * behind.color * element.color;
            const simd_double3 color = (1 - shape) * held.alpha * held.color + (shape - source) * behind.alpha * behind.color + source * mixed;
            return Group_state{.color = alpha > 0 ? color / alpha : color, .alpha = alpha, .group_alpha = group_alpha};
        };
        const auto made = std::ranges::fold_left(elements, Group_state{.color = page, .alpha = initial, .group_alpha = 0}, painted);
        const simd_double3 own = made.group_alpha > 0 ? made.color + (made.color - page) * (initial / made.group_alpha - initial) : made.color;
        const double shown = group_opacity * made.group_alpha;
        const simd_float3 result = simd_float((1 - shown) * page + shown * own);
        return std::array{result.x, result.y, result.z, 1.0F};
    });
}

TEST_CASE("A luminosity mask takes the value of its backdrop where it has no artwork", "[gpu][vector]") {
    const bool inverted = GENERATE(false, true);
    CAPTURE(inverted);
    constexpr float grey = 0.25F;
    Drawing drawing{48U, 16U};
    const vector_group masked{
        .clip = vector_none, .mask_source = vector_mask_source_luminosity, .mask_inverted = static_cast<std::uint16_t>(inverted), .mask_count = 1U, .mask_backdrop = {grey, grey, grey, 1}
    };
    drawing.group(masked, [&] {
        drawing.draw(drawing.path(Outline::rectangle(0, 0, 12, 16)), drawing.solid(1, 1, 1, 0.5F));
        drawing.draw(drawing.path(Outline::rectangle(0, 0, 48, 16)), drawing.solid(1, 0, 0, 1));
    });
    check_colors(drawing, [=](float x, float) {
        const float read = x < 12 ? 0.5F + 0.5F * grey : grey;
        const float alpha = inverted ? 1 - read : read;
        return std::array{alpha, 0.0F, 0.0F, alpha};
    });
}

TEST_CASE("A mask of colors weighs them as PDF, as CSS or as its group says", "[gpu][vector]") {
    struct Weighed {
        vector_mask_source source;
        packed_float3 weights;
        simd_double3 share;
        bool light;
    };

    const auto [source, weights, share, light] = GENERATE(values<Weighed>(
        {{vector_mask_source_luminosity, {.x = 0, .y = 0, .z = 0}, {0.3, 0.59, 0.11}, false},
            {vector_mask_source_luminance, {.x = 0, .y = 0, .z = 0}, {0.2126, 0.7152, 0.0722}, true},
            {vector_mask_source_luminosity, {.x = 1, .y = 0, .z = 0}, {1, 0, 0}, false},
            {vector_mask_source_luminance, {.x = 0, .y = 0.5F, .z = 0.5F}, {0, 0.5, 0.5}, true}}));
    CAPTURE(source, weights.x, weights.y);
    constexpr simd_double3 color{0.2, 0.6, 0.9};
    const auto linear = [](double encoded) static { return encoded > 0.04045 ? std::pow((encoded + 0.055) / 1.055, 2.4) : encoded / 12.92; };
    const auto expected = static_cast<float>(0.5 * simd_dot(share, light ? simd_double3{linear(color.x), linear(color.y), linear(color.z)} : color));
    Drawing drawing{16U, 16U};
    drawing.encoding = {.primaries = shading_color_primaries_rec709, .transfer = shading_color_transfer_srgb};
    const auto sheet = drawing.path(Outline::rectangle(0, 0, 16, 16));
    drawing.group({.clip = vector_none, .mask_source = source, .mask_count = 1U, .mask_weights = weights}, [&] {
        drawing.draw(sheet, drawing.solid(static_cast<float>(color.x), static_cast<float>(color.y), static_cast<float>(color.z), 0.5F));
        drawing.draw(sheet, drawing.solid());
    });
    check_colors(drawing, [=](float, float) { return std::array{expected, expected, expected, expected}; }, Tolerance{.absolute = 1e-4});
}

TEST_CASE("Masks inside masks multiply their opacity over the area all shapes share", "[gpu][vector]") {
    Drawing drawing{12U, 8U, simd_float4{0, 0, 1, 0.25F}};
    drawing.group({.clip = vector_none, .mask_count = 3U}, [&] {
        drawing.group({.clip = vector_none, .mask_count = 1U}, [&] {
            drawing.draw(drawing.path(Outline::rectangle(0, 1.25, 12, 4)), drawing.solid(1, 1, 1, 0.5F));
            drawing.draw(drawing.path(Outline::rectangle(2.25, 0, 6, 8)), drawing.solid(1, 1, 1, 0.375F));
        });
        drawing.draw(drawing.path(Outline::rectangle(0, 0, 12, 8)), drawing.solid(1, 0, 0, 0.5F));
    });
    check_colors(
        drawing,
        [](float x, float y) static {
            const float red = 0.25F * 0.375F * overlap(x, 2.25F, 8.25F) * overlap(y, 1.25F, 5.25F);
            return std::array{red, 0.0F, (1 - red) / 4, red + (1 - red) / 4};
        },
        Tolerance{.absolute = 0.012});
}

TEST_CASE("A shape shows nothing in tiles its mask or clip surrounds without reaching", "[gpu][vector]") {
    const bool clipped = GENERATE(false, true);
    CAPTURE(clipped);
    Drawing drawing{40U, 40U};
    const auto corner = drawing.path(Outline::line(std::array{simd_double2{0, 0}, simd_double2{40, 40}, simd_double2{0, 40}}, true));
    const auto sheet = drawing.path(Outline::rectangle(0, 0, 40, 40));
    const auto ink = drawing.solid();
    drawing.group({.clip = clipped ? corner : std::uint32_t{vector_none}, .mask_count = clipped ? 0U : 1U}, [&] {
        std::ranges::for_each(std::views::repeat(corner, clipped ? 0 : 1), [&](std::uint32_t mask) { drawing.draw(mask, ink); });
        drawing.draw(sheet, ink);
    });
    check_colors(
        drawing,
        [](float x, float y) static {
            const float share = x < y ? 1.0F : x > y ? 0.0F : 0.5F;
            return std::array{share, share, share, share};
        },
        Tolerance{.absolute = 0.012});
}

TEST_CASE("Painter order holds past the shapes of one group, the steps of one dispatch and tiles an opaque shape hides", "[gpu][vector]") {
    constexpr std::uint32_t strong = 33;
    const auto layers = GENERATE(33U, 16'384U);
    CAPTURE(layers);
    const auto level = [](std::uint32_t layer) static { return static_cast<float>(layer * 37U % 101U) / 100.0F; };
    const auto opacity = [](std::uint32_t layer) static { return layer >= strong ? 0x1p-10F : layer % 3U == 0U ? 1.0F : 0.5F; };
    const auto corner = [](std::uint32_t layer) static { return simd_float2{static_cast<float>(layer * 11U % 40U), static_cast<float>(layer * 7U % 24U)}; };
    Drawing drawing{45U, 29U, simd_float4{0, 0, 0, 1}};
    std::ranges::for_each(std::views::indices(layers), [&](std::uint32_t layer) {
        const auto at = simd_double(corner(layer));
        drawing.draw(drawing.path(Outline::rectangle(at.x, at.y, 32, 24)), drawing.solid(level(layer), level(layer), level(layer), opacity(layer)));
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

TEST_CASE("Groups inside groups keep their opacity at any depth", "[gpu][vector]") {
    const auto depth = GENERATE(4U, 9U);
    CAPTURE(depth);
    Drawing drawing{20U, 20U};
    drawing.groups = {{.clip = vector_none}};
    std::ranges::for_each(std::views::indices(depth), [&](std::uint32_t level) {
        auto& group = drawing.node(vector_node_kind_group, 0U);
        group.count = depth - level;
        group.opacity = 0.5F;
    });
    drawing.draw(drawing.path(Outline::rectangle(0, 0, 20, 20)), drawing.solid());
    const auto left = std::exp2(-static_cast<float>(depth));
    check_colors(drawing, [=](float, float) { return std::array{left, left, left, left}; });
}

TEST_CASE("Dissolve shows whole ink or the untouched page, at the rate of its opacity", "[gpu][vector]") {
    Drawing drawing{64U, 64U, simd_float4{0, 0, 1, 1}};
    drawing.draw(drawing.path(Outline::rectangle(0, 0, 64, 64)), drawing.solid(1, 0, 0, 0.25F), blending_mode_code_dissolve);
    const auto pixels = rendered(drawing);
    const auto marked = std::ranges::count(pixels, std::array<float, 4>{1, 0, 0, 1});
    CHECK(marked + std::ranges::count(pixels, std::array<float, 4>{0, 0, 1, 1}) == std::ssize(pixels));
    CHECK(std::abs(marked - 1024) <= 139);
}

// --- [COPIES]

TEST_CASE("A cell repeats inside its clip with every second row moved by half", "[gpu][vector]") {
    Drawing drawing{48U, 40U};
    const auto clip = drawing.path(Outline::rectangle(3.5, 2, 40, 33));
    drawing.group({.clip = clip}, [&] { drawing.copies({.column = {8, 0}, .row = {0, 5}, .row_shift = 0.5F}, [&] { drawing.draw(drawing.path(Outline::rectangle(0, 0, 7, 4)), drawing.solid()); }); });
    check_alpha(drawing, [](simd_double2 at) static {
        const double row = std::floor(at.y / 5);
        const double x = at.x - 4 * std::abs(std::fmod(row, 2.0));
        return at.x > 3.5 && at.x < 43.5 && at.y > 2 && at.y < 35 && at.y - 5 * row < 4 && x - 8 * std::floor(x / 8) < 7;
    });
}

TEST_CASE("Copies made by a step turn and shrink with their stroke", "[gpu][vector]") {
    constexpr int copies = 31;
    constexpr double turn = 3 * std::numbers::pi / 180;
    constexpr double shrink = 0.97;
    Drawing drawing{64U, 64U};
    const auto step = simd_float(shrink * simd_double2{std::cos(turn), std::sin(turn)});
    const auto line = drawing.path(Outline::line(std::array{simd_double2{8, 0}, simd_double2{28, 0}}));
    const vector_instances stated{.step = {.rows = {{step.x, step.y}, {-step.y, step.x}, {0, 0}}}, .step_count = copies};
    drawing.view.first_node = GENERATE(0U, 1U);
    drawing.view.node_count = drawing.view.first_node;
    CAPTURE(drawing.view.first_node);
    drawing.copies(stated, [&] { drawing.draw(line, drawing.solid()).stroke = drawing.stroke({.width = 1.5F}); }).transform.rows[2] = {32, 32};
    check_alpha(
        drawing,
        [&](simd_double2 at) {
            return std::ranges::any_of(std::views::indices(copies), [&](int copy) {
                const double angle = -turn * copy;
                const simd_double2 from = (at - 32) / std::pow(shrink, copy);
                const simd_double2 own{from.x * std::cos(angle) - from.y * std::sin(angle), from.x * std::sin(angle) + from.y * std::cos(angle)};
                return own.x > 8 && own.x < 28 && std::abs(own.y) < 0.75;
            });
        },
        Tolerance{.absolute = 0.08});
}

// --- [PAINTS]

TEST_CASE("Radial gradients take the larger circle through each point, focus inside or outside", "[gpu][vector]") {
    constexpr double unit = 0.0625;
    constexpr double least = 0.1;
    constexpr double growth = 1 - least;
    const auto focus = GENERATE(simd_double2{0, 0}, simd_double2{0.6, 0.3}, simd_double2{1.8, 0.3});
    CAPTURE(focus.x);
    auto drawing = painted(40U,
        40U,
        {.frame = {.rows = {{static_cast<float>(unit), 0}, {0, static_cast<float>(unit)}, {-1.25F, -1.25F}}},
            .focus = {static_cast<float>(focus.x), static_cast<float>(focus.y)},
            .focus_radius = static_cast<float>(least),
            .count = 2U,
            .across = metal_wrap_mode_code_clamp,
            .kind = vector_paint_kind_radial});
    drawing.stops = {{.color = {0, 0, 0, 1}, .position = 0}, {.color = {1, 1, 1, 1}, .position = 1}};
    const auto pixels = rendered(drawing);
    std::ranges::for_each(std::views::indices(pixels.size()), [&](std::size_t index) {
        const auto row = index / 40UZ;
        const simd_double2 at = (simd_double2{static_cast<double>(index % 40UZ), static_cast<double>(row)} + 0.5) * unit - 1.25;
        const auto beside = [&](double t) { return std::abs(simd_distance(at, focus * (1 - t)) - (least + t * growth)) < unit; };
        const double square = simd_length_squared(focus) - growth * growth;
        const double half = simd_dot(at - focus, focus) - least * growth;
        const double apart = half * half - square * (simd_length_squared(at - focus) - least * least);
        const double turn = std::sqrt(std::max(apart, 0.0));
        const double larger = std::max((-half - turn) / square, (-half + turn) / square);
        const double radius = least + larger * growth;
        const bool met = apart > 0 && radius > 0;
        const bool settled = !beside(0) && !beside(1) && std::abs(apart) > 0.2 && std::abs(radius) > unit;
        CAPTURE(index, larger, pixels[index][0], pixels[index][3]);
        CHECK((!settled || exact(pixels[index][3], met ? 1.0F : 0.0F)));
        CHECK((!settled || !met || std::abs(static_cast<double>(pixels[index][0]) - std::clamp(larger, 0.0, 1.0)) * turn / radius < 0.01));
    });
}

TEST_CASE("Gradients average a hard stop and the seam of a turn over the pixels they cross", "[gpu][vector]") {
    struct Edged {
        vector_paint_kind kind;
        metal_packed_float3x2 frame;
        std::vector<vector_stop> stops;
        std::array<float, 3> levels;
    };

    constexpr auto grey = [](float level, float position) static { return vector_stop{.color = {level, level, level, 1}, .position = position}; };
    const auto [kind, frame, stops, levels] = GENERATE_COPY(values<Edged>(
        {{vector_paint_kind_linear, {.rows = {{0, 0}, {1 / 16.5F, 0}, {0, 0}}}, {grey(0, 0), grey(0, 0.5F), grey(1, 0.5F), grey(1, 1)}, {0, 0.75F, 1}},
            {vector_paint_kind_conic, {.rows = {{1, 0}, {0, 1}, {0, -8.25F}}}, {grey(0, 0), grey(1, 1)}, {1, 0.25F, 0}}}));
    CAPTURE(kind);
    auto drawing = painted(64U, 16U, {.frame = frame, .sweep = 1, .count = static_cast<std::uint32_t>(stops.size()), .across = metal_wrap_mode_code_clamp, .kind = kind});
    drawing.stops = stops;
    const auto column = rendered(drawing) | std::views::drop(7 * 64 + 63) | std::views::stride(64) | std::views::take(3) | std::views::transform([](const auto& pixel) static {
        return pixel[0];
    }) | std::ranges::to<std::vector>();
    CHECK_THAT(column, RangeEquals(levels, Tolerance{.absolute = 0.01}));
}

TEST_CASE("Mesh gradients return the color of the patch point under each pixel", "[gpu][vector]") {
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
    auto drawing = painted(32U, 32U, {.frame = unmoved, .count = 4U, .columns = 2U, .across = metal_wrap_mode_code_clamp, .kind = vector_paint_kind_mesh});
    drawing.mesh = {point(0), point(1), point(2), point(3)};
    const auto pixels = rendered(drawing);
    const auto& mesh = drawing.mesh;
    const auto surface = [&](double u, double v) {
        const auto edge = [&](std::size_t from, std::size_t to) {
            return cubic_at(std::array{simd_double(mesh[from].position), simd_double(mesh[from].trailing), simd_double(mesh[to].leading), simd_double(mesh[to].position)}, u);
        };
        const auto side = [&](std::size_t from, std::size_t to) {
            return cubic_at(std::array{simd_double(mesh[from].position), simd_double(mesh[from].bottom), simd_double(mesh[to].top), simd_double(mesh[to].position)}, v);
        };
        const auto flat = simd_mix(
            simd_mix(simd_double(corners[0]), simd_double(corners[1]), simd_double2{u, u}), simd_mix(simd_double(corners[2]), simd_double(corners[3]), simd_double2{u, u}), simd_double2{v, v});
        return edge(0, 1) * (1 - v) + edge(2, 3) * v + side(0, 2) * (1 - u) + side(1, 3) * u - flat;
    };
    std::ranges::for_each(std::views::indices(256), [&](int at) {
        const int x = 8 + at % 16;
        const int y = 8 + at / 16;
        const auto& color = pixels[static_cast<std::size_t>(y) * 32U + static_cast<std::size_t>(x)];
        CAPTURE(x, y, color[0], color[1]);
        CHECK(simd_distance(surface(static_cast<double>(color[0]), static_cast<double>(color[1])), simd_double2{x + 0.5, y + 0.5}) < 0.01);
    });
}

TEST_CASE("Where a mesh lies over itself its later part shows, from patch to patch and within one", "[gpu][vector]") {
    constexpr int steps = 20'000;
    const auto controls = GENERATE(std::vector<double>{4, 12, 20, 28, 22, 16, 10}, std::vector<double>{4, 44, 44, 10});
    const auto patches = (controls.size() - 1U) / 3U;
    CAPTURE(patches);
    const auto columns = static_cast<std::uint32_t>(patches + 1U);
    auto drawing = painted(40U, 32U, {.frame = unmoved, .count = 2U * columns, .columns = columns, .across = metal_wrap_mode_code_black, .kind = vector_paint_kind_mesh});
    drawing.mesh = std::views::indices(2UZ * columns) | std::views::transform([&](std::size_t index) {
        const auto column = index % columns;
        const bool below = index > patches;
        const auto at = [&](std::size_t control, float y) { return packed_float2{static_cast<float>(controls[control]), y}; };
        const float y = below ? 32 : 0;
        return vector_mesh_point{
            .position = at(3U * column, y),
            .leading = at(3U * column - std::min(column, 1UZ), y),
            .top = at(3U * column, below ? 64.0F / 3 : 0.0F),
            .trailing = at(std::min(3U * column + 1U, controls.size() - 1U), y),
            .bottom = at(3U * column, below ? 32.0F : 32.0F / 3),
            .color = {static_cast<float>(column) / static_cast<float>(patches), 0, 0, 1}
        };
    }) | std::ranges::to<std::vector>();
    const auto places = std::views::indices(steps + 1) | std::views::transform([&](int step) {
        const double along = static_cast<double>(step) / steps * static_cast<double>(patches);
        const auto patch = std::min(static_cast<std::size_t>(along), patches - 1U);
        return cubic_at(std::span{controls}.subspan(3U * patch, 4U), along - static_cast<double>(patch));
    }) | std::ranges::to<std::vector>();
    const double fold = std::ranges::max(places);
    const auto pixels = rendered(drawing);
    const auto apart = [&](std::size_t x) {
        const double center = static_cast<double>(x) + 0.5;
        return std::abs(center - controls.front()) >= 1 && std::abs(center - controls.back()) >= 1 && (center <= fold || center >= fold + 1);
    };
    std::ranges::for_each(std::views::indices(40UZ) | std::views::filter(apart), [&](std::size_t x) {
        const auto& found = pixels[16U * 40U + x];
        const double center = static_cast<double>(x) + 0.5;
        const auto crossed = places | std::views::adjacent_transform<2>([=](double one, double other) { return (one - center) * (other - center) <= 0; });
        const auto later = std::ranges::find_last_if(crossed, std::identity{});
        const bool covered = !later.empty();
        const double level = 1 - static_cast<double>(std::ranges::ssize(later)) / steps;
        CAPTURE(x, fold, level);
        CHECK(exact(found[3], covered ? 1.0F : 0.0F));
        CHECK((!covered || std::abs(static_cast<double>(found[0]) - level) < (center > fold - 1.5 ? 0.1 : 2e-3)));
    });
}

TEST_CASE("A mesh of thousands of patches mixes the four colors around each pixel", "[gpu][vector]") {
    constexpr std::uint32_t patches = 40;
    constexpr float step = 32.0F / patches;
    const auto level = [](std::uint32_t column, std::uint32_t row) static { return static_cast<float>((column * 7U + row * 13U) % 11U) / 10; };
    auto drawing = painted(32U, 32U, {.frame = unmoved, .count = (patches + 1U) * (patches + 1U), .columns = patches + 1U, .across = metal_wrap_mode_code_clamp, .kind = vector_paint_kind_mesh});
    drawing.mesh = std::views::indices((patches + 1U) * (patches + 1U)) | std::views::transform([&](std::uint32_t index) {
        const auto column = index % (patches + 1U);
        const auto row = index / (patches + 1U);
        const auto at = [&](float right, float down) { return packed_float2{(static_cast<float>(column) + right / 3) * step, (static_cast<float>(row) + down / 3) * step}; };
        return vector_mesh_point{.position = at(0, 0), .leading = at(-1, 0), .top = at(0, -1), .trailing = at(1, 0), .bottom = at(0, 1), .color = {level(column, row), 0, 0, 1}};
    }) | std::ranges::to<std::vector>();
    check_colors(
        drawing,
        [&](float x, float y) {
            const float column = (x + 0.5F) / step;
            const float row = (y + 0.5F) / step;
            const auto left = static_cast<std::uint32_t>(column);
            const auto above = static_cast<std::uint32_t>(row);
            const auto mixed = [&](std::uint32_t line) { return std::lerp(level(left, line), level(left + 1U, line), column - static_cast<float>(left)); };
            return std::array{std::lerp(mixed(above), mixed(above + 1U), row - static_cast<float>(above)), 0.0F, 0.0F, 1.0F};
        },
        Tolerance{.absolute = 0.01});
}

// --- [VIEWS]

TEST_CASE("A drawing of nothing shows the page", "[gpu][vector]") {
    check_colors(Drawing{24U, 24U, simd_float4{0, 0, 1, 0.25F}}, [](float, float) static { return std::array{0.0F, 0.0F, 0.25F, 0.25F}; });
}

TEST_CASE("Any part of a page has the pixels of the whole, far from the origin and across the edge of a window", "[gpu][vector]") {
    constexpr std::uint32_t width = 2'088;
    Drawing drawing{width, 24U};
    drawing.draw(drawing.path(Outline::line(std::array{simd_double2{0, 3}, simd_double2{width, 21}})), drawing.solid()).stroke = drawing.stroke({.width = 5});
    const auto whole = rendered(drawing);
    const auto part = [&](std::uint32_t left, std::uint32_t across) {
        auto view = drawing.view;
        view.origin[0] = view.place[0] = left;
        view.extent[0] = across;
        return view;
    };
    CHECK_THAT(rendered(drawing, std::array{part(0U, 700U), part(700U, width - 700U)}) | std::views::join, RangeEquals(whole | std::views::join, Tolerance{.absolute = 0.002}));
    drawing.view.transform.c2 = {.x = 30'000, .y = 30'000, .z = 1};
    drawing.view.origin[0] = drawing.view.origin[1] = 30'000U;
    CHECK_THAT(rendered(drawing) | std::views::join, RangeEquals(whole | std::views::join, exact));
}

TEST_CASE("A hundred thousand filled and stroked shapes draw", "[gpu][vector]") {
    constexpr std::uint32_t across = 400;
    constexpr std::uint32_t down = 250;
    Drawing drawing{2U * across, 2U * down};
    const auto box = drawing.path(Outline::rectangle(0.5, 0.5, 1, 1));
    const auto ink = drawing.solid();
    const auto pen = drawing.stroke({.width = 0.5F, .miter_limit = 4});
    std::ranges::for_each(std::views::indices(2U * across * down), [&](std::uint32_t shape) {
        const auto cell = shape / 2U;
        const auto row = cell / across;
        drawing.draw(box, ink).stroke = shape % 2U == 0U ? std::uint32_t{vector_none} : pen;
        drawing.nodes.back().transform.rows[2] = packed_float2{static_cast<float>(2U * (cell % across)), static_cast<float>(2U * row)};
    });
    const auto pixels = rendered(drawing);
    const auto cells = std::views::indices(across * down) | std::views::transform([&](std::uint32_t cell) {
        const auto row = cell / across;
        const auto first = std::size_t{2U} * row * 2U * across + 2UZ * (cell % across);
        return (pixels[first][3] + pixels[first + 1U][3] + pixels[first + 2U * across][3] + pixels[first + 2U * across + 1U][3]) / 4;
    });
    CHECK_THAT(cells, RangeEquals(std::vector(across * down, 0.5625F), Tolerance{.absolute = 0.005}));
}

// --- [CHANGES]

TEST_CASE("A change covers all that looks different and nothing else", "[vector]") {
    const auto [name, change, bounds, margin] = GENERATE(from_range(changes()));
    CAPTURE(name);
    const auto written = [](const Drawing& drawing, const void* previous, vector_change* changed) static {
        const auto stated = drawing.stated();
        std::vector<std::byte> block(vector_drawing_write(&stated, nullptr, nullptr, nullptr, 0U, nullptr));
        REQUIRE(vector_drawing_write(&stated, previous, changed, block.data(), block.size(), nullptr) == block.size());
        return block;
    };
    auto drawing = map();
    const auto before = written(drawing, nullptr, nullptr);
    change(drawing);
    vector_change found{};
    written(drawing, before.data(), &found);
    CAPTURE(found.bounds.x, found.bounds.y, found.bounds.z, found.bounds.w);
    CHECK(simd_equal(simd_float4(found.bounds), bounds));
    CHECK(Tolerance{.absolute = 1e-5}(found.margin, margin));
}

TEST_CASE("After a change, drawing the part of the view that shows it leaves the whole picture right", "[gpu][vector]") {
    const auto [name, change, bounds, margin] = GENERATE(from_range(changes()));
    CAPTURE(name);
    @autoreleasepool {
        auto drawing = map();
        drawing.view.transform = {.c0 = {.x = 1.5F, .y = 0.2F, .z = 0.001F}, .c1 = {.x = -0.1F, .y = 1.25F, .z = 0}, .c2 = {.x = -9.25F, .y = -3.5F, .z = 1}};
        drawing.view.background = {0.2F, 0.3F, 0.4F, 1};
        const Canvas canvas{drawing.view.extent[0], drawing.view.extent[1]};
        const auto picture = canvas.picture(drawing);
        const auto target = canvas.target();
        Canvas::prepare(*picture, std::span{&drawing.view, 1UZ});
        Canvas::draw(*picture, {.color = target});
        change(drawing);
        const auto stated = drawing.stated();
        vector_change changed{};
        test::vector::done([&](void** error) { return vector_picture_update(picture.get(), &stated, &changed, error); });
        const auto part = vector_view_changed(drawing.view, changed);
        const auto pixels = part.extent[0] * part.extent[1];
        CHECK(pixels < drawing.view.extent[0] * drawing.view.extent[1] / 2U);
        std::ranges::for_each(std::views::repeat(part, pixels > 0U ? 1 : 0), [&](const vector_view& shown) {
            Canvas::prepare(*picture, std::span{&shown, 1UZ});
            Canvas::draw(*picture, {.color = target});
        });
        CHECK_THAT(Canvas::texels(target) | std::views::join, RangeEquals(rendered(drawing) | std::views::join, Tolerance{.absolute = 0.002}));
    }
}

TEST_CASE("Bristles stay as drawn when a path is added below", "[gpu][vector]") {
    Drawing drawing{48U, 32U};
    const auto painted = [&] {
        const auto pixels = rendered(drawing);
        return pixels | std::views::drop(8 * 48) | std::ranges::to<std::vector>();
    };
    drawing.draw(drawing.path(Outline::line(std::array{simd_double2{8, 20}, simd_double2{28, 20}})), drawing.solid()).stroke =
        drawing.stroke({.width = 12, .end = {.cap = vector_cap_brushed}, .bristle_width = 0.75F, .bristle_length = 12});
    const auto alone = painted();
    drawing.draw(drawing.path(Outline::rectangle(0, 0, 8, 6)), drawing.solid());
    drawing.nodes.back().id = 9U;
    std::ranges::rotate(drawing.nodes, std::prev(drawing.nodes.end()));
    std::ranges::rotate(drawing.paths, std::prev(drawing.paths.end()));
    std::ranges::rotate(drawing.verbs, drawing.verbs.begin() + 2);
    std::ranges::rotate(drawing.points, drawing.points.begin() + 2);
    drawing.shapes[0].path = 1U;
    drawing.shapes[1].path = 0U;
    CHECK_THAT(painted() | std::views::join, RangeEquals(alone | std::views::join, exact));
}

TEST_CASE("Two strokes of one pen that state no seed end in bristles of their own", "[gpu][vector]") {
    Drawing drawing{48U, 32U};
    const auto pen = drawing.stroke({.width = 12, .end = {.cap = vector_cap_brushed}, .bristle_width = 0.75F, .bristle_length = 12});
    std::ranges::for_each(std::array{8.0, 24.0}, [&](double down) {
        drawing.draw(drawing.path(Outline::line(std::array{simd_double2{8, down}, simd_double2{28, down}})), drawing.solid()).stroke = pen;
        drawing.nodes.back().id = 1U;
    });
    const auto pixels = rendered(drawing);
    CHECK_FALSE(std::ranges::equal(pixels | std::views::take(16 * 48) | std::views::join, pixels | std::views::drop(16 * 48) | std::views::join));
}

// --- [RESULTS]

TEST_CASE("One draw fills color, coverage whatever the opacity, and the names of nodes", "[gpu][vector]") {
    @autoreleasepool {
        Drawing drawing{16U, 8U, simd_float4{0, 0, 0, 1}};
        drawing.draw(drawing.path(Outline::rectangle(2.5, 0, 6, 8)), drawing.solid(1, 0, 0, 0.25F));
        drawing.draw(drawing.path(Outline::rectangle(6.25, 0, 5, 8)), drawing.solid(0, 1, 0, 0.5F));
        const Canvas canvas{16U, 8U};
        const auto picture = canvas.picture(drawing);
        const auto color = canvas.target();
        const auto coverage = canvas.target();
        const auto identity = canvas.target(MTLPixelFormatR32Uint);
        Canvas::prepare(*picture, std::span{&drawing.view, 1UZ});
        Canvas::draw(*picture, {.color = color, .coverage = coverage, .identity = identity});
        const auto row = [](const auto& texels) static { return texels | std::views::drop(4 * 16) | std::views::take(16); };
        const auto inked = Canvas::texels(color);
        const auto covered = Canvas::texels(coverage);
        const auto names = Canvas::texels<std::uint32_t>(identity);
        std::ranges::for_each(std::views::zip(std::views::indices(16), row(inked), row(covered)), [](const auto& pixel) static {
            const auto& [column, tone, share] = pixel;
            const auto x = static_cast<float>(column);
            const float both = overlap(x, 6.25F, 8.5F);
            CAPTURE(column);
            CHECK_THAT(tone, RangeEquals(std::array{0.25F * (overlap(x, 2.5F, 8.5F) - 0.5F * both), 0.5F * overlap(x, 6.25F, 11.25F), 0.0F, 1.0F}, Tolerance{.absolute = 0.012}));
            CHECK(Tolerance{.absolute = 0.012}(share[0], overlap(x, 2.5F, 11.25F)));
        });
        const auto named = std::array{0UZ, 4UZ, 6UZ, 10UZ, 12UZ} | std::views::transform([&](std::size_t column) { return names[4UZ * 16UZ + column]; });
        CHECK_THAT(named, RangeEquals(std::array<std::uint32_t, 5>{0U, 1U, 2U, 2U, 0U}));
    }
}

TEST_CASE("Distance, direction and coverage are those of the outline all nodes leave together, in the view, beside it and across a window", "[gpu][vector]") {
    struct Placement {
        std::uint32_t width;
        double right;
        double down;
    };

    constexpr std::uint32_t side = 48;
    constexpr double reach = 24;
    const auto [name, draw, depth] = GENERATE(from_range(bounded_drawings()));
    const auto [width, right, down] = GENERATE(values<Placement>({{48U, 0, 0}, {48U, -52.5, 6.25}, {2'048U, 2'000, 0}}));
    CAPTURE(name, right, down);
    @autoreleasepool {
        Drawing drawing{width, side};
        draw(drawing);
        drawing.view.transform.c2 = {.x = static_cast<float>(right), .y = static_cast<float>(down), .z = 1};
        drawing.view.spread = static_cast<float>(reach);
        const Canvas canvas{width, side};
        const auto picture = canvas.picture(drawing);
        const auto target = canvas.target();
        Canvas::prepare(*picture, std::span{&drawing.view, 1UZ});
        Canvas::draw(*picture, {.distance = target});
        const auto texels = Canvas::texels(target);
        const simd_double2 moved{right, down};
        std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t pixel) {
            const auto row = pixel / side;
            const auto column = width - side + pixel % side;
            const simd_double2 corner = simd_double2{static_cast<double>(column), static_cast<double>(row)} - moved;
            const simd_double4 found = simd_double(simd_float4{texels[row * width + column][0], texels[row * width + column][1], texels[row * width + column][2], texels[row * width + column][3]});
            const double expected = depth(corner + 0.5);
            CAPTURE(column, row, found.x, expected);
            CHECK(std::abs(found.x - std::clamp(expected, -reach, reach)) < 0.02);
            CHECK(std::abs(found.w - share_of(corner, [&](simd_double2 at) { return depth(at) < 0; })) < 0.04);
            CHECK((std::abs(expected) > reach - 0.1 || std::abs(depth(corner + 0.5 - found.x * found.yz)) < 0.03));
        });
    }
}

TEST_CASE("A stroke answers with the way along it, the way off its middle, its half width and its heading", "[gpu][vector]") {
    constexpr std::uint32_t side = 48;
    constexpr double half_width = 3;
    const auto [name, outline, whole, scene, place] = GENERATE(from_range(followed_strokes()));
    CAPTURE(name);
    @autoreleasepool {
        Drawing drawing{side, side};
        drawing.draw(drawing.path(outline), drawing.solid()).stroke = drawing.stroke({.width = 2 * static_cast<float>(half_width)});
        drawing.view.transform = scene;
        drawing.view.strokes = 1U;
        const Canvas canvas{side, side};
        const auto picture = canvas.picture(drawing);
        const auto target = canvas.target();
        Canvas::prepare(*picture, std::span{&drawing.view, 1UZ});
        Canvas::draw(*picture, {.stroke = target});
        const auto texels = Canvas::texels(target);
        std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t pixel) {
            const auto expected = place(simd_double2{pixel % side + 0.5, pixel / side + 0.5});
            const auto [along, away, half, heading] = texels[pixel];
            const bool inside = std::abs(expected.y) < half_width - 0.01 && expected.x > 0.5 && expected.x < whole - 0.5;
            const bool beyond = std::abs(expected.y) > half_width + 0.01 || expected.x < -half_width - 0.01 || expected.x > whole + half_width + 0.01;
            CAPTURE(pixel % side, pixel / side, along, away, half, heading, expected.x, expected.y);
            CHECK((!inside || (std::abs(along - expected.x) < 0.02 && std::abs(away - expected.y) < 0.02 && std::abs(half - half_width) < 0.001)));
            CHECK((!inside || (std::abs(std::cos(heading) - expected.z) < 0.01 && std::abs(std::sin(heading) - expected.w) < 0.01)));
            CHECK((!beyond || (along == 0 && away == 0 && half == 0 && heading == 0)));
        });
    }
}

TEST_CASE("A query names the nodes at each point from the top down, within their clips and as far as it reaches", "[gpu][vector]") {
    Drawing drawing{48U, 48U};
    const auto ink = drawing.solid();
    drawing.draw(drawing.path(Outline::rectangle(4, 4, 20, 20)), ink);
    drawing.draw(drawing.path(Outline::rectangle(10, 10, 30, 20)), ink);
    drawing.group({.clip = drawing.path(Outline::rectangle(0, 0, 16, 48))}, [&] { drawing.draw(drawing.path(Outline::rectangle(8, 6, 36, 14)), ink); });
    const std::array<packed_float2, 3> points{simd_float2{12.5F, 12}, simd_float2{18, 12}, simd_float2{26, 8}};
    constexpr Hit none{vector_none, 3, 0, 0};
    CHECK((hits_of(drawing, points, 4U, 3) | std::views::transform(Hit::of) | std::ranges::to<std::vector>())
          == std::vector<Hit>{{4, -3, 0, 0}, {2, -2, 0, -1}, {1, -3, 0, 0}, none, {4, 2, 1, 0}, {2, -2, 0, -1}, {1, -3, 0, 0}, none, {2, 2, 0, -1}, {1, 2, 1, 0}, none, none});
    CHECK((hits_of(drawing, std::span{points}.first(2U), 2U, 0) | std::views::transform(Hit::of) | std::ranges::to<std::vector>())
          == std::vector<Hit>{{4, 0, 0, 0}, {2, 0, 0, 0}, {2, 0, 0, 0}, {1, 0, 0, 0}});
}

TEST_CASE("A query takes points where a pointer lies on the page, whatever places the drawing there", "[gpu][vector]") {
    Drawing drawing{32U, 32U};
    drawing.draw(drawing.path(Outline::rectangle(0, 0, 64, 64)), drawing.solid());
    drawing.draw(drawing.path(Outline::rectangle(10, 10, 4, 4)), drawing.solid());
    drawing.view.transform = {.c0 = {.x = 4, .y = 0, .z = 0}, .c1 = {.x = 0, .y = 4, .z = 0}, .c2 = {.x = 60, .y = 60, .z = 1}};
    std::ranges::copy(std::array{90U, 90U}, std::begin(drawing.view.origin));
    CHECK((hits_of(drawing, std::array<packed_float2, 2>{simd_float2{102, 108}, simd_float2{98, 108}}, 1U, 4) | std::views::transform(Hit::of) | std::ranges::to<std::vector>())
          == std::vector<Hit>{{2, -2, -1, 0}, {2, 2, -1, 0}});
}

TEST_CASE("A query finds a node past the edge of a window, and the copy of a cell a point lies on", "[gpu][vector]") {
    Drawing wide{2'100U, 16U};
    wide.draw(wide.path(Outline::rectangle(2'050, 4, 10, 8)), wide.solid());
    CHECK(Hit::of(hits_of(wide, std::array<packed_float2, 1>{simd_float2{2'047, 8}}, 1U, 4).front()) == Hit{1, 3, -1, 0});
    Drawing repeated{48U, 48U};
    repeated.copies({.column = {16, 0}, .row = {0, 16}}, [&] { repeated.draw(repeated.path(Outline::rectangle(2, 2, 8, 8)), repeated.solid()); });
    const auto hit = hits_of(repeated, std::array<packed_float2, 1>{simd_float2{37, 21}}, 1U, 0).front();
    CHECK(hit.id == 2U);
    CHECK(hit.node == 1U);
    CHECK(hit.copy == 0U);
    CHECK(hit.cell[0] == 2);
    CHECK(hit.cell[1] == 1);
}

}
