#pragma once

#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/camera.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#else
#include "graphics/shading/fields/pictures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { simulation_most_side = 2048, simulation_most_bodies = 1024, simulation_most_cycles = 32 };

typedef enum __attribute__((enum_extensibility(closed))) simulation_constant : uint32_t { simulation_constant_followed MEANING("1 where a record of the pass follows a field") } simulation_constant;

#ifdef __METAL_VERSION__
constexpr metal::sampler grid_linear(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) simulation_side : uint32_t { simulation_side_closed, simulation_side_open, simulation_side_periodic } simulation_side;

typedef enum __attribute__((enum_extensibility(closed))) simulation_shape_measure : uint32_t {
    simulation_shape_measure_coverage MEANING("The field gives the share of each place that is there, from 0 to 1"),
    simulation_shape_measure_distance MEANING("The field gives the meters to a surface, below 0 inside it")
} simulation_shape_measure;

typedef struct SUBJECT(form) simulation_shape {
    uint32_t field FIELD("Field that cuts a shape out of its box, as a picture, a stroke, a volume or a noise does. 0 fills the whole box");
    field_lane lane MEANING("Lane of that field, as the fourth of a picture with an alpha");
    simulation_shape_measure measure;
    float radius PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Rounding of the box. Half the extent on every axis gives a ball");
    packed_float3 center PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Middle of the box in the scene");
    packed_float3 extent PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Half the size of the box");
    metal_packed_quaternion turn PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Rotation of the box about its center. All zeros leave it upright");
} simulation_shape;

typedef struct SUBJECT(form) simulation_domain {
    packed_float3 origin PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "First corner of the box in the scene, in which shapes, forces and results are placed");
    packed_float3 size PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Extent of the box. Cells divide it evenly, and a grid one cell deep is flat");
    simulation_side lower MEANING("What holds matter in at the start of each axis")[3];
    simulation_side upper MEANING("What holds matter in at the end of each axis")[3];
} simulation_domain;

typedef struct SUBJECT(form) simulation_body {
    simulation_shape shape;
    packed_float3 velocity PARAMETER(parameter_unit_meter_per_second, -__FLT_MAX__, __FLT_MAX__, "Travel of the body");
    packed_float3 spin PARAMETER(parameter_unit_radian_per_second, -__FLT_MAX__, __FLT_MAX__, "Turning rate about its center");
    float openness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its speed a flow keeps on the way through the thinnest side, as through a screen or a tree. 0 for a wall") USUAL(0.0F, 0.9F);
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 6000.0F, "Temperature of its skin");
    float warming PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "How quickly matter beside it takes that temperature. 0 for a body that gives no heat") USUAL(0.0F, 50.0F);
} simulation_body;

typedef struct SUBJECT(form) simulation_standing {
    simulation_domain domain;
    uint32_t bodies PARAMETER(parameter_unit_one, 0, simulation_most_bodies, "Bodies bound beside the record");
    float time PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time fields are read at");
    float interval PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time over which they are averaged");
} simulation_standing;

static_assert(sizeof(simulation_domain) == 48U && alignof(simulation_domain) == 4U);
static_assert(__builtin_offsetof(simulation_domain, size) == 12U && __builtin_offsetof(simulation_domain, lower) == 24U && __builtin_offsetof(simulation_domain, upper) == 36U);

static_assert(sizeof(simulation_shape) == 56U && alignof(simulation_shape) == 4U);
static_assert(__builtin_offsetof(simulation_shape, center) == 16U && __builtin_offsetof(simulation_shape, turn) == 40U);

static_assert(sizeof(simulation_body) == 92U && alignof(simulation_body) == 4U && __builtin_offsetof(simulation_body, openness) == 80U);
static_assert(sizeof(simulation_standing) == 60U && alignof(simulation_standing) == 4U && __builtin_offsetof(simulation_standing, bodies) == 48U);

#ifdef __METAL_VERSION__

struct Grid {
    int3 cells;
    float3 origin;
    float3 spacing;
    bool3 open_below;
    bool3 open_above;
    bool3 joined;

    template <typename Texture>
    static auto extent(const Texture field) -> uint3 {
        return {field.get_width(), field.get_height(), field.get_depth()};
    }

    template <typename Texture>
    static auto of(const simulation_domain domain, const Texture field) -> Grid {
        return of(domain, int3(extent(field)));
    }

    static auto of(const simulation_domain domain, const int3 count) -> Grid {
        const uint3 below(domain.lower[0], domain.lower[1], domain.lower[2]);
        const uint3 above(domain.upper[0], domain.upper[1], domain.upper[2]);
        const bool3 deep = count > 1;
        const auto kept = [&](const uint3 sides, const simulation_side side) { return deep & (sides == uint(side)); };
        return {
            count,
            float3(domain.origin),
            float3(domain.size) / float3(count),
            kept(below, simulation_side_open),
            kept(above, simulation_side_open),
            kept(below, simulation_side_periodic) & kept(above, simulation_side_periodic)
        };
    }

    auto narrowest() const -> float {
        const float3 along = metal::select(float3(INFINITY), spacing, cells > 1);
        return metal::any(cells > 1) ? metal::min3(along.x, along.y, along.z) : metal::min3(spacing.x, spacing.y, spacing.z);
    }

    auto steepness() const -> float3 { return metal::select(float3(0.0F), 1.0F / (spacing * spacing), cells > 1); }

    auto diffusing(const float rate, const float interval) const -> float { return metal::min(rate, 0.5F / (interval * metal::dot(steepness(), 1.0F))); }

    auto holds(const int3 cell) const -> bool { return metal::all(cell >= 0 && cell < cells); }

    auto wrapped(const int3 cell) const -> int3 { return metal::select(cell, cell - cells * int3(metal::floor((float3(cell) + 0.5F) / float3(cells))), joined); }

    auto around(const int3 cell) const -> int3 { return metal::select(cell, cell + metal::select(int3(0), cells, cell < 0) - metal::select(int3(0), cells, cell >= cells), joined); }

    auto point(const float3 place) const -> float3 { return metal::fma(place, spacing, origin); }

    auto place(const float3 point) const -> float3 { return (point - origin) / spacing; }

    auto center(const int3 cell) const -> float3 { return point(float3(cell) + 0.5F); }

    auto coordinate(const float3 place) const -> float3 {
        const float3 size = float3(cells);
        return metal::select(metal::clamp(place, 0.5F, size - 0.5F), place, joined) / size;
    }

    auto fallen(const float3 place) const -> float {
        const float3 near = metal::saturate(2.0F * metal::min(metal::select(float3(1.0F), place, open_below), metal::select(float3(1.0F), float3(cells) - place, open_above)));
        return near.x * near.y * near.z;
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
        const uint3 ratio = Grid::extent(fine) / Grid::extent(coarse);
        return {ratio, ratio};
    }

    auto face(const uint axis) const -> Blocks { return {ratio, metal::select(span, uint3(1U), uint3(0U, 1U, 2U) == axis)}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CELLS]

static inline auto cell_of(const uint order, const uint3 size) -> uint3 { return {order % size.x, order / size.x % size.y, order / (size.x * size.y)}; }

template <uint Most, typename Read>
static inline auto block_mean(const Blocks blocks, const uint3 block, const Read read) {
    const uint3 taps = metal::min(blocks.span, Most);
    const Steps<Most * Most * Most> steps(taps.x * taps.y * taps.z);
    return fold(steps, decltype(read(block))(0.0F), [&](const uint at, const auto held) { return held + read(block * blocks.ratio + cell_of(at, taps) * blocks.span / taps); }) / float(steps.count);
}

static inline auto dithered(const float4 value, const uint4 place, const uint turn) -> float4 {
    const float4 magnitude = metal::max(as_type<float4>(as_type<uint4>(value) & as_type<uint>(INFINITY)), float(HALF_MIN));
    const float4 draws = metal::fract(unit_draws(pcg(place)) + golden_sequence(turn));
    return float4(half4(value + float(HALF_EPSILON) * magnitude * (draws - 0.5F)));
}

// --- [PICTURES]

static inline auto is_open(const metal::texture3d<float, metal::access::read> openness, const uint3 cell) -> bool { return metal::is_null_texture(openness) || openness.read(cell).w > 0.5F; }

static inline auto pictured(const metal::texture3d<float> picture, const Grid grid, const float3 place, const float4 otherwise) -> float4 {
    const auto read = [&] {
        const float3 margin = 0.5F / float3(metal::min(uint3(grid.cells), Grid::extent(picture)));
        const float3 share = place / float3(grid.cells);
        return picture.sample(grid_linear, metal::select(metal::clamp(share, margin, 1.0F - margin), share, grid.joined));
    };
    return metal::is_null_texture(picture) ? otherwise : read();
}

// --- [DERIVATIVES]

static inline auto axis_unit(const uint axis) -> int3 { return int3(axis == 0U, axis == 1U, axis == 2U); }

static inline auto side_step(const uint side) -> int3 { return ((side & 1U) != 0U ? 1 : -1) * axis_unit(side >> 1U); }

template <typename Value>
[[gnu::always_inline]] static inline auto along_axes(const Value value) -> metal::vec<decltype(value(0U)), 3> {
    return {value(0U), value(1U), value(2U)};
}

template <typename Read>
static inline auto volume_slope(const float3 spacing, const Read read) -> float3 {
    return along_axes([&](const uint axis) { return read(axis_unit(axis)) - read(-axis_unit(axis)); }) / (2.0F * spacing);
}

template <typename Read>
static inline auto laplacian(const Grid grid, const Read read) {
    const auto center = read(int3(0));
    const float3 steepness = grid.steepness();
    const auto along = [&](const uint axis) { return steepness[axis] * (read(axis_unit(axis)) + read(-axis_unit(axis)) - 2.0F * center); };
    return along(0U) + along(1U) + along(2U);
}

// --- [SHAPES]

static inline auto occupied(const simulation_shape shape, const float3 point, const float width, const float4 followed = float4(1.0F)) -> float {
    const float3 local = shading::inverse_rotated(float4(shape.turn), point - float3(shape.center));
    const float3 beyond = metal::abs(local) - (float3(shape.extent) - shape.radius);
    const float box = metal::length(metal::max(beyond, 0.0F)) + metal::min(metal::max3(beyond.x, beyond.y, beyond.z), 0.0F) - shape.radius;
    const float given = shape.field != 0U ? Field_sample(followed).lane(shape.lane).value : 1.0F;
    const auto covered = [&](const float distance) { return metal::saturate(0.5F - distance / width); };
    return shape.field != 0U && shape.measure == simulation_shape_measure_distance ? covered(metal::max(box, given)) : covered(box) * metal::saturate(given);
}

static inline auto domain_shape(const simulation_domain domain) -> simulation_shape {
    const float3 half_size = 0.5F * float3(domain.size);
    return {.center = packed_float3(float3(domain.origin) + half_size), .extent = packed_float3(half_size)};
}

static inline auto resolved_shape(const simulation_shape shape, const Grid grid) -> simulation_shape {
    const float3 extent(shape.extent);
    const float3 grown = metal::max(grid.narrowest() - extent, 0.0F);
    const float3 rounder = metal::select(float3(INFINITY), grown, grid.cells > 1);
    const float added = metal::any(grid.cells > 1) ? metal::min3(rounder.x, rounder.y, rounder.z) : 0.0F;
    return shape.field == 0U ? with<&simulation_shape::extent, &simulation_shape::radius>(shape, packed_float3(extent + grown), shape.radius + added) : shape;
}

static inline auto shape_content(const simulation_shape shape, const Grid grid, const float blur) -> float {
    const bool3 deep = grid.cells > 1;
    const float radius = shape.radius;
    const float3 core = metal::select(float3(0.0F), metal::max(float3(shape.extent) - radius, 0.0F), deep);
    const float reach = metal::dot(core, 1.0F);
    const float faces = metal::dot(core, core.yzx);
    const float bent = blur * blur / 24.0F;
    const uint axes = uint(deep.x) + uint(deep.y) + uint(deep.z);
    const float round = M_PI_F * radius;
    const float solid = 8.0F * (core.x * core.y * core.z + radius * faces) + 2.0F * round * radius * (reach + 2.0F / 3.0F * radius) + 4.0F * bent * (M_PI_F * reach + 2.0F * round);
    const float flat = 4.0F * (faces + radius * reach) + round * radius + 2.0F * M_PI_F * bent;
    return axes == 3U ? solid : axes == 2U ? flat : 2.0F * (reach + radius);
}

#else

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Counts of cells nearest to a stated side that a grid can halve again and again. An axis shorter than one cell takes one") void simulation_domain_cells_read(
    const simulation_domain* domain, float cell PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Side of a cell"), uint32_t* cells MEANING("Takes the count along each of the three axes"));

[[gnu::nothrow]] MEANING("Volume of so many cells over the box, as one lane of numbers. Its texture, slot, unit and time are left to its reader") field_picture simulation_domain_field(
    const simulation_domain* domain, const uint32_t* cells MEANING("Cells along each of the three axes"));

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
