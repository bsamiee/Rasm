#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/scheduling/queue.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"
#include "graphics/vector/drawings.h"
#include "graphics/vector/paints.h"
#include "graphics/vector/paths.h"
#include "graphics/vector/picture.h"
#include "metal/operation.hpp"

namespace test::vector {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr metal_packed_float3x2 unmoved{.rows = {{1, 0}, {0, 1}, {0, 0}}};

// --- [TYPES] ---------------------------------------------------------------------------

struct Outline {
    std::vector<vector_verb> verbs{};
    std::vector<simd_double2> points{};
    std::vector<float> weights{};

    static auto line(std::span<const simd_double2> corners, bool closed = false) -> Outline {
        Outline made{.verbs = {vector_verb_move}, .points = corners | std::ranges::to<std::vector>()};
        made.verbs.append_range(std::views::repeat(vector_verb_line, corners.size() - 1U));
        made.verbs.append_range(std::views::repeat(vector_verb_close, closed ? 1 : 0));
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

    auto operator+(const Outline& other) const -> Outline {
        auto joined = *this;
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
    std::vector<id<MTLTexture>> images{};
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

    auto path(const Outline& outline) -> std::uint32_t {
        verbs.append_range(outline.verbs);
        points.append_range(outline.points | std::views::transform([](simd_double2 at) static { return packed_float2{static_cast<float>(at.x), static_cast<float>(at.y)}; }));
        weights.append_range(outline.weights);
        paths.push_back({.verb_count = static_cast<std::uint32_t>(outline.verbs.size())});
        return static_cast<std::uint32_t>(paths.size() - 1U);
    }

    auto paint(const vector_paint& ink) -> std::uint32_t {
        paints.push_back(ink);
        return static_cast<std::uint32_t>(paints.size() - 1U);
    }

    auto solid(float red = 1, float green = 1, float blue = 1, float alpha = 1) -> std::uint32_t {
        return paint({.frame = unmoved, .tint = {red, green, blue, alpha}, .kind = vector_paint_kind_solid});
    }

    auto stroke(const vector_stroke& pen) -> std::uint32_t {
        strokes.push_back(pen);
        return static_cast<std::uint32_t>(strokes.size() - 1U);
    }

    // --- [NODES]

    auto node(vector_node_kind kind, std::size_t item) -> vector_node& {
        return nodes.emplace_back(vector_node{
            .transform = unmoved, .opacity = 1, .kind = kind, .blend_mode = blending_mode_code_normal, .item = static_cast<std::uint32_t>(item), .id = static_cast<std::uint32_t>(nodes.size() + 1U)
        });
    }

    auto draw(std::uint32_t outline, std::uint32_t ink, Blending_mode_code mode = blending_mode_code_normal) -> vector_shape& {
        node(vector_node_kind_shape, shapes.size()).blend_mode = mode;
        return shapes.emplace_back(vector_shape{.path = outline, .stroke = vector_none, .paint = ink, .fill_rule = vector_fill_rule_nonzero});
    }

    template <std::invocable Content>
    auto group(const vector_group& stated, Content content) -> vector_node& {
        groups.push_back(stated);
        return around(vector_node_kind_group, groups.size() - 1U, std::move(content));
    }

    template <std::invocable Content>
    auto copies(const vector_instances& stated, Content content) -> vector_node& {
        instances.push_back(stated);
        return around(vector_node_kind_instances, instances.size() - 1U, std::move(content));
    }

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
            .images = reinterpret_cast<const __unsafe_unretained id<MTLTexture>*>(images.data()),
            .image_count = images.size(),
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

struct Answer {
    scheduling_status status;
    NSError* error;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline constexpr auto cubic_at = [](const auto& controls, double t) static {
    const double left = 1 - t;
    return left * left * left * controls[0] + 3 * left * left * t * controls[1] + 3 * left * t * t * controls[2] + t * t * t * controls[3];
};

// --- [FIXTURES] ------------------------------------------------------------------------

inline auto answered(std::invocable<void**> auto call) -> Answer {
    void* error = nullptr;
    const auto status = std::invoke(call, &error);
    return {.status = status, .error = (__bridge_transfer NSError*)error};
}

inline auto done(std::invocable<void**> auto call) -> void {
    const auto [status, error] = answered(call);
    INFO([NSString stringWithFormat:@"%@", error].UTF8String);
    REQUIRE(status == scheduling_status_done);
}

struct Canvas : metal::Operation_stage {
    using Operation_stage::Operation_stage;

    auto picture(const Drawing& drawing) const -> std::unique_ptr<vector_picture, std::constant_wrapper<vector_picture_destroy>> {
        std::unique_ptr<vector_picture, std::constant_wrapper<vector_picture_destroy>> held{};
        const auto stated = drawing.stated();
        done([&](void** error) { return vector_picture_create(session.get(), &stated, std::out_ptr(held), error); });
        return held;
    }

    auto target(MTLPixelFormat format = MTLPixelFormatRGBA32Float) const -> id<MTLTexture> {
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:size.width height:size.height mipmapped:NO];
        descriptor.storageMode = MTLStorageModeShared;
        descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        return [device newTextureWithDescriptor:descriptor];
    }

    template <typename Item = std::array<float, 4>>
    static auto texels(id<MTLTexture> texture) -> std::vector<Item> {
        std::vector<Item> held(texture.width * texture.height);
        [texture getBytes:held.data() bytesPerRow:texture.width * sizeof(Item) fromRegion:MTLRegionMake2D(0U, 0U, texture.width, texture.height) mipmapLevel:0U];
        return held;
    }

    static auto prepare(vector_picture& picture, std::span<const vector_view> views) -> void {
        const vector_preparation preparation{.picture = &picture, .views = views.data(), .view_count = views.size()};
        done([&](void** error) { return vector_picture_prepare(&preparation, 1U, error); });
    }

    static auto draw(vector_picture& picture, const vector_results& results) -> void {
        done([&](void** error) { return vector_picture_draw(&picture, &results, nullptr, nullptr, error); });
    }
};

inline auto rendered(const Drawing& drawing, std::span<const vector_view> views) -> std::vector<std::array<float, 4>> {
    @autoreleasepool {
        const Canvas canvas{drawing.view.extent[0], drawing.view.extent[1]};
        const auto picture = canvas.picture(drawing);
        const auto target = canvas.target();
        Canvas::prepare(*picture, views);
        Canvas::draw(*picture, {.color = target});
        return Canvas::texels(target);
    }
}

inline auto rendered(const Drawing& drawing) -> std::vector<std::array<float, 4>> { return rendered(drawing, std::span{&drawing.view, 1UZ}); }

}
