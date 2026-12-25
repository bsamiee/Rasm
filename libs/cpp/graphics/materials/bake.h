#pragma once

#include "../imaging/relief/domain.h"
#include "../shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_most_controls = 64, material_most_words = 4096, material_cut_columns = 1024, material_cut_rows = 64 };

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
    uint32_t varied;
    uint32_t words;
    uint32_t controls;
    uint32_t rows;
    uint32_t axis;
    uint32_t margin;
    float feather;
    float footprint;
    uint32_t property;
    uint32_t lanes;
    float scale;
    float bias;
    uint32_t whole;
} Material_region;

static_assert(sizeof(material_placement) == 32U && sizeof(Material_region) == 136U);
