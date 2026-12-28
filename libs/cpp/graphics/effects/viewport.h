#pragma once

#ifdef __METAL_VERSION__
#include <simd/matrix_types.h>

#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "coverage.h"
#include "graphics/shading/fields/lines.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/visibility.h"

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

typedef struct shader_splat_projection {
    simd_float4 clip;
    simd_float4 axes;
    simd_float4 color;
} shader_splat_projection;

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
    float ridge PARAMETER("1", 0.0F, INFINITY, "Light an edge that stands out gains") USUAL(0.0F, 2.0F);
    float valley PARAMETER("1", 0.0F, INFINITY, "Light a crease loses") USUAL(0.0F, 2.0F);
    int32_t stride PARAMETER("px", 1, 64, "Distance to the neighbors compared");
    float reach PARAMETER("m", 0.000001F, INFINITY, "Difference in depth beyond which a neighbor belongs to another surface");
} shader_cavity;

typedef struct shader_eye_dome {
    metal_depth_view camera;
    float strength PARAMETER("1", 0.0F, INFINITY, "Halvings of the light for each doubling of the distance to a nearer neighbor") USUAL(0.0F, 4.0F);
    int32_t near_radius PARAMETER("px", 1, 128, "Distance to the neighbors that draw fine edges");
    int32_t far_radius PARAMETER("px", 1, 128, "Distance to the neighbors that part large shapes");
    float far_share PARAMETER("1", 0.0F, 1.0F, "Weight of the farther neighbors against the near ones");
} shader_eye_dome;

typedef struct shader_occlusion {
    metal_depth_view camera;
    metal_occlusion_parameters occlusion;
} shader_occlusion;

typedef struct shader_contact_shadow {
    metal_depth_view camera;
    simd_float3 light;
    metal_contact_parameters contact;
    float length PARAMETER("m", 0.000001F, INFINITY, "Reach of the shadow toward the light");
    float normal_bias PARAMETER("m", 0.0F, INFINITY, "Height above its surface a ray starts at");
    uint32_t seed;
} shader_contact_shadow;

typedef struct shader_occluded_ghost {
    metal_depth_view camera;
    simd_float4 tint;
    float bias PARAMETER("1", 0.0F, INFINITY, "Share of its distance a part may lie behind the scene and still count as visible");
    float spacing PARAMETER("px", 1.0F, INFINITY, "Distance between dots");
    float dot_radius PARAMETER("1", 0.0F, 0.70710678F, "Radius of a dot, as a share of the spacing");
    uint32_t outline PARAMETER("px", 1U, 64U, "Width of the outline");
} shader_occluded_ghost;

typedef struct shader_ground_reflection {
    metal_depth_view camera;
    shader_view_plane plane;
    simd_float4 environment;
    float reach PARAMETER("m", 0.00001F, INFINITY, "Farthest thing the ground mirrors");
    float thickness PARAMETER("m", 0.000001F, INFINITY, "Depth given to a surface seen from one side");
    float steps PARAMETER("1", 8.0F, 128.0F, "Cells a ray crosses");
    float reflectance PARAMETER("1", 0.0F, 1.0F, "Share of light mirrored straight on");
    float plane_tolerance PARAMETER("m", 0.00001F, INFINITY, "Distance from the plane at which a surface still belongs to the ground");
    float normal_bias PARAMETER("m", 0.0F, INFINITY, "Height above the ground a ray starts at");
    float roughness PARAMETER("1", 0.0F, 1.0F, "Polish of the ground, 0 for a mirror");
    float edge_fade PARAMETER("1", 0.0F, 0.5F, "Share of the picture over which reflections fade at its edges");
    float normal_alignment PARAMETER("1", 0.0F, 1.0F, "Cosine of the angle to the plane up to which a surface belongs to the ground");
    float distance_fade_start PARAMETER("1", 0.0F, 1.0F, "Share of the reach from which reflections fade, 1 for never");
} shader_ground_reflection;

typedef struct shader_reference_grid {
    metal_depth_view camera;
    shader_view_plane plane;
    simd_float4 minor;
    simd_float4 major;
    simd_float4 horizontal;
    simd_float4 vertical;
    float spacing PARAMETER("m", 0.000001F, INFINITY, "Distance between the finest lines");
    float subdivisions PARAMETER("1", 2.0F, INFINITY, "Lines from one heavy line to the next, and the ratio of the levels a distant grid thins by");
    float minor_width PARAMETER("px", 0.0F, INFINITY, "Width of a line");
    float major_width PARAMETER("px", 0.0F, INFINITY, "Width of a heavy line and of the axes");
    float reach PARAMETER("m", 0.0001F, INFINITY, "Distance at which the grid has faded");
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
    float opacity PARAMETER("1", 0.0F, 1.0F, "Opacity of the map");
    float bands PARAMETER("1", 2.0F, INFINITY, "Colors the range is cut into");
    float period MEANING("Angle after which the measure repeats, infinity for never");
} shader_angle_bands;

typedef struct shader_cool_warm {
    metal_depth_view camera;
    simd_float3 light;
    simd_float3 cool;
    simd_float3 warm;
    float highlight PARAMETER("1", 0.0F, INFINITY, "Light of the highlight") USUAL(0.0F, 1.0F);
    float shininess PARAMETER("1", 1.0F, INFINITY, "Power that narrows it") USUAL(8.0F, 128.0F);
    float material PARAMETER("1", 0.0F, 1.0F, "Share the color of the object keeps");
} shader_cool_warm;

typedef struct shader_reflection_lines {
    metal_depth_view camera;
    simd_float3 axis;
    simd_float3 dark;
    simd_float3 light;
    float cycles PARAMETER("1", 1.0F, INFINITY, "Stripes from the axis to its side") USUAL(4.0F, 32.0F);
    float softness PARAMETER("1", 0.0F, 0.5F, "Share of a stripe over which its edge fades");
    float opacity PARAMETER("1", 0.0F, 1.0F, "Opacity of the stripes");
} shader_reflection_lines;

typedef struct shader_ray_tracing {
    float lift PARAMETER("m", 0.0F, INFINITY, "Height above its surface a ray starts at");
    float reach PARAMETER("m", 0.000001F, INFINITY, "Distance after which nothing hides light");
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
    uint32_t count PARAMETER("1", 1U, shader_sun_most_positions, "Positions of the sun bound");
} shader_sunlight;

typedef struct shader_sky_exposure {
    packed_float3 up;
    float contrast PARAMETER("1", 0.0F, 0.995F, "Brightening of the sky from the horizon to the zenith, over their mean");
    shader_ray_tracing tracing;
    uint32_t rays PARAMETER("1", 1U, shader_ray_most_samples, "Directions traced in one pass");
} shader_sky_exposure;

typedef struct shader_daylight_ramp {
    packed_float2 range MEANING("Values at the first and last color of the ramp");
    uint32_t relative MEANING("1 for the share of the sky that is seen, 0 for a sum of light");
} shader_daylight_ramp;

static_assert(sizeof(shader_line_segment) == 44U && alignof(shader_line_segment) == 4U);
static_assert(sizeof(shader_mesh_vertex) == 32U && alignof(shader_mesh_vertex) == 8U);
static_assert(sizeof(shader_splat) == 52U && alignof(shader_splat) == 4U);
static_assert(sizeof(shader_splat_projection) == 48U && alignof(shader_splat_projection) == 16U);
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
