#pragma once

#ifdef __METAL_VERSION__
#include <simd/matrix_types.h>

#include <metal_stdlib>
#else
#include <simd/types.h>
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/lines.h"
#include "../shading/projections.h"
#include "../shading/visibility.h"
#include "coverage.h"
#include "../shading/parameter.h"
#include "../shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_ray_most_samples = 8, shader_sun_most_positions = shader_ray_most_samples };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_line_segment {
    packed_float3 start;
    float start_arc;
    packed_float3 end;
    float end_arc;
    float length;
    uint32_t edge;
    uint32_t projected MEANING("Set where its arcs count pixels in place of length");
} shader_line_segment;

typedef struct shader_mesh_vertex {
    packed_float3 position;
    uint32_t object;
    simd_half4 color;
    uint32_t normal MEANING("Direction as snorm10a2");
} shader_mesh_vertex;

typedef struct shader_splat {
    packed_float3 center;
    float opacity;
    packed_float3 axes MEANING("Deviations along three directions, the columns of a root of the covariance")[3];
} shader_splat;

typedef struct shader_view_plane {
    simd_float3 origin;
    simd_float3 across;
    simd_float3 up;
} shader_view_plane;

typedef struct shader_draft_stroke {
    simd_float4 color;
    simd_float4 first;
    simd_float4 second;
    float width;
    float phase;
    float reach MEANING("Half widths a line runs past either end");
    float rounding MEANING("Share of its half width a cap rounds");
} shader_draft_stroke;

typedef struct shader_draft_lines {
    metal_depth_view camera;
    shader_draft_stroke visible;
    shader_draft_stroke hidden;
    uint32_t passes;
    float overshoot MEANING("Pixels a pencil runs past either end");
    float wobble MEANING("Pixels a pencil strays to a side");
    float pressure MEANING("Share by which pressure thins a pencil line");
    float grain MEANING("Share of a pencil line the paper breaks up");
    float frequency MEANING("Strays along each unit of length");
    float end_pressure MEANING("Pressure at either end, as a share of the middle");
    float pressure_exponent;
    uint32_t seed;
    float bias MEANING("Depth behind a surface where a line starts to count as hidden");
    float fade MEANING("Share of a hidden line that depth takes away");
    float fade_depth;
} shader_draft_lines;

typedef struct shader_section_cut {
    metal_depth_view camera;
    shader_view_plane plane;
    simd_float4 color;
    simd_float4 ink;
    float bias MEANING("Distance a surface may lie in front of the cut and still be filled");
    float spacing MEANING("Distance between hatch lines, 0 for none");
    float angle;
    float hatch_width;
    uint32_t border MEANING("Pixels of outline around the cut");
} shader_section_cut;

typedef struct shader_xray {
    metal_depth_view camera;
    float density;
    float rim_exponent;
    float facing MEANING("Density of a surface seen head-on, as a share of its rim");
    float others MEANING("Density of every other object, as a share of the focused one");
    uint32_t focus;
    float bias;
} shader_xray;

typedef struct shader_glass_layers {
    metal_depth_view camera;
    simd_float4 tint;
    float depth_bias;
    float tail_depth_falloff;
    float tail_opacity;
    float reserved;
} shader_glass_layers;

typedef struct shader_splat_view {
    metal_depth_view camera;
    simd_float3 lower;
    simd_float3 upper;
    float support MEANING("Deviations at which a splat ends");
    float variance MEANING("Squared pixels every splat is widened by");
    uint32_t count;
    uint32_t degree MEANING("Highest band of spherical harmonics");
} shader_splat_view;

typedef struct shader_material_capture {
    metal_depth_view camera;
    float rotation;
} shader_material_capture;

typedef struct shader_cavity {
    metal_depth_view camera;
    float ridge;
    float valley;
    int32_t stride;
    float reach MEANING("Difference in depth beyond which a neighbor belongs to another surface");
} shader_cavity;

typedef struct shader_eye_dome {
    metal_depth_view camera;
    float strength;
    int32_t near_radius;
    int32_t far_radius;
    float far_share;
} shader_eye_dome;

typedef struct shader_occlusion {
    metal_depth_view camera;
    metal_occlusion_parameters occlusion;
} shader_occlusion;

typedef struct shader_contact_shadow {
    metal_depth_view camera;
    simd_float3 light;
    metal_contact_parameters contact;
    float length;
    float normal_bias;
    uint32_t seed;
} shader_contact_shadow;

typedef struct shader_occluded_ghost {
    metal_depth_view camera;
    simd_float4 tint;
    float bias MEANING("Share of its distance a part may lie behind the scene and still count as visible");
    float spacing MEANING("Pixels between dots");
    float dot_radius MEANING("Radius of a dot, as a share of the spacing");
    uint32_t outline MEANING("Pixels of outline");
} shader_occluded_ghost;

typedef struct shader_ground_reflection {
    metal_depth_view camera;
    shader_view_plane plane;
    simd_float4 environment;
    float reach;
    float thickness;
    float steps;
    float reflectance;
    float plane_tolerance;
    float normal_bias;
    float roughness;
    float edge_fade MEANING("Share of the picture over which reflections fade at its edges");
    float normal_alignment;
    float distance_fade_start;
} shader_ground_reflection;

typedef struct shader_reference_grid {
    metal_depth_view camera;
    shader_view_plane plane;
    simd_float4 minor;
    simd_float4 major;
    simd_float4 horizontal;
    simd_float4 vertical;
    float spacing;
    float subdivisions;
    float minor_width;
    float major_width;
    float reach;
} shader_reference_grid;

typedef struct shader_isoline_band {
    metal_isolines lines;
    shader_texture_channel channel;
} shader_isoline_band;

typedef struct shader_surface_angle {
    simd_float3 axis;
    simd_float3 north MEANING("Direction angles around the axis start from, zero to measure the angle to the axis");
    float offset;
    float sense;
    uint32_t faceted;
} shader_surface_angle;

typedef struct shader_angle_bands {
    float lower;
    float upper;
    float opacity;
    float bands;
    float period MEANING("Angle after which the measure repeats, infinity for never");
} shader_angle_bands;

typedef struct shader_cool_warm {
    metal_depth_view camera;
    simd_float3 light;
    simd_float3 cool;
    simd_float3 warm;
    float highlight;
    float shininess;
    float material MEANING("Share the color of the object keeps");
} shader_cool_warm;

typedef struct shader_reflection_lines {
    metal_depth_view camera;
    simd_float3 axis;
    simd_float3 dark;
    simd_float3 light;
    float cycles;
    float softness;
    float opacity;
} shader_reflection_lines;

typedef struct shader_ray_tracing {
    float lift MEANING("Meters a ray starts above its surface");
    float reach MEANING("Meters after which nothing hides light");
    uint32_t mask MEANING("Bits of the instances that hide light in the low 8. Any above them where curves are among those");
    uint32_t sequence MEANING("First sample taken, so passes add up");
} shader_ray_tracing;

typedef struct shader_sun_shadow {
    packed_float3 sun MEANING("Unit direction toward the sun");
    float edge MEANING("Cosine of half the angle the sun covers");
    shader_ray_tracing tracing;
    packed_float3 up;
} shader_sun_shadow;

typedef struct shader_sun_position {
    packed_float3 direction MEANING("Unit direction toward the sun");
    float light MEANING("Hours it stands there, or the energy it sends in them");
} shader_sun_position;

typedef struct shader_sunlight {
    shader_ray_tracing tracing;
    uint32_t count;
} shader_sunlight;

typedef struct shader_sky_exposure {
    packed_float3 up;
    float contrast MEANING("Brightening of the sky from the horizon to the zenith, over their mean");
    shader_ray_tracing tracing;
    uint32_t rays;
} shader_sky_exposure;

typedef struct shader_daylight_ramp {
    packed_float2 range MEANING("Values at the first and last color of the ramp");
    uint32_t relative MEANING("1 for the share of the sky that is seen, 0 for a sum of light");
} shader_daylight_ramp;

static_assert(sizeof(shader_line_segment) == 44U && alignof(shader_line_segment) == 4U);
static_assert(sizeof(shader_mesh_vertex) == 32U && alignof(shader_mesh_vertex) == 8U);
static_assert(sizeof(shader_splat) == 52U && alignof(shader_splat) == 4U);
static_assert(sizeof(shader_view_plane) == 48U && alignof(shader_view_plane) == 16U);
static_assert(sizeof(shader_draft_stroke) == 64U && alignof(shader_draft_stroke) == 16U);
static_assert(sizeof(shader_draft_lines) == 352U && alignof(shader_draft_lines) == 16U);
static_assert(sizeof(shader_section_cut) == 288U && alignof(shader_section_cut) == 16U);
static_assert(sizeof(shader_xray) == 200U && alignof(shader_xray) == 4U);
static_assert(sizeof(shader_glass_layers) == 208U && alignof(shader_glass_layers) == 16U);
static_assert(sizeof(shader_splat_view) == 224U && alignof(shader_splat_view) == 16U);
static_assert(sizeof(shader_material_capture) == 180U && alignof(shader_material_capture) == 4U);
static_assert(sizeof(shader_cavity) == 192U && alignof(shader_cavity) == 4U);
static_assert(sizeof(shader_eye_dome) == 192U && alignof(shader_eye_dome) == 4U);
static_assert(sizeof(shader_occlusion) == 204U && alignof(shader_occlusion) == 4U);
static_assert(sizeof(shader_contact_shadow) == 240U && alignof(shader_contact_shadow) == 16U);
static_assert(sizeof(shader_occluded_ghost) == 208U && alignof(shader_occluded_ghost) == 16U);
static_assert(sizeof(shader_ground_reflection) == 288U && alignof(shader_ground_reflection) == 16U);
static_assert(sizeof(shader_reference_grid) == 320U && alignof(shader_reference_grid) == 16U);
static_assert(sizeof(shader_isoline_band) == 52U && alignof(shader_isoline_band) == 4U);
static_assert(sizeof(shader_surface_angle) == 48U && alignof(shader_surface_angle) == 16U);
static_assert(sizeof(shader_angle_bands) == 20U && alignof(shader_angle_bands) == 4U);
static_assert(sizeof(shader_cool_warm) == 240U && alignof(shader_cool_warm) == 16U);
static_assert(sizeof(shader_reflection_lines) == 240U && alignof(shader_reflection_lines) == 16U);
static_assert(sizeof(shader_ray_tracing) == 16U && sizeof(shader_sun_position) == 16U && sizeof(shader_daylight_ramp) == 12U);
static_assert(sizeof(shader_sun_shadow) == 44U && sizeof(shader_sunlight) == 20U && sizeof(shader_sky_exposure) == 36U);
