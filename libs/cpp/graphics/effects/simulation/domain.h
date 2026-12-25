#pragma once

#include "../../shading/grid.h"
#include "../../shading/parameter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum simulation_side : uint32_t { simulation_side_closed, simulation_side_open, simulation_side_periodic } simulation_side;

typedef enum simulation_shape_kind : uint32_t { simulation_shape_kind_solid, simulation_shape_kind_distance, simulation_shape_kind_coverage } simulation_shape_kind;

typedef struct simulation_shape {
    metal_table_texture_3d field MEANING("Signed meters to a surface, or coverage from 0 to 1, over the box of this shape");
    simulation_shape_kind kind MEANING("Rounded box, distance field or coverage");
    float radius PARAMETER("m", 0.0F, __FLT_MAX__, "Rounding of a solid. Half the extent on every axis gives a sphere");
    packed_float3 center PARAMETER("m", -__FLT_MAX__, __FLT_MAX__, "Middle of the shape in the domain");
    packed_float3 extent PARAMETER("m", 0.0F, __FLT_MAX__, "Half the size of its box");
    metal_packed_quaternion turn MEANING("Rotation of the shape about its center. All zeros leave it upright");
} simulation_shape;

typedef struct simulation_domain {
    packed_float3 size PARAMETER("m", 0.0F, __FLT_MAX__, "Extent of the box. Cells divide it evenly, and a grid one cell deep is flat");
    simulation_side lower MEANING("What holds matter in at the start of each axis")[3];
    simulation_side upper MEANING("What holds matter in at the end of each axis")[3];
} simulation_domain;

static_assert(sizeof(simulation_domain) == 36U && alignof(simulation_domain) == 4U);
static_assert(__builtin_offsetof(simulation_domain, lower) == 12U && __builtin_offsetof(simulation_domain, upper) == 24U);

static_assert(sizeof(simulation_shape) == 56U && alignof(simulation_shape) == 8U);
static_assert(__builtin_offsetof(simulation_shape, center) == 16U && __builtin_offsetof(simulation_shape, turn) == 40U);

#ifdef __METAL_VERSION__

typedef metal::texture3d<float, metal::access::sample> Grid_field;
typedef metal::texture3d<float, metal::access::read> Grid_cells;
typedef metal::texture3d<float, metal::access::write> Grid_output;

struct Grid {
    int3 cells;
    float3 spacing;
    bool3 open_below;
    bool3 open_above;
    bool3 joined;

    template <typename Texture>
    static auto of(const simulation_domain domain, const Texture cells) -> Grid {
        return of(domain, int3(int(cells.get_width()), int(cells.get_height()), int(cells.get_depth())));
    }

    static auto of(const simulation_domain domain, const int3 count) -> Grid {
        const auto held = [&](const simulation_side side) {
            return bool3(domain.lower[0] == side && domain.upper[0] == side, domain.lower[1] == side && domain.upper[1] == side, domain.lower[2] == side && domain.upper[2] == side);
        };
        const uint3 below(domain.lower[0], domain.lower[1], domain.lower[2]);
        const uint3 above(domain.upper[0], domain.upper[1], domain.upper[2]);
        return {count, float3(domain.size) / float3(count), below == uint(simulation_side_open), above == uint(simulation_side_open), held(simulation_side_periodic) & (count > 1)};
    }

    auto narrowest() const -> float {
        const float3 along = metal::select(float3(INFINITY), spacing, cells > 1);
        return metal::min3(along.x, along.y, along.z);
    }

    auto holds(const int3 cell) const -> bool { return metal::all(cell >= 0 && cell < cells); }

    auto wrapped(const int3 cell) const -> int3 { return metal::select(cell, cell - cells * int3(metal::floor(float3(cell) / float3(cells))), joined); }

    auto center(const int3 cell) const -> float3 { return (float3(cell) + 0.5F) * spacing; }

    auto coordinate(const float3 place) const -> float3 {
        const float3 size = float3(cells);
        return metal::select(metal::clamp(place, 0.5F, size - 0.5F), place, joined) / size;
    }

    auto fallen(const float3 place) const -> float {
        const float3 nearest = metal::min(metal::select(float3(1.0F), 2.0F * place, open_below), metal::select(float3(1.0F), 2.0F * (float3(cells) - place), open_above));
        return metal::saturate(metal::min3(nearest.x, nearest.y, nearest.z));
    }

    auto enclosed(const float3 place) const -> float {
        const float3 beyond = metal::max(metal::select(float3(0.0F), -place, open_below), metal::select(float3(0.0F), place - float3(cells), open_above));
        return metal::saturate(1.0F - metal::max3(beyond.x, beyond.y, beyond.z));
    }
};

struct Blocks {
    uint3 ratio;
    uint3 span;

    template <typename Fine, typename Coarse>
    static auto between(const Fine fine, const Coarse coarse) -> Blocks {
        const uint3 ratio = uint3(fine.get_width(), fine.get_height(), fine.get_depth()) / uint3(coarse.get_width(), coarse.get_height(), coarse.get_depth());
        return {ratio, ratio};
    }

    auto face(const uint axis) const -> Blocks { return {ratio, metal::select(span, uint3(1U), uint3(0U, 1U, 2U) == axis)}; }

    template <typename Read>
    auto mean(const uint3 block, const Read read) const {
        const uint count = span.x * span.y * span.z;
        return fold(0U, count, 1U, decltype(read(block))(0.0F), [&](const uint at, const auto held) {
            return held + read(block * ratio + uint3(at % span.x, at / span.x % span.y, at / (span.x * span.y)));
        }) / float(count);
    }
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler grid_linear(metal::coord::normalized, metal::address::repeat, metal::filter::linear);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto axis_unit(const uint axis) -> int3 { return int3(axis == 0U, axis == 1U, axis == 2U); }

template <typename Value>
[[gnu::always_inline]] static inline auto along_axes(const Value value) -> metal::vec<decltype(value(0U)), 3> {
    return {value(0U), value(1U), value(2U)};
}

static inline auto turned(const float4 turn, const float3 vector) -> float3 { return vector + 2.0F * metal::cross(turn.xyz, metal::cross(turn.xyz, vector) + turn.w * vector); }

static inline auto occupied(const simulation_shape shape, const float3 point, const float width) -> float {
    constexpr metal::sampler bounded(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float3 local = turned(float4(shape.turn) * float4(-1.0F, -1.0F, -1.0F, 1.0F), point - float3(shape.center));
    const float3 extent(shape.extent);
    const auto stored = [&] { return shape.field.sample(bounded, 0.5F + 0.5F * local / extent, metal::level(0.0F)).r; };
    const auto rounded = [&](const float radius) {
        const float3 beyond = metal::abs(local) - (extent - radius);
        return metal::length(metal::max(beyond, 0.0F)) + metal::min(metal::max3(beyond.x, beyond.y, beyond.z), 0.0F) - radius;
    };
    const auto covered = [&](const float distance) { return metal::saturate(0.5F - distance / width); };
    switch (shape.kind) {
    case simulation_shape_kind_solid:
        return covered(rounded(shape.radius));
    case simulation_shape_kind_distance:
        return covered(metal::max(stored(), rounded(0.0F)));
    case simulation_shape_kind_coverage:
        return metal::all(metal::abs(local) <= extent) ? stored() : 0.0F;
    }
}

#endif
