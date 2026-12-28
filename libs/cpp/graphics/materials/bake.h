#pragma once

#include "graphics/imaging/relief/domain.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_most_controls = 64, material_cut_columns = 1024, material_cut_rows = 64 };

enum { material_surrounding_sky = 0, material_surrounding_heights = 5, material_surrounding_washed = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_placement {
    packed_float3 origin MEANING("Point of the material in meters under the first corner of the domain");
    float texel PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Width of a texel, 0 where positions state it");
    metal_packed_quaternion turn MEANING("Rotation from the domain into the material, all 0 for none");
} material_placement;

typedef struct Material_region {
    material_placement placement;
    Relief_domain domain;
    metal_grid_origin extent;
    metal_grid_origin first;
    metal_grid_origin continued;
    metal_grid_origin cut MEANING("Texels across the overlap a cut runs through and along it");
    uint32_t stride;
    uint32_t led MEANING("1 where the first control of the record varies");
    uint32_t words MEANING("Words the varying controls of a texel take");
    uint32_t word MEANING("First of them a control writes");
    uint64_t rows;
    uint32_t controls;
    uint32_t axis;
    uint32_t margin;
    float feather;
    float footprint;
    float finest MEANING("Smallest radius the shape of the relief is measured at, 0 for a flat surface");
    uint32_t property;
    uint32_t lanes;
    float scale;
    float bias;
    uint32_t whole;
    uint32_t lane MEANING("Lane of the property water carried off");
    metal_grid_origin mapped MEANING("Place of the first texel in the maps measured around it");
    Relief_domain measured MEANING("Domain of those maps, which can end before the wall does");
    uint32_t windowed MEANING("Bit of each bound texture that such a map fills. The others cover the whole domain");
    uint32_t reserved;
} Material_region;

static_assert(sizeof(material_placement) == 32U && sizeof(Material_region) == 184U && __builtin_offsetof(Material_region, rows) == 96U);
