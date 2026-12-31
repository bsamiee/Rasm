#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#include "field.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/kernel.h"
#include "graphics/shading/surfaces/location.h"

#include "evaluation.h"
#else
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { field_distribution_bins = 1024 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PLACES]

typedef struct field_grid {
    packed_float3 origin MEANING("Place of the middle of the first texel or cell");
    packed_float3 across MEANING("Way from one to the next along a row");
    packed_float3 down MEANING("Way from one row to the next");
    packed_float3 inward MEANING("Way from one layer of cells to the next");
    packed_float2 extent MEANING("Width and height of the whole picture, for fields laid by a share of it or read once for all of it");
    packed_float2 corner MEANING("Place of its first corner");
    packed_float2 along MEANING("Way its width runs in the plane, of any length, 0 along the first axis");
    packed_float3 right MEANING("Way to the same place one repeat further along a row, 0 where the picture does not repeat");
    packed_float3 below MEANING("Way to it one repeat further down");
    float stretch PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Most a regular spacing may change by to come round with it");
    float time PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time the fields are read at");
    float shutter PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time over which they are averaged");
    uint32_t block MEANING("Cells along each side of a block, where a list of blocks says which part of a box is filled");
} field_grid;

typedef struct field_point {
    packed_float3 point MEANING("Where fields are read, as a piece, a particle, a grain or a station of a path");
    packed_float3 across MEANING("Width it is averaged over to the right, or along the piece");
    packed_float3 down MEANING("Width it is averaged over downward, or across the piece");
    float time PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time they are read at");
    float shutter PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time over which they are averaged");
} field_point;

// --- [RESULTS]

typedef enum __attribute__((enum_extensibility(closed))) field_texel : uint32_t {
    field_texel_lanes MEANING("Its four lanes"),
    field_texel_moments MEANING("Mean of one lane, the variance hidden there, then its slope across and down, a texel at a time")
} field_texel;

typedef struct field_output {
#ifdef __METAL_VERSION__
    metal::texture2d<float, metal::access::write> texture;
#else
    uint64_t texture SLOT(gpu) MEANING("Resource ID of the texture that takes the result, of two dimensions for a plane and three for a box. 0 for a list of points");
#endif
    field_texel holds;
    field_lane lane MEANING("Lane whose moments it holds");
} field_output;

typedef struct field_distribution {
    uint32_t below MEANING("Order of the least value, counted down from the greatest number there is");
    uint32_t above MEANING("Order of the greatest value");
    uint32_t count MEANING("Texels or pieces measured");
    uint32_t reserved;
    uint32_t bins MEANING("How many lie in each of the even steps from the least to the greatest")[field_distribution_bins];
} field_distribution;

static_assert(sizeof(field_grid) == 112U && alignof(field_grid) == 4U && sizeof(field_point) == 44U && alignof(field_point) == 4U);
static_assert(sizeof(field_output) == 16U && alignof(field_output) == 8U);
static_assert(sizeof(field_distribution) == 16U + 4U * field_distribution_bins && __builtin_offsetof(field_distribution, bins) == 16U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] float field_distribution_value(const field_distribution* _Nonnull distribution, float share);

#ifdef __cplusplus
}
#endif

#else

// --- [VALUES] --------------------------------------------------------------------------

constant bool fields_are_sparse [[function_constant(field_sparse_constant)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Field_volume_output {
    metal::texture3d<float, metal::access::write> texture;
    field_texel holds;
    field_lane lane;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto prepared_texel(const field_texel holds, const field_lane lane, const Field_sample found) -> float4 {
    const Dual<2> level = found.lane(lane);
    return holds == field_texel_lanes ? found.value : float4(level.value, level.variance, level.slope);
}

[[gnu::always_inline]] static inline auto grid_site(const field_grid grid, const uint3 cell) -> Field_site {
    const float3 at = float3(grid.origin) + float(cell.x) * float3(grid.across) + float(cell.y) * float3(grid.down) + float(cell.z) * float3(grid.inward);
    return Field_site(Surface_location{at, float3(grid.across), float3(grid.down), 1.0F, {{grid.right, grid.below}}}, grid.time, grid.shutter);
}

[[gnu::always_inline]] static inline auto grid_textures(const device void* const chain, const field_grid grid) -> Field_textures {
    const float2 along(grid.along);
    return Field_textures::behind(chain, float2(grid.extent), float2(grid.corner), metal::any(along != 0.0F) ? metal::normalize(along) : float2(1.0F, 0.0F));
}

template <typename Host, typename Take, typename... Type>
[[gnu::always_inline]] static inline auto fields_taken(const device uchar* const chain, const Field_types<void, Type...> types, const Field_site at, const Host host, const Take take) -> void {
    fields_read(chain, types, at, host, 0U, [&](const uint count, const auto read, const Field_sample found) __attribute__((always_inline)) {
        const uint result = read.step().result;
        result != 0U ? take(result - 1U, found) : void();
        return count + 1U;
    });
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Host, typename... Type>
[[kernel]] void fields_plane(const device uchar* chain [[buffer(0)]], const constant field_grid& grid [[buffer(1)]], const device field_output* outputs [[buffer(2)]]) {
    const uint2 cell = grid_position();
    const Field_site at = grid_site(grid, uint3(cell, 0U));
    const Field_textures textures = grid_textures(chain, grid);
    const auto host = [&]() -> Host {
        if constexpr (metal::is_same_v<Host, Field_textures>) {
            return textures;
        } else {
            return {textures, at, grid.stretch};
        }
    };
    fields_taken(chain, Field_types<void, Type...>{}, at, host(), [&](const uint index, const Field_sample found) {
        const field_output output = outputs[index];
        output.texture.write(prepared_texel(output.holds, output.lane, found), cell);
    });
}

template <typename None, typename... Type>
[[kernel]] void fields_box(const device uchar* chain [[buffer(0)]],
    const constant field_grid& grid [[buffer(1)]],
    const device Field_volume_output* outputs [[buffer(2)]],
    const device metal::packed_uint3* blocks [[buffer(3), function_constant(fields_are_sparse)]]) {
    const uint3 thread_there = grid_index();
    const auto listed = [&] {
        const uint row = thread_there.x / grid.block;
        return uint3(blocks[thread_there.y]) * grid.block + uint3(thread_there.x % grid.block, row % grid.block, row / grid.block);
    };
    const uint3 cell = fields_are_sparse ? listed() : thread_there;
    fields_taken(chain, Field_types<None, Type...>{}, grid_site(grid, cell), grid_textures(chain, grid), [&](const uint index, const Field_sample found) {
        const Field_volume_output output = outputs[index];
        output.texture.write(prepared_texel(output.holds, output.lane, found), cell);
    });
}

template <typename None, typename... Type>
[[kernel]] void fields_points(const device uchar* chain [[buffer(0)]],
    const constant field_grid& grid [[buffer(1)]],
    const device field_output* outputs [[buffer(2)]],
    const device field_point* points [[buffer(3)]],
    const constant uint& results [[buffer(4)]],
    device packed_float4* values [[buffer(5)]]) {
    const uint row = grid_position().x;
    const field_point there = points[row];
    const Field_site at(Surface_location{float3(there.point), float3(there.across), float3(there.down)}, there.time, there.shutter);
    fields_taken(chain, Field_types<None, Type...>{}, at, grid_textures(chain, grid), [&](const uint index, const Field_sample found) {
        values[row * results + index] = packed_float4(prepared_texel(outputs[index].holds, outputs[index].lane, found));
    });
}

#endif
