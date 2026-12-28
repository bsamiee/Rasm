#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include <metal_curves>

#include "graphics/shading/numerics/iteration.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { warp_most_cells = 4096 };

#ifndef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Warp_mesh {
    const simd_float4* _Nonnull nodes MEANING("Crossings of lines ruled evenly over the picture from edge to edge, row by row: where each lands, right and down as shares of the width and height, how "
                                              "high the sheet lies there, and its coverage");
    uint32_t columns MEANING("Crossings along a row, at least 2");
    uint32_t rows MEANING("Rows of them, at least 2");
} Warp_mesh;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Writes the plane a mesh is read from: the nodes, and under them the bounds of each cell. It has the columns of the mesh and twice its rows less "
                         "one") void imaging_warp_mesh_plane(const Warp_mesh* _Nonnull mesh, simd_float4* _Nonnull plane);

[[gnu::nothrow]] MEANING("Farthest the mesh moves a point of the picture, as shares of its width and height") packed_float2 imaging_warp_mesh_farthest(const Warp_mesh* _Nonnull mesh);

#ifdef __cplusplus
}
#endif

#else

// --- [TYPES] ---------------------------------------------------------------------------

struct Catmull_rom {
    auto operator()(const float share) const -> metal::float3x4 {
        const metal::float4x4 own(1.0F);
        return metal::float3x4(metal::catmull_rom(share, own[0], own[1], own[2], own[3]),
            metal::catmull_rom_derivative(share, own[0], own[1], own[2], own[3]),
            metal::catmull_rom_second_derivative(share, own[0], own[1], own[2], own[3]));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto mesh_weights(const float at, const uint cell, const uint cells) -> metal::float2x4 {
    const auto ended = [&](const float4 held) {
        const float2 beyond = held.xw * float2(cell == 0U, cell + 1U == cells);
        return held + beyond.x * float4(-1.0F, 2.0F, -1.0F, 0.0F) + beyond.y * float4(0.0F, -1.0F, 2.0F, -1.0F);
    };
    const metal::float3x4 inner = Catmull_rom{}(at);
    return metal::float2x4(ended(inner[0]), ended(inner[1]));
}

template <typename Plane>
[[gnu::always_inline]] static inline auto warp_landed(const Plane plane, const float2 share) -> float3 {
    struct Landing {
        float2 rank;
        float3 place;
        bool settled;
    };

    struct Sought {
        float2 at;
        float missed;
    };

    constexpr uint most_tries = 5U;
    constexpr uint most_steps = 8U;
    constexpr float overlap = 1e-3F;
    constexpr float settled = 1e-4F;
    const uint2 nodes(plane.get_width(), (plane.get_height() + 1U) / 2U);
    const uint2 cells = nodes - 1U;

    const auto sought = [&](const uint2 cell, const bool folds, const Landing highest) __attribute__((always_inline)) {
        const auto held = collected<16U>(
            [&](const uint index) __attribute__((always_inline)) { return float4(plane.read(uint2(metal::clamp(int2(cell) + int2(index % 4U, index / 4U) - 1, int2(0), int2(cells))))); });
        const auto lane = [&](const int axis) __attribute__((always_inline)) {
            const auto row = [&](const uint first) { return float4(held[first][axis], held[first + 1U][axis], held[first + 2U][axis], held[first + 3U][axis]); };
            return metal::float4x4(row(0U), row(4U), row(8U), row(12U));
        };
        const metal::float4x4 right = lane(0);
        const metal::float4x4 down = lane(1);
        const auto stepped = [&](const uint, const Sought from) __attribute__((always_inline)) {
            const metal::float2x4 across = mesh_weights(from.at.x, cell.x, cells.x);
            const metal::float2x4 along = mesh_weights(from.at.y, cell.y, cells.y);
            const auto traced = [&](const metal::float4x4 way) {
                const float4 row = way * along[0];
                return float3(metal::dot(across[0], row), metal::dot(across[1], row), metal::dot(across[0], way * along[1]));
            };
            const float3 x = traced(right);
            const float3 y = traced(down);
            const float2 rest = share - float2(x.x, y.x);
            const float2 slope_across(x.y, y.y);
            const float2 slope_down(x.z, y.z);
            const float2 way = safe_div(float2(wedge(rest, slope_down), wedge(slope_across, rest)), float2(wedge(slope_across, slope_down)), float2(1.0F));
            return Sought{metal::clamp(from.at + metal::clamp(way, -0.5F, 0.5F), -0.25F, 1.25F), metal::max(metal::abs(way.x), metal::abs(way.y))};
        };
        const auto tried = [&](const uint index, const Landing best) __attribute__((always_inline)) {
            const float2 corner = float2(index & 1U, (index >> 1U) & 1U) - 0.5F;
            const Sought found = fold(Steps<most_steps>(), Sought{index == 0U ? float2(0.5F) : 0.5F + 0.7F * corner, 1.0F}, stepped, [&](const Sought at) { return at.missed > settled; });
            const float2 place = (float2(cell) + found.at) / float2(cells);
            const float2 sheet = metal::mix(metal::mix(held[5U].zw, held[6U].zw, found.at.x), metal::mix(held[9U].zw, held[10U].zw, found.at.x), found.at.y);
            const float2 rank(sheet.x, place.x + place.y);
            const bool reached = found.missed <= settled;
            const bool inside = reached && metal::all(found.at >= -overlap) && metal::all(found.at <= 1.0F + overlap);
            const bool above = rank.x > best.rank.x || (rank.x == best.rank.x && rank.y > best.rank.y);
            const bool done = best.settled || (reached && !folds);
            return inside && above ? Landing{rank, float3(place, metal::saturate(sheet.y)), done} : Landing{best.rank, best.place, done};
        };
        const Landing found = fold(Steps<most_tries>(), Landing{highest.rank, highest.place, false}, tried, [](const Landing best) { return !best.settled; });
        return Landing{found.rank, found.place, false};
    };
    const auto covered = [&](const uint index, const Landing highest) __attribute__((always_inline)) {
        const uint2 cell(index % cells.x, index / cells.x);
        const float4 bounds(plane.read(uint2(cell.x, nodes.y + cell.y)));
        const bool within = metal::all(share >= metal::min(bounds.xy, bounds.zw)) && metal::all(share <= metal::max(bounds.xy, bounds.zw));
        return within ? sought(cell, bounds.x > bounds.z, highest) : highest;
    };
    return fold(Steps<uint(warp_most_cells)>(cells.x * cells.y), Landing{float2(-INFINITY), float3(share, 0.0F), false}, covered).place;
}

#endif
