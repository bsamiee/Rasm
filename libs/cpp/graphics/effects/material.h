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

typedef struct shader_finish_studio {
    MATERIAL_FLOAT4 sky;
    MATERIAL_FLOAT4 horizon;
    MATERIAL_FLOAT4 strip;
    MATERIAL_FLOAT4 view;
    MATERIAL_FLOAT4 specular;
    MATERIAL_FLOAT4 coat;
    MATERIAL_FLOAT4 fuzz;
    MATERIAL_FLOAT2 coat_rotation;
    uint32_t sample_offset;
    uint32_t sample_seed;
    float environment;
    float roughness_from_slope;
    uint32_t lights;
    uint32_t samples;
} shader_finish_studio;

typedef struct shader_surface_finish {
    shader_finish_film film;
    MATERIAL_FLOAT4 origin;
    float scale;
    float opacity;
    float roughness;
    float metalness;
    float anisotropy;
    float clear_coat;
    float coat_roughness;
    float sheen;
    float diffuse_roughness;
    float coat_ior;
    float coat_darkening;
    uint32_t seed;
    float time;
    float dielectric_f0;
    float relief_strength;
    float projected_scale;
    MATERIAL_FLOAT4 projection;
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
    MATERIAL_FLOAT4 stock;
    float growth_variation;
    uint32_t continuous_stock;
    uint32_t ray_count;
    float ray_width;
    float plate_share;
    float plate_rise;
    float bend_frequency;
    float tissue_relief;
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
    MATERIAL_FLOAT2 cut_angles;
    MATERIAL_FLOAT2 vein_angles;
    float cut_spacing;
    float vein_width;
    float vein_bend;
    float vein_relief;
    float mineral_scale;
    float mineral_contrast;
    float mineral_relief;
    float vein_roughness;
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
    MATERIAL_FLOAT2 pore_sizes;
    MATERIAL_FLOAT2 aggregate_sizes;
    float pore_depth;
    float aggregate_pitch;
    float aggregate_relief;
    float aggregate_exposure;
    float aggregate_roughness;
    float joint_depth;
    float tie_depth;
    float board_angle;
    float stain_scale;
    float removal_depth;
    float aggregate_cover;
    float paste_relief;
    float wash;
    float fracture;
    float pore_aspect;
    float pore_clustering;
    MATERIAL_FLOAT4 aggregate_light;
    MATERIAL_FLOAT4 aggregate_dark;
    float paste_scale;
    float matrix_scale;
    float board_length;
    float board_joint_width;
    float board_lift;
    float board_transfer_depth;
    float saw_spacing;
    float saw_depth;
    float tie_seat_radius;
    float tie_fill;
    float paste_contrast;
    float board_contact;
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
    float arris;
    float spall;
    float mortar_crown;
    float mortar_roughness;
    float face_relief;
    float face_pitch;
    float face_angle;
    float face_stretch;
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
    MATERIAL_FLOAT2 yarn_widths;
    float crimp;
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
    MATERIAL_FLOAT2 slope_range;
    MATERIAL_FLOAT2 tint_range;
    float embed_depth;
    float center_jitter;
    float radius_variation;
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
    float glaze_thickness;
    float pool_reach;
    float crackle_depth;
    float mortar_roughness;
    float spall;
    float arris;
    float body_roughness;
    float glaze_roughness;
    MATERIAL_FLOAT4 body;
} shader_ceramic;

typedef struct shader_terrazzo {
    shader_surface_finish finish;
    MATERIAL_FLOAT4 binder;
    float smallest_chip;
    float largest_chip;
    float density;
    float chip_relief;
    uint32_t chips;
    float grading;
    float angularity;
    float chip_roughness;
    float wear;
} shader_terrazzo;

typedef struct shader_machined {
    shader_surface_finish finish;
    MATERIAL_FLOAT4 tint;
    MATERIAL_FLOAT2 center;
    float angle;
    float groove_spacing;
    float groove_depth;
    float jitter;
    MATERIAL_FLOAT2 jitter_scale;
    MATERIAL_FLOAT2 cross_frequencies;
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
static_assert(sizeof(shader_finish_studio) == 144U && alignof(shader_finish_studio) == 16U);
static_assert(sizeof(shader_surface_finish) == 112U && alignof(shader_surface_finish) == 16U);
static_assert(sizeof(shader_paper_fold) == 16U && alignof(shader_paper_fold) == 8U);
static_assert(sizeof(shader_paper) == 160U && alignof(shader_paper) == 16U);
static_assert(sizeof(shader_timber) == 256U && alignof(shader_timber) == 16U);
static_assert(sizeof(shader_stone) == 240U && alignof(shader_stone) == 16U);
static_assert(sizeof(shader_concrete) == 368U && alignof(shader_concrete) == 16U);
static_assert(sizeof(shader_masonry_course) == 8U && alignof(shader_masonry_course) == 4U);
static_assert(sizeof(shader_masonry) == 224U && alignof(shader_masonry) == 16U);
static_assert(sizeof(shader_fabric) == 224U && alignof(shader_fabric) == 16U);
static_assert(sizeof(shader_liquid_metal) == 176U && alignof(shader_liquid_metal) == 16U);
static_assert(sizeof(shader_metal_flake) == 208U && alignof(shader_metal_flake) == 16U);
static_assert(sizeof(shader_ceramic) == 240U && alignof(shader_ceramic) == 16U);
static_assert(sizeof(shader_terrazzo) == 176U && alignof(shader_terrazzo) == 16U);
static_assert(sizeof(shader_machined) == 176U && alignof(shader_machined) == 16U);
static_assert(sizeof(shader_lit) == 144U && alignof(shader_lit) == 16U);
static_assert(sizeof(shader_thin_film) == 144U && alignof(shader_thin_film) == 16U);
static_assert(sizeof(shader_relief_map) == 128U && alignof(shader_relief_map) == 16U);
static_assert(sizeof(shader_film_map) == 24U && alignof(shader_film_map) == 4U);
static_assert(sizeof(shader_world_texture) == 48U && alignof(shader_world_texture) == 16U);
