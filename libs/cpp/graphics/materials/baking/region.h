#pragma once

#include "graphics/imaging/relief/domain.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_cut_columns = 1024, material_cut_rows = 64, material_reduction_texels = 1024 };

enum { material_surrounding_sky = 0, material_surrounding_heights = 5, material_surrounding_washed = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Material_region {
    metal_packed_quaternion turn MEANING("Rotation from the domain into the material");
    packed_float3 origin MEANING("Point of the material in meters under the first corner of the domain");
    float texel;
    Relief_domain domain;
    metal_grid_origin extent;
    metal_grid_origin first;
    metal_grid_origin continued;
    metal_grid_origin cut MEANING("Texels across the overlap a cut runs through and along it");
    uint32_t stride;
    uint32_t moved MEANING("1 where a break moved the matter in view, whose place on the domain each surface states");
    uint32_t words MEANING("Texels along each side of the block a texel of the output covers");
    uint32_t word MEANING("First texel of that block a pass adds");
    uint64_t rows;
    uint32_t axis;
    uint32_t margin;
    float feather;
    float stretch MEANING("Most a regular spacing may change by to close the tile");
    float footprint;
    float finest MEANING("Smallest radius the shape of the relief is measured at, 0 for a flat surface");
    uint32_t whole;
    uint32_t lane MEANING("Lane of the property water carried off");
    uint32_t windowed MEANING("Bit of each bound texture that such a map fills. The others cover the whole domain");
    uint32_t slot MEANING("Material the bake forms among those a texture of slots names");
    uint32_t object;
    uint32_t instance;
    uint32_t face;
    metal_grid_origin mapped MEANING("Place of the first texel in the maps measured around it");
    Relief_domain measured MEANING("Domain of those maps, which can end before the wall does");
} Material_region;

static_assert(sizeof(Material_region) == 184U && __builtin_offsetof(Material_region, rows) == 96U);

#ifdef __METAL_VERSION__

struct Bake_pixel {
    uint2 pixel;
    uint index;
    uint2 stored;

    explicit Bake_pixel(const constant Material_region& region)
        : pixel{grid_position()}, index{(pixel.y - region.first.y) * region.stride + pixel.x - region.first.x}, stored{region.whole != 0U ? pixel : pixel - uint2(region.first.x, region.first.y)} {}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto extent_of(const constant Material_region& region) -> uint2 { return uint2(region.extent.x, region.extent.y); }

static inline auto window_origin(const constant Material_region& region) -> int2 { return int2(region.mapped.x, region.mapped.y) - int2(region.first.x, region.first.y); }

static inline auto coverage_at(metal::texture2d<float, metal::access::read> positions, metal::texture2d<uint, metal::access::read> slots, const constant Material_region& region, const uint2 pixel)
    -> float {
    return read_or(slots, pixel, uint4(region.slot)).x == region.slot ? read_or(positions, pixel, float4(1.0F)).a : 0.0F;
}

static inline auto continued_pixel(const constant Material_region& region, const uint2 pixel) -> uint2 { return pixel + extent_of(region) * uint2(region.continued.x, region.continued.y); }

#endif
