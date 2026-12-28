#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <limits>
#include <numbers>
#include <numeric>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#include "graphics/shading/color/blending.h"
#include "graphics/shading/primitives.h"
#include "graphics/vector/drawings.h"
#include "graphics/vector/paints.h"
#include "graphics/vector/paths.h"
#include "metal/operation.hpp"
#include "metal/pictures.hpp"
#include "testing/tolerance.hpp"

namespace {

using test::metal::Operation_stage;

// --- [VALUES] --------------------------------------------------------------------------

constexpr double lattice_tolerance = 0.012;
constexpr double sampled_tolerance = 0.04;
constexpr metal_packed_float3x2 identity{.rows = {{1, 0}, {0, 1}, {0, 0}}};

// --- [TYPES] ---------------------------------------------------------------------------

struct Drawing {
    simd_uint2 viewport{};
    metal_packed_float3x3 scene{.c0 = {.x = 1, .y = 0, .z = 0}, .c1 = {.x = 0, .y = 1, .z = 0}, .c2 = {.x = 0, .y = 0, .z = 1}};
    simd_uint2 origin{};
    simd_float4 background{0, 0, 1, 0.25F};
    std::vector<vector_verb> verbs{};
    std::vector<packed_float2> points{};
    std::vector<float> weights{};
    std::vector<vector_path> paths{};
    std::vector<vector_node> nodes{};
    std::vector<vector_shape> shapes{};
    std::vector<vector_group> groups{};
    std::vector<vector_instances> instances{};
    std::vector<vector_placement> placements{};
    std::vector<vector_stroke> strokes{};
    std::vector<float> dashes{};
    std::vector<vector_width> widths{};
    std::vector<vector_paint> paints{};
    std::vector<vector_stop> stops{};
    std::vector<vector_mesh_point> mesh{};

    // --- [PATHS]

    auto contour(std::span<const vector_curve> pieces, bool closed) -> std::uint32_t {
        const auto before = verbs.size();
        verbs.push_back(vector_verb_move);
        points.push_back(pieces.front().start);
        std::ranges::for_each(pieces, [this](const vector_curve& piece) {
            verbs.push_back(vector_verb_cubic);
            points.append_range(std::array{piece.start_control, piece.end_control, piece.end});
        });
        verbs.append_range(std::views::repeat(vector_verb_close, closed ? 1 : 0));
        return static_cast<std::uint32_t>(verbs.size() - before);
    }

    auto outline(std::span<const vector_curve> pieces, bool closed = true, std::size_t contours = 1U) -> std::uint32_t {
        const auto each = pieces.size() / contours;
        const auto count = std::ranges::fold_left(std::views::indices(contours), 0U, [&](std::uint32_t held, std::size_t at) { return held + contour(pieces.subspan(at * each, each), closed); });
        paths.push_back({.verb_count = count});
        return static_cast<std::uint32_t>(paths.size() - 1U);
    }

    // --- [PAINTS]

    auto paint(std::invocable<vector_paint&> auto change) -> std::uint32_t {
        auto& ink = paints.emplace_back();
        ink.frame = identity;
        ink.tint = simd_float4{1, 1, 1, 1};
        ink.across = metal_wrap_mode_code_clamp;
        ink.interpolation = vector_interpolation_encoded;
        std::invoke(change, ink);
        return static_cast<std::uint32_t>(paints.size() - 1U);
    }

    auto solid(float red, float green, float blue, float alpha) -> std::uint32_t {
        return paint([&](vector_paint& ink) { ink.tint = simd_float4{red, green, blue, alpha}; });
    }

    auto stroke(std::invocable<vector_stroke&> auto change) -> std::uint32_t {
        std::invoke(change, strokes.emplace_back());
        return static_cast<std::uint32_t>(strokes.size() - 1U);
    }

    // --- [NODES]

    auto node(vector_node_kind kind, std::size_t item) -> vector_node& {
        return nodes.emplace_back(vector_node{
            .transform = identity, .opacity = 1, .kind = kind, .blend_mode = blending_mode_code_normal, .item = static_cast<std::uint32_t>(item), .id = static_cast<std::uint32_t>(nodes.size())
        });
    }

    auto draw(std::uint32_t path, std::uint32_t ink, Blending_mode_code mode = blending_mode_code_normal, vector_fill_rule rule = vector_fill_rule_nonzero) -> vector_shape& {
        node(vector_node_kind_shape, shapes.size()).blend_mode = mode;
        return shapes.emplace_back(vector_shape{.path = path, .stroke = vector_none, .paint = ink, .fill_rule = rule});
    }

    template <std::invocable Mask, std::invocable Content>
    auto group(const vector_group& stated, Mask mask, Content content) -> vector_node& {
        const auto place = nodes.size();
        const auto row = groups.size();
        node(vector_node_kind_group, row);
        groups.push_back(stated);
        std::invoke(mask);
        groups[row].mask_count = static_cast<std::uint32_t>(nodes.size() - place - 1U);
        std::invoke(content);
        nodes[place].count = static_cast<std::uint32_t>(nodes.size() - place - 1U);
        return nodes[place];
    }

    template <std::invocable Content>
    auto group(const vector_group& stated, Content content) -> vector_node& {
        return group(stated, [] static {}, std::move(content));
    }

    template <std::invocable Content>
    auto copies(const vector_instances& stated, Content content) -> vector_node& {
        const auto place = nodes.size();
        node(vector_node_kind_instances, instances.size());
        instances.push_back(stated);
        std::invoke(content);
        nodes[place].count = static_cast<std::uint32_t>(nodes.size() - place - 1U);
        return nodes[place];
    }

    // --- [VIEWS]

    auto stated() const -> vector_drawing {
        return {
            .paths =
                {.paths = paths.data(),
                    .path_count = paths.size(),
                    .verbs = verbs.data(),
                    .verb_count = verbs.size(),
                    .points = points.data(),
                    .point_count = points.size(),
                    .weights = weights.data(),
                    .weight_count = weights.size()},
            .nodes = nodes.data(),
            .node_count = nodes.size(),
            .shapes = shapes.data(),
            .shape_count = shapes.size(),
            .groups = groups.data(),
            .group_count = groups.size(),
            .instances = instances.data(),
            .instances_count = instances.size(),
            .placements = placements.data(),
            .placement_count = placements.size(),
            .strokes = strokes.data(),
            .stroke_count = strokes.size(),
            .dashes = dashes.data(),
            .dash_count = dashes.size(),
            .widths = widths.data(),
            .width_count = widths.size(),
            .paints = paints.data(),
            .paint_count = paints.size(),
            .stops = stops.data(),
            .stop_count = stops.size(),
            .mesh_points = mesh.data(),
            .mesh_point_count = mesh.size(),
            .encoding = {}
        };
    }

    auto view() const -> vector_view { return {.transform = scene, .background = background, .origin = {origin.x, origin.y}, .extent = {viewport.x, viewport.y}, .regions = 64U, .flatness = 0x1p-9F}; }
};

struct Answer {
    std::uint32_t id;
    float distance;
    std::array<float, 2> direction;

    static auto of(const vector_hit& hit) -> Answer {
        const auto rounded = [](float value) static { return std::round(value * 64) / 64 + 0.0F; };
        return {hit.copy == vector_none ? std::uint32_t{vector_none} : hit.id, rounded(hit.distance), {rounded(hit.direction.x), rounded(hit.direction.y)}};
    }

    auto operator==(const Answer&) const -> bool = default;
};

constexpr auto none = [](float reach) static { return Answer{vector_none, reach, {0, 0}}; };

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto polygon = [](std::span<const simd_float2> corners) static {
    return std::views::indices(corners.size())
           | std::views::transform([corners](std::size_t at) { return vector_line(corners[at], corners[(at + 1U) % corners.size()]); })
           | std::ranges::to<std::vector>();
};

constexpr auto rectangle = [](float x, float y, float width, float height) static {
    const std::array<simd_float2, 4> corners{{{x, y}, {x + width, y}, {x + width, y + height}, {x, y + height}}};
    return polygon(corners);
};

constexpr auto polyline = [](std::span<const simd_float2> points) static { return points | std::views::adjacent_transform<2>(vector_line) | std::ranges::to<std::vector>(); };

constexpr auto coverage = [](float pixel, float start, float end) static { return std::max(0.0F, std::min(pixel + 1, end) - std::max(pixel, start)); };

auto drawn(const Drawing& drawing, std::vector<vector_view> views, vector_picture_role role, simd_uint2 extent) -> std::vector<std::array<float, 4>> {
    @autoreleasepool {
        const Operation_stage stage{extent.x, extent.y};
        const auto block = test::metal::block_of(drawing.stated());
        CAPTURE(block.error_or(""));
        REQUIRE(block);
        const id<MTLTexture> target = stage.plane();
        test::metal::Picture_run picture{stage.session.get(), stage.device, *block, std::move(views), extent.x, extent.y};
        const auto outcome = picture.draw(role, target);
        CAPTURE(outcome.error_or(""));
        REQUIRE(outcome);
        std::vector<std::array<float, 4>> texels(std::size_t{extent.x} * extent.y);
        [target getBytes:texels.data() bytesPerRow:extent.x * sizeof(texels.front()) fromRegion:MTLRegionMake2D(0U, 0U, extent.x, extent.y) mipmapLevel:0U];
        return texels;
    }
}

auto rendered(const Drawing& drawing, vector_picture_role role = vector_picture_role_color) -> std::vector<std::array<float, 4>> { return drawn(drawing, {drawing.view()}, role, drawing.viewport); }

auto hits_of(const Drawing& drawing, std::span<const packed_float2> points, std::uint32_t hit_count, float reach) -> std::vector<vector_hit> {
    @autoreleasepool {
        const Operation_stage stage{drawing.viewport.x, drawing.viewport.y};
        const auto block = test::metal::block_of(drawing.stated());
        CAPTURE(block.error_or(""));
        REQUIRE(block);
        test::metal::Picture_run picture{stage.session.get(), stage.device, *block, {drawing.view()}, drawing.viewport.x, drawing.viewport.y};
        const auto hits = picture.hits(points, hit_count, reach);
        CAPTURE(hits.error_or({}).size());
        REQUIRE(hits);
        return *hits;
    }
}

auto answers_to(const Drawing& drawing, std::span<const packed_float2> points, std::uint32_t hit_count, float reach) -> std::vector<Answer> {
    return hits_of(drawing, points, hit_count, reach) | std::views::transform(Answer::of) | std::ranges::to<std::vector>();
}

template <int Side = 32, typename Inside>
auto supersampled(simd_uint2 viewport, Inside inside) -> std::vector<double> {
    return std::views::indices(viewport.x * viewport.y) | std::views::transform([=](std::uint32_t pixel) {
        const auto inked = std::ranges::count_if(std::views::indices(Side * Side), [&](int sample) {
            const double x = pixel % viewport.x + (sample % Side + 0.5) / Side;
            const auto row = pixel / viewport.x;
            const int lane = sample / Side;
            const double y = row + (lane + 0.5) / Side;
            return inside(simd_double2{x, y});
        });
        return static_cast<double>(inked) / (Side * Side);
    }) | std::ranges::to<std::vector>();
}

auto check_alpha(const std::vector<std::array<float, 4>>& pixels, const std::vector<double>& expected, double tolerance) -> void {
    const auto alpha = pixels | std::views::transform([](const auto& pixel) static { return static_cast<double>(pixel[3]); });
    CHECK_THAT(alpha, Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = tolerance}));
}

constexpr auto from_segment = [](simd_double2 at, simd_double2 start, simd_double2 end) static {
    const simd_double2 along = end - start;
    return simd_distance(at, start + std::clamp(simd_dot(at - start, along) / simd_length_squared(along), 0.0, 1.0) * along);
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Fill and stroke share the exact area their edges cut from a pixel", "[gpu][vector]") {
    const float width = GENERATE(0.25F, 1.0F, 3.0F);
    const float edge = GENERATE(2.0F, 2.25F, 2.5F);
    CAPTURE(width, edge);
    Drawing drawing{.viewport = {13, 16}};
    const auto box = drawing.outline(rectangle(edge, 4, 8, 8));
    drawing.draw(box, drawing.solid(1, 0, 0, 0.5F));
    auto& line = drawing.draw(box, drawing.solid(0, 1, 0, 0.5F));
    line.stroke = drawing.stroke([&](vector_stroke& pen) {
        pen.width = width;
        pen.miter_limit = 4;
    });
    const auto pixels = rendered(drawing);
    std::ranges::for_each(std::views::indices(6UZ), [&](std::size_t column) {
        const auto left = static_cast<float>(column);
        const float green = 0.5F * coverage(left, edge - width / 2, edge + width / 2);
        const float red = 0.5F * std::clamp(left + 1 - edge, 0.0F, 1.0F) - 0.25F * coverage(left, edge, edge + width / 2);
        const float blue = (1 - red - green) / 4;
        CAPTURE(column);
        CHECK_THAT(pixels[8UZ * drawing.viewport.x + column], Catch::Matchers::RangeEquals(std::array{red, green, blue, red + green + blue}, test::Tolerance{.absolute = 2 * lattice_tolerance}));
    });
}

TEST_CASE("Overlapping contours follow the fill rule and agree with dense samples", "[gpu][vector]") {
    const auto rule = GENERATE(vector_fill_rule_nonzero, vector_fill_rule_evenodd);
    CAPTURE(rule);
    const auto star = std::views::indices(5) | std::views::transform([](int at) static {
        const double turn = at * 4 * std::numbers::pi / 5 + 0.3;
        return simd_float2{static_cast<float>(24.3 + 21 * std::cos(turn)), static_cast<float>(23.6 + 21 * std::sin(turn))};
    }) | std::ranges::to<std::vector>();
    Drawing drawing{.viewport = {48, 48}, .background = {}};
    drawing.draw(drawing.outline(polygon(star)), drawing.solid(1, 1, 1, 1), blending_mode_code_normal, rule);
    const auto winding = [&](simd_double2 at) {
        const auto crossed = std::views::indices(star.size()) | std::views::transform([&](std::size_t index) {
            const simd_double2 start = simd_double(star[index]);
            const simd_double2 end = simd_double(star[(index + 1U) % star.size()]);
            const bool spans = (start.y <= at.y) != (end.y <= at.y);
            return spans && start.x + (at.y - start.y) / (end.y - start.y) * (end.x - start.x) < at.x ? (start.y < end.y ? 1 : -1) : 0;
        });
        const int total = std::ranges::fold_left(crossed, 0, std::plus{});
        return rule == vector_fill_rule_evenodd ? total % 2 != 0 : total != 0;
    };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, winding), sampled_tolerance);
}

TEST_CASE("A single curve that ends where it starts encloses its loop", "[gpu][vector]") {
    constexpr std::array<simd_double2, 4> controls{{{6.3, 4.2}, {58.1, 12.7}, {9.4, 61.6}, {6.3, 4.2}}};
    constexpr int steps = 2'000;
    const auto line = std::views::indices(steps + 1) | std::views::transform([&](int step) {
        const double t = static_cast<double>(step) / steps;
        const double left = 1 - t;
        return left * left * left * controls[0] + 3 * left * left * t * controls[1] + 3 * left * t * t * controls[2] + t * t * t * controls[3];
    }) | std::ranges::to<std::vector>();
    Drawing drawing{.viewport = {40, 40}, .background = {}};
    const auto loop = std::views::single(vector_cubic(simd_float(controls[0]), simd_float(controls[1]), simd_float(controls[2]), simd_float(controls[3])));
    drawing.draw(drawing.outline(loop), drawing.solid(1, 1, 1, 1));
    const auto inside = [&](simd_double2 at) {
        return std::ranges::count_if(line | std::views::adjacent<2>, [at](const auto& ends) {
            const auto& [start, end] = ends;
            return (start.y <= at.y) != (end.y <= at.y) && start.x + (at.y - start.y) / (end.y - start.y) * (end.x - start.x) < at.x;
        }) % 2 != 0;
    };
    const auto expected = supersampled<8>(drawing.viewport, inside);
    REQUIRE(std::ranges::max(expected) == 1.0);
    check_alpha(rendered(drawing), expected, 0.08);
}

TEST_CASE("A circle of four conics keeps its radius at a size four cubics miss by two pixels", "[gpu][vector]") {
    constexpr float radius = 8'000;
    const float turn = GENERATE(0.33F, 0.785F);
    CAPTURE(turn);
    const float weight = std::numbers::sqrt2_v<float> / 2;
    const simd_float2 center = simd_float2{16, 16} - radius * simd_float2{std::cos(turn), std::sin(turn)};
    const auto at = [=](float x, float y) -> packed_float2 { return center + radius * simd_float2{x, y}; };
    const std::array verbs{vector_verb_move, vector_verb_conic, vector_verb_conic, vector_verb_conic, vector_verb_conic, vector_verb_close};
    const std::array points{at(1, 0), at(1, 1), at(0, 1), at(-1, 1), at(-1, 0), at(-1, -1), at(0, -1), at(1, -1), at(1, 0)};
    const std::array weights{weight, weight, weight, weight};
    Drawing drawing{.viewport = {32, 32}, .background = {}, .verbs = {verbs.begin(), verbs.end()}, .weights = {weights.begin(), weights.end()}};
    drawing.points.assign_range(points);
    drawing.paths.push_back({.verb_count = verbs.size()});
    drawing.draw(0U, drawing.solid(1, 1, 1, 1));
    const auto inside = [=](simd_double2 point) { return simd_distance(point, simd_double(center)) <= static_cast<double>(radius); };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), sampled_tolerance);
}

TEST_CASE("Strokes drawn over themselves cover each point once, level runs included", "[gpu][vector]") {
    const std::array<simd_float2, 4> bend{{{2, 7.1F}, {11.4F, 8.47F}, {20, 8.47F}, {29, 12}}};
    const auto passes = GENERATE(1U, 2U, 3U);
    CAPTURE(passes);
    Drawing drawing{.viewport = {32, 16}, .background = {}};
    const auto pieces = polyline(bend);
    const auto there = std::views::repeat(pieces, passes) | std::views::join | std::ranges::to<std::vector>();
    const auto first = drawing.outline(there, false, passes);
    drawing.draw(first, drawing.solid(1, 1, 1, 1)).stroke = drawing.stroke([](vector_stroke& pen) static {
        pen.width = 2.2F;
        pen.start.cap = pen.end.cap = vector_cap_round;
        pen.join = vector_join_round;
    });
    const auto inside = [&](simd_double2 at) {
        return std::ranges::any_of(bend | std::views::adjacent<2>, [at](const auto& ends) { return from_segment(at, simd_double(std::get<0>(ends)), simd_double(std::get<1>(ends))) <= 1.1; });
    };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), sampled_tolerance);
}

TEST_CASE("Dashes keep their arc length around a circle", "[gpu][vector]") {
    constexpr float radius = 20;
    constexpr float handle = 0.551915F * radius;
    constexpr simd_float2 center{24.3F, 23.8F};
    const auto at = [=](float x, float y) { return center + simd_float2{x, y}; };
    const std::array quarters{
        vector_cubic(at(radius, 0), at(radius, handle), at(handle, radius), at(0, radius)),
        vector_cubic(at(0, radius), at(-handle, radius), at(-radius, handle), at(-radius, 0)),
        vector_cubic(at(-radius, 0), at(-radius, -handle), at(-handle, -radius), at(0, -radius)),
        vector_cubic(at(0, -radius), at(handle, -radius), at(radius, -handle), at(radius, 0))
    };
    constexpr double period = 2 * std::numbers::pi * static_cast<double>(radius) / 12;
    Drawing drawing{.viewport = {48, 48}, .background = {}, .dashes = {static_cast<float>(period * 0.6), static_cast<float>(period * 0.4)}};
    drawing.draw(drawing.outline(quarters), drawing.solid(1, 1, 1, 1)).stroke = drawing.stroke([](vector_stroke& pen) static {
        pen.width = 5;
        pen.dash_count = 2;
    });
    const auto inside = [=](simd_double2 point) {
        const simd_double2 from = point - simd_double(center);
        const double turn = std::atan2(from.y, from.x) / (2 * std::numbers::pi);
        const double phase = 12 * (turn < 0 ? turn + 1 : turn);
        return std::abs(simd_length(from) - static_cast<double>(radius)) <= 2.5 && phase - std::floor(phase) < 0.6;
    };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), 0.05);
}

TEST_CASE("Dashes follow arc length on a long curve, drawing nothing where only its hull is in view", "[gpu][vector]") {
    const float shift = GENERATE(0.0F, 24.0F);
    CAPTURE(shift);
    constexpr double on = 5;
    constexpr double off = 3;
    constexpr int steps = 4'000;
    const auto along = [shift](double t) { return simd_double2{70 * t * t * t, 70 * (1 - t) * (1 - t) * (1 - t)} - 30 + static_cast<double>(shift); };
    const auto line = std::views::indices(steps + 1) | std::views::transform([&](int step) { return along(static_cast<double>(step) / steps); }) | std::ranges::to<std::vector>();
    const auto pieces = line | std::views::pairwise_transform([](simd_double2 one, simd_double2 other) static { return simd_distance(one, other); }) | std::ranges::to<std::vector>();
    std::vector<double> traveled(line.size());
    std::partial_sum(pieces.begin(), pieces.end(), std::next(traveled.begin()));
    Drawing drawing{.viewport = {16, 16}, .background = {}, .dashes = {static_cast<float>(on), static_cast<float>(off)}};
    const simd_float2 start{shift - 30, shift + 40};
    const simd_float2 corner{shift - 30, shift - 30};
    const auto path = drawing.outline(std::views::single(vector_cubic(start, corner, corner, simd_float2{shift + 40, shift - 30})), false);
    drawing.draw(path, drawing.solid(1, 1, 1, 1)).stroke = drawing.stroke([](vector_stroke& pen) static {
        pen.width = 3;
        pen.dash_count = 2;
    });
    const auto inside = [&](simd_double2 at) {
        const auto nearest = std::ranges::min_element(line, {}, [at](simd_double2 point) { return simd_distance_squared(at, point); });
        return simd_distance(at, *nearest) <= 1.5 && std::fmod(traveled[static_cast<std::size_t>(nearest - line.begin())], on + off) < on;
    };
    const auto expected = supersampled<8>(drawing.viewport, inside);
    REQUIRE((std::ranges::max(expected) > 0) == (shift > 0));
    check_alpha(rendered(drawing), expected, 0.08);
}

TEST_CASE("Dashes measure a straight curve by its length wherever its controls sit on the line", "[gpu][vector]") {
    const auto controls = GENERATE(simd_float2{4, 6}, simd_float2{22, 42}, simd_float2{50, 60});
    CAPTURE(controls.x, controls.y);
    Drawing drawing{.viewport = {64, 16}, .background = {}, .dashes = {5, 3}};
    drawing.draw(drawing.outline(std::views::single(vector_cubic(simd_float2{2, 8}, simd_float2{controls.x, 8}, simd_float2{controls.y, 8}, simd_float2{62, 8})), false), drawing.solid(1, 1, 1, 1))
        .stroke = drawing.stroke([](vector_stroke& pen) static {
        pen.width = 3;
        pen.dash_count = 2;
    });
    const auto inside = [](simd_double2 at) static { return std::abs(at.y - 8) <= 1.5 && at.x >= 2 && at.x <= 62 && std::fmod(at.x - 2, 8.0) < 5; };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), sampled_tolerance);
}

TEST_CASE("Dashes in pixels keep their length along a line and a curve that recede", "[gpu][vector]") {
    const auto controls = GENERATE(std::array<simd_double2, 4>{{{-20, 2}, {-8, 14}, {4, 26}, {16, 38}}}, std::array<simd_double2, 4>{{{-24, 2}, {30, 6}, {-20, 40}, {24, 44}}});
    constexpr double on = 5;
    constexpr double off = 3;
    constexpr int steps = 1'000;
    const auto shown = [](simd_double2 at) static {
        const double depth = 1 + 0.03 * at.y;
        return simd_double2{(at.x + 32 * depth) / depth, (4 * depth + 1.6 * at.y) / depth};
    };
    const auto line = std::views::indices(steps + 1) | std::views::transform([&](int step) {
        const double t = static_cast<double>(step) / steps;
        const double left = 1 - t;
        return shown(left * left * left * controls[0] + 3 * left * left * t * controls[1] + 3 * left * t * t * controls[2] + t * t * t * controls[3]);
    }) | std::ranges::to<std::vector>();
    const auto pieces = line | std::views::pairwise_transform([](simd_double2 one, simd_double2 other) static { return simd_distance(one, other); }) | std::ranges::to<std::vector>();
    std::vector<double> traveled(line.size());
    std::partial_sum(pieces.begin(), pieces.end(), std::next(traveled.begin()));
    Drawing drawing{
        .viewport = {64, 48},
        .scene = {.c0 = {.x = 1, .y = 0, .z = 0}, .c1 = {.x = 32 * 0.03F, .y = 4 * 0.03F + 1.6F, .z = 0.03F}, .c2 = {.x = 32, .y = 4, .z = 1}},
        .background = {},
        .dashes = {static_cast<float>(on), static_cast<float>(off)}
    };
    const auto path = std::views::single(vector_cubic(simd_float(controls[0]), simd_float(controls[1]), simd_float(controls[2]), simd_float(controls[3])));
    drawing.draw(drawing.outline(path, false), drawing.solid(1, 1, 1, 1)).stroke = drawing.stroke([](vector_stroke& pen) static {
        pen.width = 3;
        pen.dash_count = 2;
        pen.space = vector_width_space_pixels;
    });
    const auto inside = [&](simd_double2 at) {
        const auto nearest = std::ranges::min_element(line, {}, [at](simd_double2 point) { return simd_distance_squared(at, point); });
        const bool beyond = nearest == line.begin() || std::next(nearest) == line.end();
        return !beyond && simd_distance(at, *nearest) <= 1.5 && std::fmod(traveled[static_cast<std::size_t>(nearest - line.begin())], on + off) < on;
    };
    check_alpha(rendered(drawing), supersampled<8>(drawing.viewport, inside), 0.08);
}

TEST_CASE("Dash patterns longer than a line are drawn whole, and one that ends at a path's start leaves no mark", "[gpu][vector]") {
    Drawing drawing{.viewport = {80, 24}, .background = {}};
    const auto lengths = std::views::indices(70) | std::views::transform([](int at) static { return at % 2 == 0 ? 1.0F + static_cast<float>(at % 3) : 1.0F; }) | std::ranges::to<std::vector>();
    drawing.dashes = lengths;
    drawing.dashes.append_range(std::array{5.0F, 3.0F});
    const auto dashed = [&](float height, std::uint32_t first, std::uint32_t count, float phase) {
        drawing.draw(drawing.outline(std::views::single(vector_line(simd_float2{4, height}, simd_float2{76, height})), false), drawing.solid(1, 1, 1, 1)).stroke =
            drawing.stroke([&](vector_stroke& pen) {
                pen.width = 3;
                pen.first_dash = first;
                pen.dash_count = count;
                pen.dash_phase = phase;
            });
    };
    dashed(6, 0, 70, 0);
    dashed(18, 70, 2, 5);
    std::vector<double> ends(lengths.size());
    std::partial_sum(lengths.begin(), lengths.end(), ends.begin());
    const auto inside = [&](simd_double2 at) {
        const double along = at.x - 4;
        const bool within = along >= 0 && along <= 72;
        const auto entry = std::ranges::upper_bound(ends, along) - ends.begin();
        return within && ((std::abs(at.y - 6) <= 1.5 && entry % 2 == 0) || (std::abs(at.y - 18) <= 1.5 && std::fmod(along + 5, 8.0) < 5));
    };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), sampled_tolerance);
}

TEST_CASE("Dashes of no length leave a round dot at every period, corners included", "[gpu][vector]") {
    Drawing drawing{.viewport = {24, 24}, .background = {}, .dashes = {0, 6}};
    drawing.draw(drawing.outline(rectangle(6, 6, 12, 12)), drawing.solid(1, 1, 1, 1)).stroke = drawing.stroke([](vector_stroke& pen) static {
        pen.width = 3;
        pen.dash_count = 2;
        pen.start.cap = pen.end.cap = vector_cap_round;
    });
    const auto inside = [](simd_double2 at) static {
        return std::ranges::any_of(std::views::indices(9), [at](int dot) {
            const int row = dot / 3;
            return dot != 4 && simd_distance(at, simd_double2{6.0 + 6 * (dot % 3), 6.0 + 6 * row}) <= 1.5;
        });
    };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), sampled_tolerance);
}

TEST_CASE("Fitted dots stand on both ends of a line and in every corner of a closed one", "[gpu][vector]") {
    Drawing drawing{.viewport = {40, 32}, .background = {}, .dashes = {0, 5.7F}};
    const auto dotted = [&](std::uint32_t path) {
        drawing.draw(path, drawing.solid(1, 1, 1, 1)).stroke = drawing.stroke([](vector_stroke& pen) static {
            pen.width = 3;
            pen.dash_count = 2;
            pen.dash_fit = 1;
            pen.start.cap = pen.end.cap = vector_cap_round;
        });
    };
    dotted(drawing.outline(rectangle(6, 6, 12, 12)));
    dotted(drawing.outline(std::views::single(vector_line(simd_float2{6, 26}, simd_float2{36, 26})), false));
    const auto inside = [](simd_double2 at) static {
        const auto near = [at](double x, double y) { return simd_distance(at, simd_double2{x, y}) <= 1.5; };
        return std::ranges::any_of(std::views::indices(9), [&](int dot) { return dot != 4 && near(6.0 + 6 * (dot % 3), 6.0 + 6 * (dot / 3)); })
               || std::ranges::any_of(std::views::indices(6), [&](int dot) { return near(6.0 + 6 * dot, 26); });
    };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), sampled_tolerance);
}

TEST_CASE("A flat nib drawn around a circle covers every place its ellipse passes", "[gpu][vector]") {
    constexpr float radius = 20;
    constexpr float handle = 0.551915F * radius;
    constexpr double flattening = 0.7;
    constexpr double angle = 0.6;
    constexpr double broad = 4;
    const auto at = [](float x, float y) static { return simd_float2{32, 32} + simd_float2{x, y}; };
    const std::array circle{
        vector_cubic(at(radius, 0), at(radius, handle), at(handle, radius), at(0, radius)),
        vector_cubic(at(0, radius), at(-handle, radius), at(-radius, handle), at(-radius, 0)),
        vector_cubic(at(-radius, 0), at(-radius, -handle), at(-handle, -radius), at(0, -radius)),
        vector_cubic(at(0, -radius), at(handle, -radius), at(radius, -handle), at(radius, 0))
    };
    Drawing drawing{.viewport = {64, 64}, .background = {}};
    drawing.draw(drawing.outline(circle), drawing.solid(1, 1, 1, 1)).stroke = drawing.stroke([](vector_stroke& pen) static {
        pen.width = static_cast<float>(2 * broad);
        pen.nib = {.flattening = static_cast<float>(flattening), .angle = static_cast<float>(angle)};
        pen.join = vector_join_round;
    });
    const simd_double2 along{std::cos(angle), std::sin(angle)};
    const auto inside = [=](simd_double2 point) {
        return std::ranges::any_of(std::views::indices(720), [&](int step) {
            const double turn = std::numbers::pi * step / 360;
            const simd_double2 away = point - simd_double2{32 + static_cast<double>(radius) * std::cos(turn), 32 + static_cast<double>(radius) * std::sin(turn)};
            const double across = simd_dot(away, simd_double2{-along.y, along.x}) / (1 - flattening);
            return std::hypot(simd_dot(away, along), across) <= broad;
        });
    };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), sampled_tolerance);
}

TEST_CASE("Strokes set to one side of a sharp outline fill the band between it and its parallel", "[gpu][vector]") {
    const float side = GENERATE(1.0F, -1.0F);
    CAPTURE(side);
    constexpr std::array<simd_float2, 3> corners{{{4.3F, 5.2F}, {59.6F, 9.1F}, {8.7F, 30.4F}}};
    Drawing drawing{.viewport = {72, 40}, .background = {}};
    drawing.draw(drawing.outline(polygon(corners)), drawing.solid(1, 1, 1, 1)).stroke = drawing.stroke([&](vector_stroke& pen) {
        pen.width = 5;
        pen.offset = 2.5F * side;
        pen.miter_limit = 10;
    });
    const auto inside = [&](simd_double2 at) {
        const double depth = std::ranges::min(std::views::indices(corners.size()) | std::views::transform([&](std::size_t index) {
            const simd_double2 corner = simd_double(corners[index]);
            const simd_double2 along = simd_normalize(simd_double(corners[(index + 1U) % corners.size()]) - corner);
            return simd_dot(at - corner, simd_double2{-along.y, along.x});
        }));
        return depth * static_cast<double>(side) >= 0 && depth * static_cast<double>(side) <= 5;
    };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), sampled_tolerance);
}

TEST_CASE("Masks multiply their opacity over the area all shapes share", "[gpu][vector]") {
    const float opacity = GENERATE(0.0F, 0.375F, 1.0F);
    CAPTURE(opacity);
    Drawing drawing{.viewport = {12, 8}};
    const auto body = drawing.outline(rectangle(0, 0, 12, 8));
    const auto across = drawing.outline(rectangle(2.25F, 0, 6, 8));
    const auto down = drawing.outline(rectangle(0, 1.25F, 12, 4));
    const vector_group through{.clip = vector_none};
    const auto nested = [&] { drawing.group(through, [&] { drawing.draw(down, drawing.solid(1, 1, 1, 0.5F)); }, [&] { drawing.draw(across, drawing.solid(1, 1, 1, opacity)); }); };
    drawing.group(through, nested, [&] { drawing.draw(body, drawing.solid(1, 0, 0, 0.5F)); });
    const auto pixels = rendered(drawing);
    const auto expected = std::views::indices(96) | std::views::transform([=](int index) {
        const int row = index / 12;
        const float shared = coverage(static_cast<float>(index % 12), 2.25F, 8.25F) * coverage(static_cast<float>(row), 1.25F, 5.25F);
        const float red = 0.25F * opacity * shared;
        return std::array{red, 0.0F, (1 - red) / 4, red + (1 - red) / 4};
    }) | std::ranges::to<std::vector>();
    CHECK_THAT(pixels | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{.absolute = lattice_tolerance}));
}

TEST_CASE("Shapes show nothing in tiles their mask surrounds without reaching", "[gpu][vector]") {
    constexpr std::array<simd_float2, 3> corners{{{0, 0}, {40, 40}, {0, 40}}};
    Drawing drawing{.viewport = {40, 40}, .background = {}};
    const bool clipped = GENERATE(false, true);
    CAPTURE(clipped);
    const auto surface = [&] { drawing.draw(drawing.outline(rectangle(0, 0, 40, 40)), drawing.solid(1, 1, 1, 1)); };
    const auto shown = drawing.outline(polygon(corners));
    const auto mask = [&] { std::ranges::for_each(std::views::repeat(shown, clipped ? 0 : 1), [&](std::uint32_t path) { drawing.draw(path, drawing.solid(1, 1, 1, 1)); }); };
    drawing.group({.clip = clipped ? shown : std::uint32_t{vector_none}}, mask, surface);
    const auto expected = std::views::indices(1600) | std::views::transform([](int pixel) static {
        return pixel % 40 < pixel / 40 ? 1.0 : pixel % 40 == pixel / 40 ? 0.5 : 0.0;
    }) | std::ranges::to<std::vector>();
    check_alpha(rendered(drawing), expected, lattice_tolerance);
}

TEST_CASE("Strokes stay above an opaque layer in tiles their fill leaves empty", "[gpu][vector]") {
    Drawing drawing{.viewport = {40, 24}, .background = {}};
    drawing.draw(drawing.outline(rectangle(0, 0, 40, 24)), drawing.solid(0, 0, 1, 1));
    const auto box = drawing.outline(rectangle(16, 8, 8, 8));
    drawing.draw(box, drawing.solid(1, 0, 0, 1));
    auto& line = drawing.draw(box, drawing.solid(0, 1, 0, 1));
    line.stroke = drawing.stroke([](vector_stroke& pen) static {
        pen.width = 4;
        pen.miter_limit = 4;
    });
    const auto within = [](int pixel, int margin) static { return pixel % 40 >= 16 - margin && pixel % 40 < 24 + margin && pixel / 40 >= 8 - margin && pixel / 40 < 16 + margin; };
    const auto expected = std::views::indices(960) | std::views::transform([&](int pixel) {
        return within(pixel, -2) ? std::array<float, 4>{1, 0, 0, 1} : within(pixel, 2) ? std::array<float, 4>{0, 1, 0, 1} : std::array<float, 4>{0, 0, 1, 1};
    }) | std::ranges::to<std::vector>();
    const auto pixels = rendered(drawing);
    CHECK_THAT(pixels | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{.absolute = 1e-5}));
}

TEST_CASE("Painter order holds across threadgroups and opaque tiles", "[gpu][vector]") {
    const auto layers = GENERATE(31U, 33U, 257U, 3'001U);
    CAPTURE(layers);
    constexpr simd_uint2 viewport{45, 29};
    Drawing drawing{.viewport = viewport, .background = {0, 0, 0, 1}};
    const auto level = [](std::uint32_t layer) static { return static_cast<float>(layer * 37U % 101U) / 100.0F; };
    const auto box = [](std::uint32_t layer) static { return simd_float4{static_cast<float>(layer * 13U % 40U), static_cast<float>(layer * 7U % 24U), 16, 12}; };
    std::ranges::for_each(std::views::indices(layers), [&](std::uint32_t layer) {
        const float value = level(layer);
        const simd_float4 at = box(layer);
        drawing.draw(drawing.outline(rectangle(at.x, at.y, at.z, at.w)), drawing.solid(value, value, value, layer % 3U == 0U ? 1.0F : 0.5F));
    });
    const auto expected = std::views::indices(viewport.x * viewport.y) | std::views::transform([&](std::uint32_t pixel) {
        return std::ranges::fold_left(std::views::indices(layers), 0.0F, [&](float under, std::uint32_t layer) {
            const simd_float4 at = box(layer);
            const auto x = static_cast<float>(pixel % viewport.x);
            const auto row = pixel / viewport.x;
            const auto y = static_cast<float>(row);
            const bool inside = x >= at.x && x < at.x + at.z && y >= at.y && y < at.y + at.w;
            return inside ? std::lerp(under, level(layer), layer % 3U == 0U ? 1.0F : 0.5F) : under;
        });
    });
    const auto red = rendered(drawing) | std::views::transform([](const auto& pixel) static { return pixel[0]; }) | std::ranges::to<std::vector>();
    CHECK_THAT(red, Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 1e-5}));
}

TEST_CASE("Dissolve selects opaque ink or untouched backdrop at the ink's coverage rate", "[gpu][vector]") {
    Drawing drawing{.viewport = {64, 64}, .background = {0, 0, 1, 1}};
    drawing.draw(drawing.outline(rectangle(0, 0, 64, 64)), drawing.solid(1, 0, 0, 0.25F), blending_mode_code_dissolve);
    const auto pixels = rendered(drawing);
    const auto marked = std::ranges::count(pixels, std::array<float, 4>{1, 0, 0, 1});
    CHECK(marked + std::ranges::count(pixels, std::array<float, 4>{0, 0, 1, 1}) == std::ssize(pixels));
    CHECK(marked >= 886);
    CHECK(marked <= 1162);
}

TEST_CASE("Radial gradients take the larger circle through each point, focus inside or outside", "[gpu][vector]") {
    const auto focus = GENERATE(simd_float2{0, 0}, simd_float2{0.6F, 0.3F}, simd_float2{1.8F, 0.3F});
    constexpr double focus_radius = 0.1;
    CAPTURE(focus.x);
    Drawing drawing{.viewport = {40, 40}, .background = {}, .stops = {{.color = {0, 0, 0, 1}, .position = 0}, {.color = {1, 1, 1, 1}, .position = 1}}};
    const auto ink = drawing.paint([&](vector_paint& paint) {
        paint.frame = {.rows = {{0.0625F, 0}, {0, 0.0625F}, {-1.25F, -1.25F}}};
        paint.focus = focus;
        paint.focus_radius = static_cast<float>(focus_radius);
        paint.count = 2;
        paint.kind = vector_paint_kind_radial;
    });
    drawing.draw(drawing.outline(rectangle(0, 0, 40, 40)), ink);
    const auto pixels = rendered(drawing);
    std::ranges::for_each(std::views::indices(1600UZ), [&](std::size_t index) {
        const auto row = index / 40UZ;
        const simd_double2 at = (simd_double2{static_cast<double>(index % 40UZ), static_cast<double>(row)} + 0.5) * 0.0625 - 1.25;
        const auto outside = [&](double t) { return simd_distance(at, simd_double(focus) * (1 - t)) - (focus_radius + t * (1 - focus_radius)); };
        const auto level = static_cast<double>(pixels[index][0]);
        const bool crosses_an_end = std::min(std::abs(outside(0)), std::abs(outside(1))) < 0.0625;
        CAPTURE(index, level);
        CHECK((pixels[index][3] < 0.999F || crosses_an_end || level <= 1e-5 || level >= 1 - 1e-5 || std::abs(outside(level)) < 0.01));
    });
}

TEST_CASE("Gradients average a hard stop and a conic seam over the pixels they cross", "[gpu][vector]") {
    const auto kind = GENERATE(vector_paint_kind_linear, vector_paint_kind_conic);
    CAPTURE(kind);
    const bool conic = kind == vector_paint_kind_conic;
    const vector_stop dark{.color = {0, 0, 0, 1}, .position = 0};
    const auto stop = [&](float level, float position) { return vector_stop{.color = {level, level, level, 1}, .position = position}; };
    Drawing drawing{.viewport = {64, 16}, .background = {}, .stops = conic ? std::vector{dark, stop(1, 1)} : std::vector{dark, stop(0, 0.5F), stop(1, 0.5F), stop(1, 1)}};
    const auto ink = drawing.paint([&](vector_paint& paint) {
        paint.frame = conic ? metal_packed_float3x2{.rows = {{1, 0}, {0, 1}, {0, -8.25F}}} : metal_packed_float3x2{.rows = {{0, 0}, {1 / 16.5F, 0}, {0, 0}}};
        paint.count = static_cast<std::uint32_t>(drawing.stops.size());
        paint.sweep = 1;
        paint.kind = kind;
    });
    drawing.draw(drawing.outline(rectangle(0, 0, 64, 16)), ink);
    const auto pixels = rendered(drawing);
    const auto level = [&](std::size_t row) { return static_cast<double>(pixels[row * 64UZ + 63UZ][0]); };
    const test::Tolerance agrees{.absolute = 0.01};
    CHECK(agrees(level(7), conic ? 1.0 : 0.0));
    CHECK(agrees(level(8), conic ? 0.25 : 0.75));
    CHECK(agrees(level(9), conic ? 0.0 : 1.0));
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
    Drawing drawing{.viewport = {32, 32}, .background = {}, .mesh = {point(0), point(1), point(2), point(3)}};
    const auto ink = drawing.paint([](vector_paint& paint) static {
        paint.count = 4;
        paint.columns = 2;
        paint.kind = vector_paint_kind_mesh;
    });
    drawing.draw(drawing.outline(rectangle(0, 0, 32, 32)), ink);
    const auto pixels = rendered(drawing);
    const auto cubic = [](simd_double2 start, simd_double2 leaving, simd_double2 arriving, simd_double2 end, double t) static {
        return start * std::pow(1 - t, 3) + leaving * 3 * t * (1 - t) * (1 - t) + arriving * 3 * t * t * (1 - t) + end * t * t * t;
    };
    const auto surface = [&](double u, double v) {
        const auto& mesh = drawing.mesh;
        const auto edge = [&](std::size_t from, std::size_t to) {
            return cubic(simd_double(mesh[from].position), simd_double(mesh[from].trailing), simd_double(mesh[to].leading), simd_double(mesh[to].position), u);
        };
        const auto side = [&](std::size_t from, std::size_t to) {
            return cubic(simd_double(mesh[from].position), simd_double(mesh[from].bottom), simd_double(mesh[to].top), simd_double(mesh[to].position), v);
        };
        const auto flat = simd_mix(
            simd_mix(simd_double(corners[0]), simd_double(corners[1]), simd_double2{u, u}), simd_mix(simd_double(corners[2]), simd_double(corners[3]), simd_double2{u, u}), simd_double2{v, v});
        return edge(0, 1) * (1 - v) + edge(2, 3) * v + side(0, 2) * (1 - u) + side(1, 3) * u - flat;
    };
    std::ranges::for_each(std::views::indices(256), [&](int at) {
        const int x = 8 + at % 16;
        const int y = 8 + at / 16;
        const auto& color = pixels[static_cast<std::size_t>(y) * 32U + static_cast<std::size_t>(x)];
        const auto found = surface(static_cast<double>(color[0]), static_cast<double>(color[1]));
        CAPTURE(x, y, color[0], color[1]);
        CHECK(simd_distance(found, simd_double2{x + 0.5, y + 0.5}) < 0.01);
    });
}

TEST_CASE("Where patches of a mesh overlap, the later one shows", "[gpu][vector]") {
    constexpr std::array<float, 3> columns{4, 28, 10};
    constexpr std::array<float, 3> levels{0, 0.5F, 1};
    Drawing drawing{.viewport = {32, 32}, .background = {}};
    drawing.mesh = std::views::indices(6UZ) | std::views::transform([&](std::size_t index) {
        const auto column = index % 3U;
        const auto at = [&](std::size_t beside) { return packed_float2{columns[column] + (columns[beside] - columns[column]) / 3, index < 3U ? 4.0F : 28.0F}; };
        const auto toward = [&](float y) { return packed_float2{columns[column], y}; };
        return vector_mesh_point{
            .position = toward(index < 3U ? 4 : 28),
            .leading = at(column == 0U ? 0U : column - 1U),
            .top = toward(index < 3U ? 4 : 20),
            .trailing = at(std::min(column + 1U, 2UZ)),
            .bottom = toward(index < 3U ? 12 : 28),
            .color = {levels[column], 0, 0, 1}
        };
    }) | std::ranges::to<std::vector>();
    const auto ink = drawing.paint([](vector_paint& paint) static {
        paint.count = 6;
        paint.columns = 3;
        paint.kind = vector_paint_kind_mesh;
        paint.across = metal_wrap_mode_code_black;
    });
    drawing.draw(drawing.outline(rectangle(0, 0, 32, 32)), ink);
    const auto pixels = rendered(drawing);
    const auto shown =
        std::views::indices(32) | std::views::transform([&](int x) { return std::array{pixels[16U * 32U + static_cast<std::size_t>(x)][0], pixels[16U * 32U + static_cast<std::size_t>(x)][3]}; });
    const auto expected = std::views::indices(32) | std::views::transform([](int x) static {
        const double at = x + 0.5;
        const double level = at > 10 ? 1 - 0.5 * (at - 10) / 18 : 0.5 * (at - 4) / 24;
        return x >= 4 && x < 28 ? std::array{level, 1.0} : std::array{0.0, 0.0};
    });
    std::ranges::for_each(std::views::zip(std::views::indices(32), shown, expected) | std::views::filter([](const auto& row) static {
        const auto x = std::get<0>(row);
        return x != 3 && x != 9 && x != 28;
    }),
        [](const auto& row) static {
            const auto& [x, found, wanted] = row;
            CAPTURE(x);
            CHECK_THAT(found, Catch::Matchers::RangeEquals(wanted, test::Tolerance{.absolute = 2e-3}));
        });
}

TEST_CASE("A patch that folds over itself shows its later part and ends in a covered edge", "[gpu][vector]") {
    constexpr std::array<double, 4> controls{4, 44, 44, 10};
    const auto across = [&](double u) { return std::pow(1 - u, 3) * controls[0] + 3 * u * (1 - u) * ((1 - u) * controls[1] + u * controls[2]) + u * u * u * controls[3]; };
    const auto at = [&](std::size_t control, float y) { return packed_float2{static_cast<float>(controls[control]), y}; };
    Drawing drawing{.viewport = {40, 32}, .background = {}};
    drawing.mesh = std::views::indices(4UZ) | std::views::transform([&](std::size_t index) {
        const bool last = index % 2U != 0U;
        const bool below = index >= 2U;
        const float y = below ? 32 : 0;
        return vector_mesh_point{
            .position = at(last ? 3U : 0U, y),
            .leading = at(2U, y),
            .top = at(last ? 3U : 0U, below ? 64.0F / 3 : 0.0F),
            .trailing = at(1U, y),
            .bottom = at(last ? 3U : 0U, below ? 32.0F : 32.0F / 3),
            .color = {last ? 1.0F : 0.0F, 0, 0, 1}
        };
    }) | std::ranges::to<std::vector>();
    const auto ink = drawing.paint([](vector_paint& paint) static {
        paint.count = 4;
        paint.columns = 2;
        paint.kind = vector_paint_kind_mesh;
        paint.across = metal_wrap_mode_code_black;
    });
    drawing.draw(drawing.outline(rectangle(0, 0, 40, 32)), ink);
    const auto pixels = rendered(drawing);
    constexpr int steps = 10'000;
    const auto places = std::views::indices(steps + 1) | std::views::transform([&](int step) { return across(static_cast<double>(step) / steps); }) | std::ranges::to<std::vector>();
    const double fold = std::ranges::max(places);
    const auto edge = static_cast<int>(std::floor(fold));
    std::ranges::for_each(std::views::indices(40), [&](int x) {
        const auto& found = pixels[16U * 40U + static_cast<std::size_t>(x)];
        const auto crossings = std::views::indices(steps) | std::views::filter([&](int step) {
            const auto near = static_cast<std::size_t>(step);
            return (places[near] - x - 0.5) * (places[near + 1U] - x - 0.5) <= 0;
        }) | std::ranges::to<std::vector>();
        CAPTURE(x, fold);
        CHECK(found[3] <= 1.0F + 1e-5F);
        CHECK((x <= edge + 1 || found[3] == 0.0F));
        CHECK((crossings.empty() || std::abs(static_cast<double>(found[0]) - static_cast<double>(crossings.back()) / steps) < (x >= edge - 1 ? 0.1 : 2e-3)));
        CHECK((crossings.empty() || found[3] > 0.999F));
    });
}

TEST_CASE("A mesh of thousands of patches mixes the four colors around each pixel", "[gpu][vector]") {
    constexpr std::uint32_t patches = 40;
    constexpr float step = 32.0F / patches;
    const auto level = [](std::uint32_t column, std::uint32_t row) static { return static_cast<float>((column * 7U + row * 13U) % 11U) / 10; };
    Drawing drawing{.viewport = {32, 32}, .background = {}};
    drawing.mesh = std::views::indices((patches + 1U) * (patches + 1U)) | std::views::transform([&](std::uint32_t index) {
        const auto column = index % (patches + 1U);
        const auto row = index / (patches + 1U);
        const auto at = [&](float right, float down) { return packed_float2{(static_cast<float>(column) + right / 3) * step, (static_cast<float>(row) + down / 3) * step}; };
        return vector_mesh_point{.position = at(0, 0), .leading = at(-1, 0), .top = at(0, -1), .trailing = at(1, 0), .bottom = at(0, 1), .color = {level(column, row), 0, 0, 1}};
    }) | std::ranges::to<std::vector>();
    const auto ink = drawing.paint([](vector_paint& paint) static {
        paint.count = (patches + 1U) * (patches + 1U);
        paint.columns = patches + 1U;
        paint.kind = vector_paint_kind_mesh;
    });
    drawing.draw(drawing.outline(rectangle(0, 0, 32, 32)), ink);
    const auto expected = std::views::indices(32U * 32U) | std::views::transform([&](std::uint32_t pixel) {
        const auto place = [&](std::uint32_t along) { return (along + 0.5) / static_cast<double>(step); };
        const auto column = place(pixel % 32U);
        const auto row = place(pixel / 32U);
        const auto left = static_cast<std::uint32_t>(column);
        const auto above = static_cast<std::uint32_t>(row);
        const auto mixed = [&](std::uint32_t line) { return std::lerp(static_cast<double>(level(left, line)), static_cast<double>(level(left + 1U, line)), column - left); };
        return std::lerp(mixed(above), mixed(above + 1U), row - above);
    });
    CHECK_THAT(
        rendered(drawing) | std::views::transform([](const auto& pixel) static { return static_cast<double>(pixel[0]); }), Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 0.01}));
}

// --- [GROUPS]

TEST_CASE("Shapes that share a slanted edge leave no trace of the page", "[gpu][vector]") {
    Drawing drawing{.viewport = {32, 32}};
    const auto red = drawing.solid(1, 0, 0, 1);
    constexpr std::array<simd_float2, 4> left{{{0, 0}, {3.3F, 0}, {28.7F, 32}, {0, 32}}};
    constexpr std::array<simd_float2, 4> right{{{3.3F, 0}, {32, 0}, {32, 32}, {28.7F, 32}}};
    drawing.draw(drawing.outline(polygon(left)), red);
    drawing.draw(drawing.outline(polygon(right)), red);
    const auto expected = std::views::repeat(std::array<float, 4>{1, 0, 0, 1}, 1'024);
    CHECK_THAT(rendered(drawing) | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{.absolute = 1e-5}));
}

TEST_CASE("A drawing with a point that is no number is refused by the place of the point", "[vector]") {
    Drawing drawing{.viewport = {8, 8}};
    drawing.draw(drawing.outline(rectangle(0, 0, 8, 8)), drawing.solid(1, 1, 1, 1));
    drawing.points[3] = {std::numeric_limits<float>::quiet_NaN(), 0};
    const auto stated = drawing.stated();
    scheduling_refusal refusal{};
    CHECK(vector_drawing_write(&stated, nullptr, nullptr, nullptr, 0U, &refusal) == 0U);
    CHECK(std::string_view{refusal.control} == "paths.points");
    CHECK(refusal.row == 4U);
}

TEST_CASE("A plan asked for a result it cannot make is refused, beside one it makes", "[vector]") {
    Drawing drawing{.viewport = {8, 8}};
    drawing.draw(drawing.outline(rectangle(0, 0, 8, 8)), drawing.solid(1, 1, 1, 1));
    const auto block = test::metal::block_of(drawing.stated());
    REQUIRE(block);
    const auto view = drawing.view();
    const vector_viewing viewing{.drawing = block->data(), .views = &view, .view_count = 1U};
    const auto asked = [&](std::uint64_t wanted) {
        const scheduling_request request{.width = 8U, .height = 8U, .held = 1ULL << vector_picture_role_drawing, .wanted = wanted};
        return vector_picture_plan(&viewing, &request, nullptr, 0U, nullptr);
    };
    constexpr auto color = 1ULL << vector_picture_role_color;
    CHECK(asked(color) > 0U);
    CHECK(asked(color | 1ULL << vector_picture_role_inks) == 0U);
    CHECK(asked(color | 1ULL << vector_picture_role_distance) == 0U);
}

TEST_CASE("Groups nested deeper than a drawing holds are refused", "[vector]") {
    Drawing drawing{.viewport = {8, 8}};
    constexpr std::uint32_t depth = 200;
    drawing.groups = {{.clip = vector_none}};
    std::ranges::for_each(std::views::indices(depth), [&](std::uint32_t level) { drawing.node(vector_node_kind_group, 0U).count = depth - 1U - level; });
    const auto stated = drawing.stated();
    scheduling_refusal refusal{};
    CHECK(vector_drawing_write(&stated, nullptr, nullptr, nullptr, 0U, &refusal) == 0U);
    CHECK(std::string_view{refusal.control} == "nodes");
    CHECK(refusal.row > 1U);
}

TEST_CASE("Overlapping shapes give the formulas of ISO 32000 in each kind of group", "[gpu][vector]") {
    struct Element {
        simd_float4 box;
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
    const std::array<Element, 4> elements{{
        {{2, 2, 9, 9}, {1, 0.5, 0.25}, 0.5},
        {{5, 1, 9, 6}, {0.25, 1, 0.5}, 0.8},
        {{1, 6, 12, 5}, {0.5, 0.25, 1}, 0.6},
        {{7, 4, 6, 10}, {0.9, 0.9, 0.2}, 1.0},
    }};
    Drawing drawing{.viewport = {16, 16}, .background = {0.8F, 0.6F, 0.4F, 1}};
    const vector_group stated{.clip = vector_none, .knockout = knockout ? vector_knockout_on : vector_knockout_off, .isolated = static_cast<std::uint16_t>(isolated)};
    drawing
        .group(stated,
            [&] {
                std::ranges::for_each(elements, [&](const Element& element) {
                    const auto color = simd_float(element.color);
                    const auto ink = drawing.solid(color.x, color.y, color.z, static_cast<float>(element.opacity));
                    drawing.draw(drawing.outline(rectangle(element.box.x, element.box.y, element.box.z, element.box.w)), ink, blending_mode_code_multiply);
                });
            })
        .opacity = static_cast<float>(group_opacity);
    const auto either = [](double one, double other) static { return one + other - one * other; };
    const auto expected = std::views::indices(256) | std::views::transform([&](int pixel) {
        const simd_double3 page{0.8, 0.6, 0.4};
        const auto row = pixel / 16;
        const simd_double2 at{pixel % 16 + 0.5, row + 0.5};
        const double initial = isolated ? 0.0 : 1.0;
        const auto inside = [&](const Element& element) {
            const auto box = simd_double(element.box);
            return at.x > box.x && at.x < box.x + box.z && at.y > box.y && at.y < box.y + box.w;
        };
        const auto painted = [&](const Group_state& held, const Element& element) {
            const Group_state behind = knockout ? Group_state{.color = page, .alpha = initial, .group_alpha = 0} : held;
            const double shape = inside(element) ? 1.0 : 0.0;
            const double source = shape * element.opacity;
            const double group_alpha = (1 - shape) * held.group_alpha + (shape - source) * behind.group_alpha + source;
            const double alpha = either(initial, group_alpha);
            const simd_double3 mixed = (1 - behind.alpha) * element.color + behind.alpha * behind.color * element.color;
            const simd_double3 color = (1 - shape) * held.alpha * held.color + (shape - source) * behind.alpha * behind.color + source * mixed;
            return Group_state{.color = alpha > 0 ? color / alpha : color, .alpha = alpha, .group_alpha = group_alpha};
        };
        const auto made = std::ranges::fold_left(elements, Group_state{.color = page, .alpha = initial, .group_alpha = 0}, painted);
        const simd_double3 own = made.group_alpha > 0 ? made.color + (made.color - page) * (initial / made.group_alpha - initial) : made.color;
        const double shown = group_opacity * made.group_alpha;
        const simd_float3 result = simd_float((1 - shown) * page + shown * own);
        return std::array{result.x, result.y, result.z, 1.0F};
    }) | std::ranges::to<std::vector>();
    CHECK_THAT(rendered(drawing) | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{.absolute = 1e-5}));
}

TEST_CASE("A luminosity mask takes the value of its backdrop where it has no artwork", "[gpu][vector]") {
    const bool inverted = GENERATE(false, true);
    CAPTURE(inverted);
    constexpr float grey = 0.25F;
    Drawing drawing{.viewport = {48, 16}, .background = {}};
    const vector_group stated{.clip = vector_none, .mask_source = vector_mask_source_luminosity, .mask_inverted = static_cast<std::uint16_t>(inverted), .mask_backdrop = {grey, grey, grey, 1}};
    drawing.group(
        stated,
        [&] { drawing.draw(drawing.outline(rectangle(0, 0, 12, 16)), drawing.solid(1, 1, 1, 0.5F)); },
        [&] { drawing.draw(drawing.outline(rectangle(0, 0, 48, 16)), drawing.solid(1, 0, 0, 1)); });
    const auto expected = std::views::indices(768) | std::views::transform([=](int pixel) {
        const float read = pixel % 48 < 12 ? 0.5F + 0.5F * grey : grey;
        const float alpha = inverted ? 1 - read : read;
        return std::array{alpha, 0.0F, 0.0F, alpha};
    }) | std::ranges::to<std::vector>();
    CHECK_THAT(rendered(drawing) | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{.absolute = 1e-5}));
}

TEST_CASE("Groups inside groups keep their opacity at any depth", "[gpu][vector]") {
    const int depth = GENERATE(1, 4, 9);
    CAPTURE(depth);
    Drawing drawing{.viewport = {20, 20}, .background = {}};
    const auto nested = [&](this auto&& self, int left) -> void {
        const auto within = [&] { std::ranges::for_each(std::views::repeat(left - 1, left > 1 ? 1 : 0), self); };
        const auto lowest = [&] { std::ranges::for_each(std::views::repeat(0, left > 1 ? 0 : 1), [&](int) { drawing.draw(drawing.outline(rectangle(0, 0, 20, 20)), drawing.solid(1, 1, 1, 1)); }); };
        drawing.group({.clip = vector_none}, [&] { within(), lowest(); }).opacity = 0.5F;
    };
    nested(depth);
    check_alpha(rendered(drawing), std::vector(400, std::pow(0.5, depth)), 1e-5);
}

// --- [COPIES]

TEST_CASE("A cell repeats inside its clip with every second row moved by half", "[gpu][vector]") {
    Drawing drawing{.viewport = {48, 40}, .background = {}};
    const auto clip = drawing.outline(rectangle(3.5F, 2, 40, 33));
    const vector_instances bricks{.column = {8, 0}, .row = {0, 5}, .row_shift = 0.5F};
    drawing.group({.clip = clip}, [&] { drawing.copies(bricks, [&] { drawing.draw(drawing.outline(rectangle(0, 0, 7, 4)), drawing.solid(1, 1, 1, 1)); }); });
    const auto inside = [](simd_double2 at) static {
        const double row = std::floor(at.y / 5);
        const double x = at.x - 4 * std::abs(std::fmod(row, 2.0));
        return at.x > 3.5 && at.x < 43.5 && at.y > 2 && at.y < 35 && at.y - 5 * row < 4 && x - 8 * std::floor(x / 8) < 7;
    };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), sampled_tolerance);
}

TEST_CASE("Copies made by a step turn and shrink with their stroke and paint", "[gpu][vector]") {
    constexpr int copies = 31;
    constexpr double turn = 3 * std::numbers::pi / 180;
    constexpr double shrink = 0.97;
    Drawing drawing{.viewport = {64, 64}, .background = {}};
    const auto step = simd_float2{static_cast<float>(shrink * std::cos(turn)), static_cast<float>(shrink * std::sin(turn))};
    const vector_instances stated{.step = {.rows = {{step.x, step.y}, {-step.y, step.x}, {0, 0}}}, .step_count = copies};
    const auto line = drawing.outline(std::views::single(vector_line(simd_float2{8, 0}, simd_float2{28, 0})), false);
    drawing.copies(stated, [&] { drawing.draw(line, drawing.solid(1, 1, 1, 1)).stroke = drawing.stroke([](vector_stroke& pen) static { pen.width = 1.5F; }); }).transform.rows[2] = {32, 32};
    const auto inside = [&](simd_double2 at) {
        return std::ranges::any_of(std::views::indices(copies), [&](int copy) {
            const double angle = -turn * copy;
            const double size = std::pow(shrink, copy);
            const simd_double2 from = (at - 32) / size;
            const simd_double2 own{from.x * std::cos(angle) - from.y * std::sin(angle), from.x * std::sin(angle) + from.y * std::cos(angle)};
            return own.x > 8 && own.x < 28 && std::abs(own.y) < 0.75;
        });
    };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), 0.08);
}

// --- [WINDOWS]

TEST_CASE("A view with nothing in it shows the page", "[gpu][vector]") {
    const bool drawn_elsewhere = GENERATE(false, true);
    CAPTURE(drawn_elsewhere);
    Drawing drawing{.viewport = {24, 24}};
    std::ranges::for_each(std::views::repeat(-100.0F, drawn_elsewhere ? 1 : 0), [&](float place) { drawing.draw(drawing.outline(rectangle(place, place, 8, 8)), drawing.solid(1, 0, 0, 1)); });
    const auto expected = std::views::repeat(std::array<float, 4>{0, 0, 0.25F, 0.25F}, 576);
    CHECK_THAT(rendered(drawing) | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{.absolute = 1e-6}));
}

TEST_CASE("A drawing far from the origin gives the pixels it gives at the origin", "[gpu][vector]") {
    constexpr std::array<simd_float2, 3> corners{{{4.3F, 5.2F}, {59.6F, 9.1F}, {8.7F, 30.4F}}};
    Drawing drawing{.viewport = {72, 40}, .background = {}};
    drawing.draw(drawing.outline(polygon(corners)), drawing.solid(1, 1, 1, 1));
    const auto near = rendered(drawing);
    drawing.origin = {30'000, 30'000};
    drawing.scene.c2 = {.x = 30'000, .y = 30'000, .z = 1};
    CHECK_THAT(rendered(drawing) | std::views::join, Catch::Matchers::RangeEquals(near | std::views::join, test::Tolerance{.absolute = 1e-5}));
}

TEST_CASE("Views drawn beside each other give the pixels of one view, across the edge of a window", "[gpu][vector]") {
    constexpr simd_uint2 extent{2'088, 24};
    Drawing drawing{.viewport = extent, .background = {}};
    drawing.draw(drawing.outline(std::views::single(vector_line(simd_float2{0, 3}, simd_float2{static_cast<float>(extent.x), 21})), false), drawing.solid(1, 1, 1, 1)).stroke =
        drawing.stroke([](vector_stroke& pen) static { pen.width = 5; });
    const auto whole = rendered(drawing);
    const auto part = [&](std::uint32_t left, std::uint32_t width) {
        auto view = drawing.view();
        std::ranges::copy(std::array{left, 0U}, std::begin(view.origin));
        std::ranges::copy(std::array{left, 0U}, std::begin(view.place));
        std::ranges::copy(std::array{width, extent.y}, std::begin(view.extent));
        return view;
    };
    CHECK_THAT(drawn(drawing, {part(0, 700), part(700, extent.x - 700)}, vector_picture_role_color, extent) | std::views::join,
        Catch::Matchers::RangeEquals(whole | std::views::join, test::Tolerance{.absolute = 0.002}));
}

TEST_CASE("A hundred thousand filled and stroked shapes draw", "[gpu][vector]") {
    constexpr std::uint32_t across = 400;
    constexpr std::uint32_t down = 250;
    Drawing drawing{.viewport = {2 * across, 2 * down}, .background = {}};
    const auto box = drawing.outline(rectangle(0.5F, 0.5F, 1, 1));
    const auto ink = drawing.solid(1, 1, 1, 1);
    const auto pen = drawing.stroke([](vector_stroke& line) static {
        line.width = 0.5F;
        line.miter_limit = 4;
    });
    std::ranges::for_each(std::views::indices(across * down), [&](std::uint32_t shape) {
        const auto row = shape / across;
        const packed_float2 place{static_cast<float>(2U * (shape % across)), static_cast<float>(2U * row)};
        drawing.draw(box, ink);
        drawing.nodes.back().transform.rows[2] = place;
        drawing.draw(box, ink).stroke = pen;
        drawing.nodes.back().transform.rows[2] = place;
    });
    const auto pixels = rendered(drawing);
    const auto cells = std::views::indices(across * down) | std::views::transform([&](std::uint32_t cell) {
        const auto row = cell / across;
        const auto first = std::size_t{2U} * row * drawing.viewport.x + 2UZ * (cell % across);
        return static_cast<double>(pixels[first][3] + pixels[first + 1U][3] + pixels[first + drawing.viewport.x][3] + pixels[first + drawing.viewport.x + 1U][3]) / 4;
    });
    CHECK_THAT(cells, Catch::Matchers::RangeEquals(std::vector(across * down, 0.5625), test::Tolerance{.absolute = 0.005}));
}

TEST_CASE("Distance ends at the outline of all nodes together, within their clip and across the edge of a window", "[gpu][vector]") {
    constexpr std::uint32_t side = 48;
    constexpr double reach = 24;
    const auto shift = GENERATE(0U, 2'000U);
    CAPTURE(shift);
    Drawing drawing{.viewport = {shift + side, side}, .background = {}};
    drawing.scene.c2.x = static_cast<float>(shift);
    const auto ink = drawing.solid(1, 1, 1, 0.5F);
    drawing.group({.clip = drawing.outline(rectangle(8, 6, 32, 34))}, [&] {
        drawing.draw(drawing.outline(rectangle(2, 10, 14, 20)), ink);
        drawing.draw(drawing.outline(rectangle(16, 10, 36, 20)), ink);
        drawing.draw(drawing.outline(rectangle(12, 14, 8, 8)), ink);
    });
    auto view = drawing.view();
    view.spread = static_cast<float>(reach);
    const auto distances = drawn(drawing, {view}, vector_picture_role_distance, drawing.viewport) | std::views::transform([](const auto& pixel) static { return static_cast<double>(pixel[0]); });
    const auto expected = std::views::indices(drawing.viewport.x * side) | std::views::transform([&](std::uint32_t pixel) {
        const auto row = pixel / drawing.viewport.x;
        const simd_double2 at{pixel % drawing.viewport.x - double{shift} + 0.5, row + 0.5};
        const simd_double2 beyond = simd_max(simd_double2{8, 10} - at, at - simd_double2{40, 30});
        return std::clamp(simd_length(simd_max(beyond, simd_double2{0, 0})) + std::min(simd_reduce_max(beyond), 0.0), -reach, reach);
    }) | std::ranges::to<std::vector>();
    CHECK_THAT(distances, Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 2e-3}));
}

TEST_CASE("A query names the nodes at each point from the top down, within their clips and as far as it reaches", "[gpu][vector]") {
    Drawing drawing{.viewport = {48, 48}};
    const auto ink = drawing.solid(1, 1, 1, 1);
    drawing.draw(drawing.outline(rectangle(4, 4, 20, 20)), ink);
    drawing.draw(drawing.outline(rectangle(10, 10, 30, 20)), ink);
    drawing.group({.clip = drawing.outline(rectangle(0, 0, 16, 48))}, [&] { drawing.draw(drawing.outline(rectangle(8, 6, 36, 14)), ink); });
    const std::array<packed_float2, 4> points{simd_float2{12.5F, 12}, simd_float2{18, 12}, simd_float2{26, 8}, simd_float2{46, 46}};
    const auto found = answers_to(drawing, points, 4U, 3);
    CHECK(found
          == std::vector<Answer>{
              {3, -3, {0, 0}},
              {1, -2, {0, -1}},
              {0, -3, {0, 0}},
              none(3),
              {3, 2, {1, 0}},
              {1, -2, {0, -1}},
              {0, -3, {0, 0}},
              none(3),
              {1, 2, {0, -1}},
              {0, 2, {1, 0}},
              none(3),
              none(3),
              none(3),
              none(3),
              none(3),
              none(3)
          });
    CHECK(answers_to(drawing, std::span{points}.first(2U), 2U, 0) == std::vector<Answer>{{3, 0, {0, 0}}, {1, 0, {0, 0}}, {1, 0, {0, 0}}, {0, 0, {0, 0}}});
}

TEST_CASE("A query finds a node past the edge of a window, and the copy of a cell a point lies on", "[gpu][vector]") {
    Drawing wide{.viewport = {2'100, 16}};
    wide.draw(wide.outline(rectangle(2'050, 4, 10, 8)), wide.solid(1, 1, 1, 1));
    const std::array<packed_float2, 1> beside{simd_float2{2'047, 8}};
    CHECK(answers_to(wide, beside, 1U, 4) == std::vector<Answer>{{0, 3, {-1, 0}}});
    Drawing repeated{.viewport = {48, 48}};
    repeated.copies({.column = {16, 0}, .row = {0, 16}}, [&] { repeated.draw(repeated.outline(rectangle(2, 2, 8, 8)), repeated.solid(1, 1, 1, 1)); });
    const std::array<packed_float2, 1> on{simd_float2{37, 21}};
    const auto hit = hits_of(repeated, on, 1U, 0).front();
    CHECK(hit.id == 1U);
    CHECK(hit.copy == 0U);
    CHECK(hit.cell[0] == 2);
    CHECK(hit.cell[1] == 1);
}

TEST_CASE("Coverage is the share the nodes cover, whatever their opacity", "[gpu][vector]") {
    Drawing drawing{.viewport = {16, 8}};
    drawing.draw(drawing.outline(rectangle(2.5F, 0, 6, 8)), drawing.solid(1, 0, 0, 0.25F));
    drawing.draw(drawing.outline(rectangle(6.25F, 0, 5, 8)), drawing.solid(0, 1, 0, 0.5F));
    const auto shares = rendered(drawing, vector_picture_role_coverage) | std::views::transform([](const auto& pixel) static { return pixel[0]; });
    const auto expected = std::views::indices(128) | std::views::transform([](int pixel) static { return coverage(static_cast<float>(pixel % 16), 2.5F, 11.25F); });
    CHECK_THAT(shares, Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = lattice_tolerance}));
}

}
