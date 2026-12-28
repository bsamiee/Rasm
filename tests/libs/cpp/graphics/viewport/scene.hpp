#pragma once

#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "meshes/solids.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/shading/camera.h"
#include "graphics/shading/primitives.h"
#include "graphics/viewport/model.h"
#include "graphics/viewport/view.h"
}

namespace viewport {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::uint32_t cut_materials = 100U;
inline constexpr viewport_plane toward_eye{.origin = {.x = 0, .y = 0, .z = -3}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}};
inline constexpr viewport_plane rightward{.origin = {}, .across = {.x = 0, .y = 1, .z = 0}, .up = {.x = 0, .y = 0, .z = 1}};

// --- [TYPES] ---------------------------------------------------------------------------

struct Body {
    test::meshes::Solid solid;
    packed_float3 origin{};
    std::uint32_t precedence{};
    viewport_fill fill{viewport_fill_solid};
};

struct Placed_bodies {
    std::vector<viewport_body> rows;
    std::vector<id<MTLResource>> reached;
};

struct Scene {
    std::uint32_t side{32U};
    float pitch{0.1F};
    test::metal::Operation_stage stage{side, side};

    auto x(std::uint32_t column) const -> float { return (static_cast<float>(column) + 0.5F - (static_cast<float>(side) / 2)) * pitch; }

    auto y(std::uint32_t row) const -> float { return -x(row); }

    auto camera(shading_camera_projection kind = shading_camera_projection_orthographic) const -> shading_camera_view {
        const float window = static_cast<float>(side) * pitch;
        return {
            .camera = {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}}, .lens = {.kind = kind, .width = side, .height = side, .size = {window, window}}},
            .depth = {.scale = 1, .reciprocal = kind == shading_camera_projection_rectilinear ? 1U : 0U}
        };
    }

    // --- [SURFACES]

    auto plane(std::uint32_t role, std::regular_invocable<float, float> auto field) const -> test::metal::Supplied {
        return {.role = role, .object = stage.plane([&](std::uint32_t column, std::uint32_t row) { return std::invoke(field, x(column), y(row)); })};
    }

    auto even(std::uint32_t role, std::array<float, 4> color) const -> test::metal::Supplied {
        return plane(role, [color](float, float) { return color; });
    }

    auto placed(std::regular_invocable<float, float> auto height, std::uint32_t role = viewport_surface_role_positions) const -> test::metal::Supplied {
        return plane(role, [&](float across, float up) { return std::array{across, up, std::invoke(height, across, up), 1.0F}; });
    }

    auto flat(float height = -10) const -> test::metal::Supplied {
        return placed([height](float, float) { return height; });
    }

    auto names() const -> id<MTLTexture> _Nonnull {
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG32Uint width:side height:side mipmapped:NO];
        descriptor.storageMode = MTLStorageModeShared;
        descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        const id<MTLTexture> made = [stage.device newTextureWithDescriptor:descriptor];
        REQUIRE(made != nil);
        return made;
    }

    auto named(std::regular_invocable<float, float> auto identity) const -> test::metal::Supplied {
        const auto texel = [&](std::uint32_t at) { return viewport_identity_packed(std::invoke(identity, x(at % side), y(at / side))); };
        const auto texels = std::views::indices(side * side) | std::views::transform(texel) | std::ranges::to<std::vector>();
        const auto made = names();
        [made replaceRegion:MTLRegionMake2D(0U, 0U, side, side) mipmapLevel:0U withBytes:texels.data() bytesPerRow:side * sizeof(texels.front())];
        return {.role = viewport_surface_role_identities, .object = made};
    }

    auto each_pixel(const auto& pixels, auto visit) const -> void {
        std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) { std::invoke(visit, at % side, at / side, pixels[at]); });
    }

    // --- [BODIES]

    auto bodies(std::span<const Body> given, float mirror = 1) const -> Placed_bodies {
        const auto uploaded = [&](const Body& body) {
            const auto& solid = body.solid;
            return std::array<id<MTLBuffer> _Nullable, 3>{stage.buffer(solid.positions), stage.buffer(solid.triangles), solid.normals.empty() ? nil : stage.buffer(solid.normals)};
        };
        const auto buffers = given | std::views::transform(uploaded) | std::ranges::to<std::vector>();
        const auto row = [&](std::uint32_t at) {
            const auto& body = given[at];
            return viewport_body{
                .positions = buffers[at][0].gpuAddress,
                .triangles = buffers[at][1].gpuAddress,
                .normals = buffers[at][2].gpuAddress,
                .x = {.x = mirror, .y = 0, .z = 0},
                .y = {.x = 0, .y = 1, .z = 0},
                .z = {.x = 0, .y = 0, .z = 1},
                .origin = body.origin,
                .object = at + 1U,
                .material = at + 1U,
                .cut_material = cut_materials + at + 1U,
                .precedence = body.precedence,
                .fill = body.fill,
                .count = static_cast<std::uint32_t>(body.solid.triangles.size() / 3U)
            };
        };
        return {
            .rows = std::views::indices(static_cast<std::uint32_t>(given.size())) | std::views::transform(row) | std::ranges::to<std::vector>(),
            .reached = buffers | std::views::join | std::views::filter([](id<MTLBuffer> _Nullable held) static { return held != nil; }) | std::ranges::to<std::vector<id<MTLResource>>>()
        };
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto turned(test::meshes::Solid solid) -> test::meshes::Solid {
    std::ranges::for_each(std::views::indices(solid.triangles.size() / 3U), [&](std::size_t face) { std::swap(solid.triangles[(3U * face) + 1U], solid.triangles[(3U * face) + 2U]); });
    return solid;
}

}
