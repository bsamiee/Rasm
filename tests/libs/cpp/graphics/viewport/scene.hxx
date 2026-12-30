#pragma once

#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstdint>
#include <functional>
#include <limits>
#include <ranges>

#include "data/parameters/vectors.h"
#include "graphics/shading/camera.h"
#include "graphics/viewport/model.h"
#include "graphics/viewport/view.h"
#include "meshes/solids.hxx"
#include "metal/bindings.hxx"
#include "metal/operation.hxx"

namespace graphics::viewport {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::uint32_t cut_material = 2U;
inline constexpr float endless = std::numeric_limits<float>::infinity();

// --- [TYPES] ---------------------------------------------------------------------------

struct Placed_body {
    id<MTLBuffer> _Nonnull table;
    std::uint32_t triangles{};
    std::array<id<MTLResource>, 2> reached{};
};

struct Scene : test::metal::Operation_stage {
    float pitch;

    explicit Scene(std::uint32_t side = 32U, float step = 0.1F)
        : Operation_stage{side, side}, pitch{step} {}

    auto span() const -> float { return static_cast<float>(size.width) * pitch; }

    auto x(std::uint32_t column) const -> float { return (static_cast<float>(column) + 0.5F - (static_cast<float>(size.width) / 2)) * pitch; }

    auto camera(shading_camera_projection kind = shading_camera_projection_orthographic, float away = 0) const -> shading_camera_view {
        const bool perspective = kind == shading_camera_projection_rectilinear;
        const float window = span() / (perspective && away > 0 ? away : 1);
        return {
            .camera =
                {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, away, 1}}}, .lens = {.kind = kind, .width = size.width, .height = size.height, .size = {window, window}}},
            .depth = {.scale = 1, .reciprocal = static_cast<std::uint32_t>(perspective)}
        };
    }

    // --- [SURFACES]

    auto plane(std::uint32_t role, std::regular_invocable<float, float> auto field) const -> test::metal::Supplied {
        return {.role = role, .object = Operation_stage::plane([&](std::uint32_t column, std::uint32_t row) { return std::invoke(field, x(column), -x(row)); })};
    }

    auto even(std::uint32_t role, std::array<float, 4> color) const -> test::metal::Supplied { return {.role = role, .object = solid(color)}; }

    auto placed(std::regular_invocable<float, float> auto height) const -> test::metal::Supplied {
        return plane(viewport_surface_role_positions, [&](float across, float up) { return std::array{across, up, std::invoke(height, across, up), 1.0F}; });
    }

    auto named(std::regular_invocable<float, float> auto identity) const -> test::metal::Supplied {
        return plane(viewport_surface_role_identities, [&](float across, float up) {
            const auto name = viewport_identity_packed(std::invoke(identity, across, up));
            return std::array{name.x, name.y};
        });
    }

    auto each_pixel(auto visit, const auto&... pictures) const -> void {
        const bool matched = ((std::ranges::size(pictures) == size.pixels()) && ...);
        REQUIRE(matched);
        std::ranges::for_each(std::views::indices(size.width * size.height), [&](std::uint32_t at) {
            const auto column = at % size.width;
            const auto row = at / size.width;
            CAPTURE(column, row);
            std::invoke(visit, x(column), -x(row), pictures[at]...);
        });
    }

    // --- [BODIES]

    auto body(const test::meshes::Solid& mesh, viewport_fill fill = viewport_fill_solid) const -> Placed_body {
        const auto positions = buffer(mesh.positions);
        const auto triangles = buffer(mesh.triangles);
        const auto count = static_cast<std::uint32_t>(mesh.triangles.size() / 3UZ);
        const viewport_body row{
            .positions = positions.gpuAddress,
            .triangles = triangles.gpuAddress,
            .x = {.x = 1},
            .y = {.y = 1},
            .z = {.z = 1},
            .object = 1U,
            .material = 1U,
            .cut_material = cut_material,
            .fill = fill,
            .count = count
        };
        return {.table = buffer(std::array{row}), .triangles = count, .reached = {positions, triangles}};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto facing_plane(packed_float3 origin = {}) -> viewport_plane { return {.origin = origin, .across = {.x = 1}, .up = {.y = 1}}; }

inline constexpr viewport_cut cut_toward_eye{.planes = {facing_plane({.z = -3})}, .count = 1U};

inline auto unit_normal(simd_float3 vector) -> std::array<float, 4> {
    const auto unit = simd_normalize(vector);
    return {unit.x, unit.y, unit.z, 0.0F};
}

}
