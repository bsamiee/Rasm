#pragma once

#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <initializer_list>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/parameters/vectors.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/vector/drawings.h"
#include "graphics/vector/paints.h"
#include "graphics/vector/paths.h"
#include "graphics/vector/picture.h"
#include "metal/buffer.hxx"
#include "metal/operation.hxx"

namespace test::vector {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr packed_float3x2 unmoved{.rows = {{1, 0}, {0, 1}, {0, 0}}};

// --- [TYPES] ---------------------------------------------------------------------------

struct Outline {
    std::vector<vector_verb> verbs{};
    std::vector<simd_double2> points{};
    std::vector<float> weights{};

    static auto line(std::span<const simd_double2> corners, bool closed = false) -> Outline {
        Outline made{.verbs = {vector_verb_move}, .points = corners | std::ranges::to<std::vector>()};
        made.verbs.append_range(std::views::repeat(vector_verb_line, corners.size() - 1U));
        made.verbs.append_range(std::views::repeat(vector_verb_close, static_cast<int>(closed)));
        return made;
    }

    static auto rectangle(double x, double y, double width, double height) -> Outline {
        return line(std::array{simd_double2{x, y}, simd_double2{x + width, y}, simd_double2{x + width, y + height}, simd_double2{x, y + height}}, true);
    }

    static auto cubic(const std::array<simd_double2, 4>& controls) -> Outline { return {.verbs = {vector_verb_move, vector_verb_cubic}, .points = controls | std::ranges::to<std::vector>()}; }

    static auto circle(simd_double2 center, double radius) -> Outline {
        constexpr std::array<simd_double2, 9> corners{{{1, 0}, {1, 1}, {0, 1}, {-1, 1}, {-1, 0}, {-1, -1}, {0, -1}, {1, -1}, {1, 0}}};
        return {
            .verbs = {vector_verb_move, vector_verb_conic, vector_verb_conic, vector_verb_conic, vector_verb_conic, vector_verb_close},
            .points = corners | std::views::transform([=](simd_double2 corner) { return center + radius * corner; }) | std::ranges::to<std::vector>(),
            .weights = std::vector(4UZ, std::numbers::sqrt2_v<float> / 2)
        };
    }

    friend auto operator+(Outline joined, const Outline& other) -> Outline {
        joined.verbs.append_range(other.verbs);
        joined.points.append_range(other.points);
        joined.weights.append_range(other.weights);
        return joined;
    }
};

struct Drawing {
    vector_view view;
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
    std::vector<vector_paint> paints{};
    std::vector<vector_stop> stops{};
    std::vector<vector_mesh_point> mesh{};
    shading_color_encoding encoding{};

    Drawing(std::uint32_t width, std::uint32_t height, simd_float4 background = simd_float4{0, 0, 0, 0})
        : view{
              .transform = {.c0 = {.x = 1, .y = 0, .z = 0}, .c1 = {.x = 0, .y = 1, .z = 0}, .c2 = {.x = 0, .y = 0, .z = 1}},
              .background = background,
              .extent = {width, height},
              .regions = 64U,
              .flatness = 0x1p-9F
          } {}

    // --- [ROWS]

    template <typename Row>
    static auto append(std::vector<Row>& rows, const Row& row) -> std::uint32_t {
        rows.push_back(row);
        return static_cast<std::uint32_t>(rows.size() - 1U);
    }

    auto path(const Outline& outline) -> std::uint32_t {
        verbs.append_range(outline.verbs);
        points.append_range(outline.points | std::views::transform([](simd_double2 at) static { return packed_float2{static_cast<float>(at.x), static_cast<float>(at.y)}; }));
        weights.append_range(outline.weights);
        return append(paths, {.verb_count = static_cast<std::uint32_t>(outline.verbs.size())});
    }

    auto solid(float red = 1, float green = 1, float blue = 1, float alpha = 1) -> std::uint32_t {
        return append(paints, {.frame = unmoved, .tint = {red, green, blue, alpha}, .kind = vector_paint_kind_solid});
    }

    // --- [NODES]

    auto node(vector_node_kind kind, std::size_t item) -> vector_node& {
        return nodes.emplace_back(vector_node{
            .transform = unmoved, .opacity = 1, .kind = kind, .blend_mode = shading_blend_mode_normal, .item = static_cast<std::uint32_t>(item), .id = static_cast<std::uint32_t>(nodes.size() + 1U)
        });
    }

    auto draw(std::uint32_t outline, std::uint32_t ink, shading_blend_mode mode = shading_blend_mode_normal) -> vector_shape& {
        node(vector_node_kind_shape, shapes.size()).blend_mode = mode;
        return shapes.emplace_back(vector_shape{.path = outline, .stroke = vector_none, .paint = ink, .fill_rule = vector_fill_rule_nonzero});
    }

    auto draw(const Outline& outline, std::uint32_t ink, shading_blend_mode mode = shading_blend_mode_normal) -> vector_shape& { return draw(path(outline), ink, mode); }

    auto stroke(const auto& outline, std::uint32_t ink, vector_stroke pen, std::initializer_list<float> pattern = {}) -> void {
        pen.dash_count = static_cast<std::uint32_t>(pattern.size());
        dashes.append_range(pattern);
        draw(outline, ink).stroke = append(strokes, pen);
    }

    auto group(const vector_group& stated, std::invocable auto content) -> vector_node& { return around(vector_node_kind_group, append(groups, stated), std::move(content)); }

    auto copies(const vector_instances& stated, std::invocable auto content) -> vector_node& { return around(vector_node_kind_instances, append(instances, stated), std::move(content)); }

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
            .paints = paints.data(),
            .paint_count = paints.size(),
            .stops = stops.data(),
            .stop_count = stops.size(),
            .mesh_points = mesh.data(),
            .mesh_point_count = mesh.size(),
            .encoding = encoding
        };
    }

private:
    template <std::invocable Content>
    auto around(vector_node_kind kind, std::size_t item, Content content) -> vector_node& {
        const auto row = nodes.size();
        node(kind, item);
        std::invoke(std::move(content));
        nodes[row].count = static_cast<std::uint32_t>(nodes.size() - row - 1U);
        return nodes[row];
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline constexpr auto cubic_at = [](const auto& controls, double t) static {
    const double left = 1 - t;
    return left * left * left * controls[0] + 3 * left * left * t * controls[1] + 3 * left * t * t * controls[2] + t * t * t * controls[3];
};

// --- [FIXTURES] ------------------------------------------------------------------------

struct Canvas : metal::Operation_stage {
    using Operation_stage::Operation_stage;

    auto picture(const Drawing& drawing) const -> std::unique_ptr<vector_picture, std::constant_wrapper<vector_picture_destroy>> {
        std::unique_ptr<vector_picture, std::constant_wrapper<vector_picture_destroy>> held{};
        const auto stated = drawing.stated();
        metal::done(vector_picture_create, session.get(), &stated, std::out_ptr(held));
        return held;
    }

    static auto prepare(vector_picture& picture, std::span<const vector_view> views) -> void {
        const vector_preparation preparation{.picture = &picture, .views = views.data(), .view_count = views.size()};
        metal::done(vector_picture_prepare, &preparation, 1UZ);
    }

    auto prepared(const Drawing& drawing, std::optional<std::span<const vector_view>> views = {}) const {
        auto held = picture(drawing);
        prepare(*held, views.value_or(std::span{&drawing.view, 1UZ}));
        return held;
    }

    static auto draw(vector_picture& picture, const vector_results& results) -> void { metal::done(vector_picture_draw, &picture, &results, nullptr, nullptr); }
};

template <auto Output = &vector_results::color>
auto rendered(const Drawing& drawing, std::optional<std::span<const vector_view>> views = {}) -> std::vector<std::array<float, 4>> {
    @autoreleasepool {
        const Canvas canvas{drawing.view.extent[0], drawing.view.extent[1]};
        const auto picture = canvas.prepared(drawing, views);
        const auto target = canvas.target();
        vector_results results{};
        results.*Output = target;
        Canvas::draw(*picture, results);
        return test::metal::texels(target);
    }
}

}
