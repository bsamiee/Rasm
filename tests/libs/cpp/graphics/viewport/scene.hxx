#pragma once

#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstdint>
#include <functional>
#include <ranges>

#include "meshes/solids.hxx"
#include "metal/operation.hxx"

extern "C" {
#include "graphics/shading/camera.h"
#include "graphics/shading/primitives.h"
#include "graphics/viewport/model.h"
#include "graphics/viewport/view.h"
}

namespace graphics::viewport {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::uint32_t cut_material = 2U;
inline constexpr viewport_plane toward_eye{.origin = {.x = 0, .y = 0, .z = -3}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}};

// --- [TYPES] ---------------------------------------------------------------------------

struct Placed_body {
    viewport_body row{};
    std::array<id<MTLResource>, 2> reached{};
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

    auto named(std::regular_invocable<float, float> auto identity) const -> test::metal::Supplied {
        const auto packed = [&](std::uint32_t column, std::uint32_t row) { return viewport_identity_packed(std::invoke(identity, x(column), y(row))); };
        return {.role = viewport_surface_role_identities, .object = stage.filled(stage.size, MTLPixelFormatRG32Uint, packed)};
    }

    auto each_pixel(const auto& pixels, auto visit) const -> void {
        std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) { std::invoke(visit, at % side, at / side, pixels[at]); });
    }

    // --- [BODIES]

    auto body(const test::meshes::Solid& solid, viewport_fill fill = viewport_fill_solid) const -> Placed_body {
        const auto positions = stage.buffer(solid.positions);
        const auto triangles = stage.buffer(solid.triangles);
        return {
            .row =
                {.positions = positions.gpuAddress,
                    .triangles = triangles.gpuAddress,
                    .x = {.x = 1, .y = 0, .z = 0},
                    .y = {.x = 0, .y = 1, .z = 0},
                    .z = {.x = 0, .y = 0, .z = 1},
                    .object = 1U,
                    .material = 1U,
                    .cut_material = cut_material,
                    .fill = fill,
                    .count = static_cast<std::uint32_t>(solid.triangles.size() / 3U)},
            .reached = {positions, triangles}
        };
    }
};

}
