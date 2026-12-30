#pragma once

#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <initializer_list>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/parameters/vectors.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/vector/drawings.h"
#include "graphics/vector/outlines.h"
#include "graphics/vector/paints.h"
#include "graphics/vector/paths.h"

namespace test::vector {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr packed_float3x2 unmoved{.rows = {{1, 0}, {0, 1}, {0, 0}}};

// --- [TYPES] ---------------------------------------------------------------------------

struct Outline {
    std::vector<vector_verb> verbs{};
    std::vector<packed_float2> points{};
    std::vector<float> weights{};

    static auto line(std::span<const simd_double2> corners, bool closed = false) -> Outline { return segments(corners, vector_verb_line, corners.size() - 1UZ, closed); }

    static auto rectangle(double x, double y, double width, double height) -> Outline {
        return line(std::array{simd_double2{x, y}, simd_double2{x + width, y}, simd_double2{x + width, y + height}, simd_double2{x, y + height}}, true);
    }

    static auto cubic(const std::array<simd_double2, 4>& controls) -> Outline { return segments(controls, vector_verb_cubic, 1UZ, false); }

    static auto circle(simd_double2 center, double radius, bool closed = true) -> Outline {
        constexpr std::array<simd_double2, 9> corners{{{1, 0}, {1, 1}, {0, 1}, {-1, 1}, {-1, 0}, {-1, -1}, {0, -1}, {1, -1}, {1, 0}}};
        constexpr auto arcs = corners.size() / 2U;
        const auto points_on_circle = corners | std::views::transform([=](simd_double2 corner) { return center + radius * corner; });
        return segments(points_on_circle, vector_verb_conic, arcs, closed, std::vector(arcs, std::numbers::sqrt2_v<float> / 2));
    }

    auto append(const Outline& other) -> void {
        verbs.append_range(other.verbs);
        points.append_range(other.points);
        weights.append_range(other.weights);
    }

    friend auto operator+(Outline joined, const Outline& other) -> Outline {
        joined.append(other);
        return joined;
    }

    auto path(std::uint32_t seed = 0U) const -> vector_path { return {.verb_count = static_cast<std::uint32_t>(verbs.size()), .seed = seed}; }

    auto stated(std::span<const vector_path> paths) const [[clang::lifetimebound]] -> vector_paths {
        return {
            .paths = paths.data(),
            .path_count = paths.size(),
            .verbs = verbs.data(),
            .verb_count = verbs.size(),
            .points = points.data(),
            .point_count = points.size(),
            .weights = weights.data(),
            .weight_count = weights.size()
        };
    }

private:
    static auto segments(const std::ranges::input_range auto& controls, vector_verb verb, std::size_t count, bool closed, std::vector<float> conics = {}) -> Outline {
        const auto packed = [](simd_double2 point) static -> packed_float2 { return simd_float(point); };
        const auto steps = std::views::concat(std::views::single(vector_verb_move), std::views::repeat(verb, count), std::views::repeat(vector_verb_close, static_cast<int>(closed)));
        return {.verbs = steps | std::ranges::to<std::vector>(), .points = controls | std::views::transform(packed) | std::ranges::to<std::vector>(), .weights = std::move(conics)};
    }
};

struct Drawing {
    vector_view view;
    bool numbered{true};
    Outline geometry{};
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

    Drawing(vector_view frame, bool number_nodes)
        : view{frame}, numbered{number_nodes} {}

    Drawing(std::uint32_t width, std::uint32_t height, simd_float4 background = simd_float4{0, 0, 0, 0})
        : view{
              .transform = {.c0 = {.x = 1, .y = 0, .z = 0}, .c1 = {.x = 0, .y = 1, .z = 0}, .c2 = {.x = 0, .y = 0, .z = 1}},
              .background = background,
              .extent = {width, height},
              .regions = 64U,
              .flatness = 0x1p-9F
          } {}

    template <typename Row>
    static auto append(std::vector<Row>& rows, const Row& row) -> std::uint32_t {
        const auto index = static_cast<std::uint32_t>(rows.size());
        rows.push_back(row);
        return index;
    }

    auto path(const Outline& outline) -> std::uint32_t {
        geometry.append(outline);
        return append(paths, outline.path());
    }

    auto solid(packed_float4 tint = packed_float4{1, 1, 1, 1}) -> std::uint32_t { return append(paints, {.frame = unmoved, .tint = tint, .kind = vector_paint_kind_solid}); }

    // --- [NODES]

    auto node(vector_node_kind kind, std::size_t item) -> vector_node& {
        const auto key = numbered ? static_cast<std::uint32_t>(nodes.size() + 1U) : 0U;
        return nodes.emplace_back(vector_node{.transform = unmoved, .opacity = 1, .kind = kind, .blend_mode = shading_blend_mode_normal, .item = static_cast<std::uint32_t>(item), .id = key});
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

    auto stated() const [[clang::lifetimebound]] -> vector_drawing {
        return {
            .paths = geometry.stated(paths),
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

}
