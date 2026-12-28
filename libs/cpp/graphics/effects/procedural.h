#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "coverage.h"
#include "graphics/effects/particles/populations.h"
#include "graphics/imaging/procedural/atmosphere.h"
#include "graphics/imaging/procedural/shapes.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/fields/scatter.h"

enum { shader_radiance_reduction_bits = 2U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_reaction_diffusion_uniforms {
    shader_varying feed_rate;
    shader_varying kill_rate;
    float diffusion_a;
    float diffusion_b;
    float delta_time;
} shader_reaction_diffusion_uniforms;

typedef struct shader_scatter_coverage {
    shader_coverage density;
    shader_coverage size;
    shader_coverage gain;
    shader_coverage attractor;
} shader_scatter_coverage;

typedef struct shader_starfield {
    shader_scatter_coverage stars;
    shader_scatter_coverage clusters;
    Starfield_layer sky MEANING("Sky over places counted from the middle of the view in its short sides, which take the part of its frame");
    uint32_t colors MEANING("Colors of the stars, then of the nebula, bound with the view");
} shader_starfield;

typedef struct shader_lightning {
    Bolt_path path;
    Bolt_field field;
    float support PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Distance from a stroke at which its light ends, in places of the bolt");
    float radiance;
    float flash MEANING("Share of the picture's light the flash leaves");
    uint32_t branches;
} shader_lightning;

typedef struct shader_shape {
    Shape_layer style;
    packed_float2 half_size MEANING("Half the sides of the panel in the middle of the frame");
    float corner;
    packed_float2 disc MEANING("Middle of the disc that melts into the panel");
    float disc_radius;
    float melting PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Distance over which the two join");
    float fill PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity inside the outline");
} shader_shape;

typedef struct shader_population_field {
    shader_scatter elements;
    metal_scatter_parameters clusters;
    metal_cluster_parameters cluster;
    population_sprite sprite;
} shader_population_field;

typedef struct shader_alpha_outline {
    shader_varying width;
    float reach;
    float alignment;
    float range;
} shader_alpha_outline;

static_assert(sizeof(shader_reaction_diffusion_uniforms) == 144U && alignof(shader_reaction_diffusion_uniforms) == 16U);
static_assert(sizeof(shader_starfield) == 1520U && alignof(shader_starfield) == 16U);
static_assert(sizeof(shader_lightning) == 100U && alignof(shader_lightning) == 4U);
static_assert(sizeof(shader_shape) == 220U && alignof(shader_shape) == 4U);
static_assert(sizeof(shader_population_field) == 1184U && alignof(shader_population_field) == 16U);
static_assert(sizeof(shader_alpha_outline) == 80U && alignof(shader_alpha_outline) == 16U);
