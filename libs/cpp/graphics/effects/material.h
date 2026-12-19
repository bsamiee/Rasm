#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#elif __STDC_HOSTED__
#include <simd/vector_types.h>
#include <stdint.h>
#else
#include "../shading/primitives.h"
#endif

#if defined(__METAL_VERSION__) || __STDC_HOSTED__
#define MATERIAL_FLOAT2 simd_float2
#define MATERIAL_FLOAT4 simd_float4
#else
#define MATERIAL_FLOAT2 alignas(sizeof(packed_float2)) packed_float2
#define MATERIAL_FLOAT4 alignas(sizeof(packed_float4)) packed_float4
#endif

#include "../shading/color.h"
#ifdef __METAL_VERSION__
#include "../shading/brdf.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shader_material_channels : uint32_t {
    shader_material_channels_lit,
    shader_material_channels_properties,
    shader_material_channels_normal,
    shader_material_channels_base
} shader_material_channels;

enum { shader_weave_words = 8 };

// --- [MODELS] --------------------------------------------------------------------------

// --- [SURFACE]

typedef struct shader_finish_light {
    MATERIAL_FLOAT4 direction;
    MATERIAL_FLOAT4 color;
} shader_finish_light;

typedef struct shader_finish_film {
    float thickness;
    float refractive_index;
    float substrate_index;
    float strength;
} shader_finish_film;

typedef struct shader_surface_finish {
    shader_finish_film film;
    MATERIAL_FLOAT4 origin;
    MATERIAL_FLOAT4 sky;
    MATERIAL_FLOAT4 horizon;
    MATERIAL_FLOAT4 strip;
    float scale;
    float opacity;
    float roughness;
    float metalness;
    float anisotropy;
    float clear_coat;
    float coat_roughness;
    float sheen;
    float environment;
    float roughness_from_slope;
    uint32_t lights;
    uint32_t seed;
    float time;
    float dielectric_f0;
    float relief_strength;
    float projected_scale;
} shader_surface_finish;

// --- [PATTERNS]

typedef struct shader_paper_fold {
    MATERIAL_FLOAT2 center;
    float angle;
    float relief;
} shader_paper_fold;

typedef struct shader_paper {
    shader_surface_finish finish;
    MATERIAL_FLOAT4 tint;
    float scale;
    float tooth;
    float fiber;
    float laid;
    uint32_t folds;
} shader_paper;

typedef struct shader_timber {
    shader_surface_finish finish;
    MATERIAL_FLOAT4 earlywood;
    MATERIAL_FLOAT4 latewood;
    MATERIAL_FLOAT4 patina;
    MATERIAL_FLOAT2 board;
    float joint;
    float cut_angle;
    float ring_spacing;
    float latewood_fraction;
    float fiber_distortion;
    float pore_depth;
    float ray_visibility;
    float contrast;
    float age;
} shader_timber;

typedef struct shader_stone {
    shader_surface_finish finish;
    MATERIAL_FLOAT4 ground;
    MATERIAL_FLOAT4 cloud;
    MATERIAL_FLOAT4 vein;
    MATERIAL_FLOAT2 slab;
    float vein_scale;
    float sharpness;
    uint32_t bookmatched;
} shader_stone;

typedef struct shader_concrete {
    shader_surface_finish finish;
    MATERIAL_FLOAT4 base;
    MATERIAL_FLOAT4 stain;
    MATERIAL_FLOAT4 recess;
    MATERIAL_FLOAT2 panel;
    MATERIAL_FLOAT2 ties;
    float tie_radius;
    float board_width;
    float board_relief;
    float joint_width;
    float pore_pitch;
    float pore_density;
    float stain_angle;
    float stain_strength;
} shader_concrete;

typedef struct shader_masonry_course {
    float offset;
    float brick_width;
} shader_masonry_course;

typedef struct shader_masonry {
    shader_surface_finish finish;
    MATERIAL_FLOAT4 light;
    MATERIAL_FLOAT4 dark;
    MATERIAL_FLOAT4 mortar;
    MATERIAL_FLOAT2 module;
    MATERIAL_FLOAT2 origin;
    float stagger;
    float mortar_width;
    float depth;
    uint32_t courses;
} shader_masonry;

typedef struct shader_fabric {
    shader_surface_finish finish;
    MATERIAL_FLOAT4 warp;
    MATERIAL_FLOAT4 weft;
    MATERIAL_FLOAT2 threads;
    float twist;
    float thread_height;
    float warp_share;
    uint32_t columns;
    uint32_t rows;
    uint32_t warp_on_top[shader_weave_words];
} shader_fabric;

typedef struct shader_liquid_metal {
    shader_surface_finish finish;
    MATERIAL_FLOAT4 tint;
    MATERIAL_FLOAT2 center;
    MATERIAL_FLOAT2 half_extent;
    float speed;
    float flow_scale;
    float displacement;
    float radius;
    uint32_t masked;
} shader_liquid_metal;

typedef struct shader_metal_flake {
    shader_surface_finish finish;
    MATERIAL_FLOAT4 binder;
    MATERIAL_FLOAT4 light;
    MATERIAL_FLOAT4 dark;
    float pitch;
    float density;
    float flake_radius;
    float flake_roughness;
} shader_metal_flake;

typedef struct shader_ceramic {
    shader_surface_finish finish;
    MATERIAL_FLOAT4 glaze;
    MATERIAL_FLOAT4 absorption;
    MATERIAL_FLOAT4 mortar;
    MATERIAL_FLOAT2 tile;
    float joint;
    float depth;
    float crackle_scale;
    float crackle_width;
    float pooling;
    float crackle;
} shader_ceramic;

typedef struct shader_terrazzo {
    shader_surface_finish finish;
    MATERIAL_FLOAT4 binder;
    float smallest_chip;
    float largest_chip;
    float density;
    float chip_relief;
    uint32_t chips;
} shader_terrazzo;

typedef struct shader_machined {
    shader_surface_finish finish;
    MATERIAL_FLOAT4 tint;
    MATERIAL_FLOAT2 center;
    float angle;
    float groove_spacing;
    float groove_depth;
} shader_machined;

typedef struct shader_lit {
    shader_surface_finish finish;
    MATERIAL_FLOAT4 base;
    float relief;
    uint32_t sourced;
} shader_lit;

typedef struct shader_thin_film {
    shader_surface_finish finish;
    MATERIAL_FLOAT4 base;
    float cosine;
    float variation;
    uint32_t sourced;
} shader_thin_film;

// --- [MAPS]

typedef struct shader_relief_map {
    shader_surface_finish finish;
    float height;
    uint32_t normals;
    metal_display_encoding source;
    metal_display_encoding destination;
} shader_relief_map;

typedef struct shader_film_map {
    shader_finish_film film;
    metal_display_encoding source;
    metal_display_encoding destination;
} shader_film_map;

typedef struct shader_world_texture {
    MATERIAL_FLOAT4 origin;
    float tile;
    float sharpness;
    float rotation;
    float variation;
    uint32_t seed;
    float rotation_variation;
    float blend_exponent;
    float normal_strength;
} shader_world_texture;

#undef MATERIAL_FLOAT2
#undef MATERIAL_FLOAT4

static_assert(sizeof(shader_material_channels) == 4U && alignof(shader_material_channels) == 4U);
static_assert(sizeof(shader_finish_light) == 32U && alignof(shader_finish_light) == 16U);
static_assert(sizeof(shader_finish_film) == 16U && alignof(shader_finish_film) == 4U);
static_assert(sizeof(shader_surface_finish) == 144U && alignof(shader_surface_finish) == 16U);
static_assert(sizeof(shader_paper_fold) == 16U && alignof(shader_paper_fold) == 8U);
static_assert(sizeof(shader_paper) == 192U && alignof(shader_paper) == 16U);
static_assert(sizeof(shader_timber) == 240U && alignof(shader_timber) == 16U);
static_assert(sizeof(shader_stone) == 224U && alignof(shader_stone) == 16U);
static_assert(sizeof(shader_concrete) == 240U && alignof(shader_concrete) == 16U);
static_assert(sizeof(shader_masonry_course) == 8U && alignof(shader_masonry_course) == 4U);
static_assert(sizeof(shader_masonry) == 224U && alignof(shader_masonry) == 16U);
static_assert(sizeof(shader_fabric) == 240U && alignof(shader_fabric) == 16U);
static_assert(sizeof(shader_liquid_metal) == 208U && alignof(shader_liquid_metal) == 16U);
static_assert(sizeof(shader_metal_flake) == 208U && alignof(shader_metal_flake) == 16U);
static_assert(sizeof(shader_ceramic) == 224U && alignof(shader_ceramic) == 16U);
static_assert(sizeof(shader_terrazzo) == 192U && alignof(shader_terrazzo) == 16U);
static_assert(sizeof(shader_machined) == 192U && alignof(shader_machined) == 16U);
static_assert(sizeof(shader_lit) == 176U && alignof(shader_lit) == 16U);
static_assert(sizeof(shader_thin_film) == 176U && alignof(shader_thin_film) == 16U);
static_assert(sizeof(shader_relief_map) == 160U && alignof(shader_relief_map) == 16U);
static_assert(sizeof(shader_film_map) == 24U && alignof(shader_film_map) == 4U);
static_assert(sizeof(shader_world_texture) == 48U && alignof(shader_world_texture) == 16U);
