#pragma once

#include <simd/vector_types.h>
#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "illumination.h"

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t {
    shader_comparison_most_reach = 8U,
    shader_most_series_samples = 1U << 19U,
    shader_most_stroke_columns = 256U,
    shader_most_terrain_lights = 32U,
    shader_most_convolution_steps = 32U,
    shader_convolution_tile = 256U,
    shader_most_glyph_bands = 255U,
    shader_most_glyph_entries = 1U << 12U,
    shader_glyph_entry_continued = 1U << 31U,
    shader_most_atlas_curves = 1U << 10U,
    shader_most_extrusion_steps = 256U,
    shader_most_tube_breaks = 64U,
    shader_most_bevel_heights = 256U
};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CHARTS]

typedef enum shader_scatter_shape : uint32_t { shader_scatter_shape_disk, shader_scatter_shape_square, shader_scatter_shape_triangle, shader_scatter_shape_diamond } shader_scatter_shape;

typedef struct shader_series_reduction {
    simd_uint2 samples;
    uint32_t columns;
    uint32_t bucket_size;
    float peak;
} shader_series_reduction;

typedef struct shader_series_column {
    simd_float2 endpoints;
    simd_float2 extent;
    float mean_square;
    uint32_t finite_count;
    uint32_t sample_count;
} shader_series_column;

typedef struct shader_series_style {
    simd_float4 line;
    simd_float2 viewport;
    float lowest MEANING("Value at the bottom of the viewport");
    float span MEANING("Values from there to the top");
    float width MEANING("Pixels the line covers");
    float baseline MEANING("Value the fill reaches down or up to");
    float fill_opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of the fill");
    uint32_t columns;
    uint32_t colors;
} shader_series_style;

typedef struct shader_waveform_style {
    simd_float4 played;
    simd_float4 remaining;
    simd_float2 viewport;
    float peak MEANING("Level that reaches the edge of the viewport");
    float playhead PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the width already played");
    float width MEANING("Pixels a bar covers, 0 for a continuous envelope");
    float gap MEANING("Least pixels between two bars");
    float rms_contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity peaks lose beyond the root mean square");
    uint32_t columns;
} shader_waveform_style;

typedef struct shader_plot_region {
    simd_float2 minimum;
    simd_float2 extent;
} shader_plot_region;

typedef struct shader_density_grid {
    simd_float2 origin;
    simd_uint2 cells;
    float cell_size;
    uint32_t hexagonal;
} shader_density_grid;

typedef struct shader_density_style {
    shader_density_grid grid;
    shader_plot_region region;
    float reference MEANING("Points in a cell that reach the end of the ramp");
    float gap MEANING("Share of a cell left between two");
    float sizing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a cell shrinks with its points");
    float roundness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Corner radius over half the cell");
    uint32_t logarithmic;
    uint32_t colors;
} shader_density_style;

typedef struct shader_scatter_mark {
    simd_float2 location;
    float radius;
    shader_scatter_shape shape;
    uint32_t category;
    float opacity;
    float corner;
    uint32_t reserved;
} shader_scatter_mark;

typedef struct shader_scatter_style {
    simd_float4 outline;
    shader_density_grid grid;
    shader_plot_region region;
    simd_float2 viewport;
    float outline_width MEANING("Pixels the outline covers, centered on the edge");
    float crowding MEANING("Opacity a mark divides by for each neighbor in its cell");
} shader_scatter_style;

typedef struct shader_treemap_node {
    simd_float4 color;
    simd_float2 origin;
    simd_float2 size;
    simd_float2 curvature MEANING("Change of the cushion's slope across the viewport");
    simd_float2 slope MEANING("Slope of the cushion at the viewport's origin");
} shader_treemap_node;

typedef struct shader_treemap_style {
    simd_float3 light MEANING("Unit direction toward the light");
    simd_float2 viewport;
    float ambient PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light a side facing away keeps");
} shader_treemap_style;

// --- [RASTERS]

typedef enum shader_comparison_mode : uint32_t { shader_comparison_mode_split, shader_comparison_mode_perceptual, shader_comparison_mode_signed_lightness } shader_comparison_mode;

typedef struct shader_image_comparison {
    metal_packed_float3x2 alignment MEANING("Place in the first picture to place in the second, both from 0 to 1");
    shader_comparison_mode mode;
    uint32_t vertical MEANING("Whether the divider runs down the picture in place of across");
    float divider MEANING("Place of the divider, the first picture before it and the second behind it");
    float tolerance MEANING("Distance in Oklab still shown as equal");
    float gain MEANING("Share of the ramp a unit of distance beyond that covers");
    uint32_t reach PARAMETER(parameter_unit_one, 0U, shader_comparison_most_reach, "Texels around a pixel searched for the match of a shifted edge");
    uint32_t colors;
} shader_image_comparison;

typedef struct shader_heat_cells {
    simd_float4 missing;
    simd_float4 hatch;
    simd_float2 domain;
    float gap;
    float corner_radius;
    float smoothing;
    uint32_t levels;
    float hatch_pitch;
    float hatch_angle;
    float hatch_width;
    float hatch_phase;
    uint32_t colors;
} shader_heat_cells;

typedef struct shader_terrain_light {
    packed_float3 toward;
    float weight;
} shader_terrain_light;

typedef struct shader_hillshade {
    simd_float2 rise MEANING("Exaggerated height over the size of a cell, across and down");
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the shading over the plain ramp");
    float ambient PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light a slope facing away keeps");
    float aspect PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Weight a light keeps on slopes that run across it");
    uint32_t lights PARAMETER(parameter_unit_one, 0U, shader_most_terrain_lights, "Lights bound");
    uint32_t colors;
} shader_hillshade;

typedef struct shader_convolution_field {
    float lowest MEANING("Length at the start of the ramp");
    float span MEANING("Lengths from there to its end");
    uint32_t axes MEANING("Whether a vector and its opposite mean the same");
} shader_convolution_field;

typedef struct shader_line_convolution {
    simd_float2 grain MEANING("Repeats of the noise tile across the output");
    float length MEANING("Pixels followed to each side");
    float drift MEANING("Tiles the noise has moved");
    float contrast;
    float tint PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Change of the color between a dark and a light streak");
    uint32_t steps PARAMETER(parameter_unit_one, 1U, shader_most_convolution_steps, "Steps to each side, and weights bound");
    uint32_t axes MEANING("Whether a vector and its opposite mean the same");
    uint32_t colors;
} shader_line_convolution;

typedef struct shader_spectrogram_column {
    uint32_t column;
    uint32_t decibels;
} shader_spectrogram_column;

typedef struct shader_spectrogram {
    float lowest MEANING("Decibels at the start of the ramp");
    float span MEANING("Decibels from there to its end");
    float first_bin MEANING("Bin at the bottom, its binary logarithm on a logarithmic axis");
    float last_bin MEANING("Bin at the top, its binary logarithm on a logarithmic axis");
    uint32_t head MEANING("Column written next");
    uint32_t populated;
    uint32_t logarithmic;
    uint32_t colors;
} shader_spectrogram;

// --- [GLYPHS]

typedef struct shader_glyph_curve {
    packed_float2 start;
    packed_float2 control;
    packed_float2 end;
    packed_float2 following MEANING("Direction in which the next curve leaves the end of this one");
    uint32_t channels MEANING("Bits of the distance channels this curve belongs to");
} shader_glyph_curve;

typedef struct shader_glyph_instance {
    metal_packed_float4x4 transform MEANING("Space of the glyph to clip space");
    simd_float4 color;
    simd_float4 extent MEANING("Low corner and size of the quad in the space of the glyph");
    simd_float4 picture MEANING("Low corner and size of its bitmap there");
    simd_uint2 texels MEANING("Size of that bitmap, 0 for an outline");
    uint32_t first_texel;
    float phase PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the glyph has appeared");
    float rise MEANING("Pixels still to travel");
    float blur MEANING("Pixels its motion spreads it to each side");
    float grain MEANING("Pixels of a grain of ink, 0 for an even fade");
    uint32_t reserved;
} shader_glyph_instance;

typedef struct shader_glyph_drawing {
    simd_float2 step MEANING("Step of a pixel in clip space along the motion of a reveal");
    float embolden MEANING("Pixels an outline grows on every side");
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the reveal over which a grain appears");
    uint32_t bands PARAMETER(parameter_unit_one, 1U, shader_most_glyph_bands, "Horizontal bands each glyph is cut into");
    uint32_t reserved;
} shader_glyph_drawing;

typedef struct shader_glyph_atlas {
    simd_uint2 tile;
    uint32_t columns;
    float reach MEANING("Texels from an edge at which distance ends");
} shader_glyph_atlas;

typedef struct shader_glyph_placement {
    packed_float2 origin;
    float scale;
} shader_glyph_placement;

typedef struct shader_glyph_tile {
    packed_float4 crop MEANING("Low corner and size of the glyph in its atlas");
    float weight MEANING("Texels the outline grows");
} shader_glyph_tile;

typedef struct shader_glyph_halo {
    float radius MEANING("Texels from the edge at which the glow ends");
    float falloff MEANING("Times the glow halves over that radius");
    float shoulder PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius after which it fades to nothing");
} shader_glyph_halo;

typedef enum shader_glyph_look : uint32_t { shader_glyph_look_solid, shader_glyph_look_neon, shader_glyph_look_ink } shader_glyph_look;

typedef struct shader_glyph_solid {
    simd_float4 face;
    simd_float4 wall;
    simd_float4 outline;
    simd_float4 glow;
    simd_float4 shadow;
    simd_float2 shadow_offset;
    simd_float2 extrusion MEANING("Texels the back of the letter is shifted");
    shader_glyph_tile tile;
    shader_glyph_halo halo;
    shader_illumination room;
    float outline_width;
    float shadow_feather;
    float bevel MEANING("Texels from the edge over which the face rises");
    float height MEANING("Texels it rises, below 0 for a letter cut into its ground, 0 for a flat one without light");
    float refractive_index PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of the face, which sets how much it mirrors") USUAL(1.3F, 1.8F);
    float occlusion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light a wall loses at its foot");
    uint32_t steps PARAMETER(parameter_unit_one, 1U, shader_most_extrusion_steps, "Steps along the extrusion");
    uint32_t profile PARAMETER(parameter_unit_one, 0U, shader_most_bevel_heights, "Heights from 0 to 1 across the bevel, bound behind the lamps. 0 for a round edge, 2 for a straight cut");
} shader_glyph_solid;

typedef struct shader_glyph_neon {
    simd_float4 core;
    simd_float4 gas;
    simd_float4 bloom;
    simd_float4 wall;
    simd_float2 wall_offset MEANING("Texels from the tube to its light on the wall");
    shader_glyph_tile tile;
    shader_glyph_halo bloom_halo;
    shader_glyph_halo wall_halo;
    float radius MEANING("Texels from the middle of the tube to its glass");
    float power;
    float flicker PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that flickers");
    float turns MEANING("Flickers since the start");
    float core_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of the hot core over that of the tube");
    float core_gain;
    float gas_gain;
    float gas_falloff MEANING("Power of the path of a ray through the gas. 1 for clear gas, more for a narrower glow");
    float gas_opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of the lit gas");
    float bloom_gain;
    float bloom_at_break PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Bloom left where the tube is broken");
    float wall_light PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light the wall returns");
    float luminous_opacity MEANING("Opacity a unit of light takes on, as an optical depth");
    uint32_t breaks PARAMETER(parameter_unit_one, 0U, shader_most_tube_breaks, "Breaks bound");
    uint32_t seed;
} shader_glyph_neon;

typedef struct shader_glyph_ink {
    simd_float4 color;
    simd_float2 fiber_stretch;
    shader_glyph_tile tile;
    float fiber_scale;
    float spread MEANING("Texels ink runs along the fibers");
    float stroke_width;
    float bleed_share MEANING("Longest run over the width of the stroke");
    float density PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Ink laid down");
    float paper_height PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Response of the ink to the paper");
    float settled_deposit;
    float paper_grain;
    float center_depletion;
    uint32_t seed;
} shader_glyph_ink;

typedef struct shader_tube_break {
    simd_float2 center MEANING("Share of the tile");
    float radius;
    float reserved;
} shader_tube_break;

// --- [REVEALS]

typedef struct shader_reveal_line {
    float start;
    float end;
    uint32_t first;
    uint32_t last;
} shader_reveal_line;

typedef struct shader_reveal_slot {
    float start;
    float end;
    float rank;
} shader_reveal_slot;

typedef struct shader_glyph_reveal {
    float elapsed;
    float stagger;
    float duration;
    float grain;
    float rise;
    float blur;
    float softness;
    uint32_t vertical;
    uint32_t lines;
} shader_glyph_reveal;

typedef struct shader_group_reveal {
    float phase;
    float blur;
    float grain;
    float softness;
    uint32_t vertical;
} shader_group_reveal;

// --- [GAUGES]

typedef struct shader_radial_gauge {
    simd_float2 start_cap;
    simd_float2 end_cap;
    float progress MEANING("Turns shown, up to 2");
    float start MEANING("Turns from the right to the start");
    float radius;
    float inner_radius MEANING("Radius of the second turn, 0 where none fits");
    float width;
    float track_opacity;
    float glow_radius;
    float glow_opacity;
    float glow_falloff;
    float tick_length;
    float tick_width;
    uint32_t ticks;
    uint32_t colors;
} shader_radial_gauge;

// --- [STROKES]

typedef struct shader_dry_media {
    simd_float4 color;
    simd_float2 page_origin;
    float grain_size;
    float pressure_curve;
    float tilt_response;
    float opacity;
    float coarse_grain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the fine grain over the coarse");
    float softness;
    float grain_ratio MEANING("Fine grains to a coarse one, away from whole numbers so they never line up");
    float tooth_grain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Grain left where a page gives its own height");
    uint32_t seed;
    uint32_t reserved;
} shader_dry_media;

typedef struct shader_dry_substrate {
    simd_float2 origin;
    simd_float2 size;
    float lowest;
    float span;
} shader_dry_substrate;

typedef struct shader_stroke_vertex {
    simd_float2 at;
    float radius;
    float along;
} shader_stroke_vertex;

typedef struct shader_stroke_piece {
    uint32_t track;
    uint32_t vertex_index MEANING("First vertex of the segment, all bits set for the quad that resolves the track");
} shader_stroke_piece;

typedef struct shader_stroke_track {
    simd_float4 color;
    simd_float4 highlight;
    simd_float2 origin;
    simd_float2 size;
    simd_uint2 vertices;
    simd_float2 arrow MEANING("Half the width and half the length of the arrow, 0 for none");
    simd_float2 tilt;
    shader_dry_media medium;
    float progress PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the length drawn");
    float spacing;
    float pulse_length MEANING("Pixels of a pulse, 0 for none");
    float pulse_phase;
    float pulse_feather;
    float arrow_apex;
    float pressure_radius MEANING("Radius drawn at full pressure, 0 for even color");
    uint32_t reserved;
} shader_stroke_track;

typedef struct shader_flow_emission {
    simd_float2 extent;
    simd_float2 lifetime;
    uint32_t seed;
    metal_display_encoding encoding;
} shader_flow_emission;

typedef struct shader_flow_particle {
    simd_float2 position;
    float age;
    float lifetime;
    float radius;
    float gain;
    uint32_t generation;
    uint32_t reserved;
} shader_flow_particle;

typedef struct shader_flow_step {
    float travel;
    float elapsed;
} shader_flow_step;

typedef struct shader_trail_style {
    simd_float2 viewport;
    float radius MEANING("Pixels, 0 for the size of each particle");
    float reference MEANING("Pixels of travel at the end of the ramp");
    float age_falloff;
    float feather MEANING("Pixels over which the edge of a trail fades");
    uint32_t colors;
    uint32_t reserved;
} shader_trail_style;

static_assert(sizeof(shader_series_reduction) == 24U && alignof(shader_series_reduction) == 8U);
static_assert(sizeof(shader_series_column) == 32U && alignof(shader_series_column) == 8U);
static_assert(sizeof(shader_series_style) == 64U && alignof(shader_series_style) == 16U);
static_assert(sizeof(shader_waveform_style) == 64U && alignof(shader_waveform_style) == 16U);
static_assert(sizeof(shader_plot_region) == 16U && alignof(shader_plot_region) == 8U);
static_assert(sizeof(shader_density_grid) == 24U && alignof(shader_density_grid) == 8U);
static_assert(sizeof(shader_density_style) == 64U && alignof(shader_density_style) == 8U);
static_assert(sizeof(shader_scatter_mark) == 32U && alignof(shader_scatter_mark) == 8U);
static_assert(sizeof(shader_scatter_style) == 80U && alignof(shader_scatter_style) == 16U);
static_assert(sizeof(shader_treemap_node) == 48U && alignof(shader_treemap_node) == 16U);
static_assert(sizeof(shader_treemap_style) == 32U && alignof(shader_treemap_style) == 16U);
static_assert(sizeof(shader_image_comparison) == 52U && alignof(shader_image_comparison) == 4U);
static_assert(sizeof(shader_heat_cells) == 80U && alignof(shader_heat_cells) == 16U);
static_assert(sizeof(shader_terrain_light) == 16U && alignof(shader_terrain_light) == 4U);
static_assert(sizeof(shader_hillshade) == 32U && alignof(shader_hillshade) == 8U);
static_assert(sizeof(shader_convolution_field) == 12U && alignof(shader_convolution_field) == 4U);
static_assert(sizeof(shader_line_convolution) == 40U && alignof(shader_line_convolution) == 8U);
static_assert(sizeof(shader_spectrogram_column) == 8U && alignof(shader_spectrogram_column) == 4U);
static_assert(sizeof(shader_spectrogram) == 32U && alignof(shader_spectrogram) == 4U);
static_assert(sizeof(shader_glyph_curve) == 36U && alignof(shader_glyph_curve) == 4U);
static_assert(sizeof(shader_glyph_instance) == 144U && alignof(shader_glyph_instance) == 16U);
static_assert(sizeof(shader_glyph_drawing) == 24U && alignof(shader_glyph_drawing) == 8U);
static_assert(sizeof(shader_glyph_atlas) == 16U && alignof(shader_glyph_atlas) == 8U);
static_assert(sizeof(shader_glyph_placement) == 12U && alignof(shader_glyph_placement) == 4U);
static_assert(sizeof(shader_glyph_tile) == 20U && alignof(shader_glyph_tile) == 4U);
static_assert(sizeof(shader_glyph_halo) == 12U && alignof(shader_glyph_halo) == 4U);
static_assert(sizeof(shader_glyph_solid) == 256U && alignof(shader_glyph_solid) == 16U);
static_assert(sizeof(shader_glyph_neon) == 176U && alignof(shader_glyph_neon) == 16U);
static_assert(sizeof(shader_glyph_ink) == 96U && alignof(shader_glyph_ink) == 16U);
static_assert(sizeof(shader_tube_break) == 16U && alignof(shader_tube_break) == 8U);
static_assert(sizeof(shader_reveal_line) == 16U && alignof(shader_reveal_line) == 4U);
static_assert(sizeof(shader_reveal_slot) == 12U && alignof(shader_reveal_slot) == 4U);
static_assert(sizeof(shader_glyph_reveal) == 36U && alignof(shader_glyph_reveal) == 4U);
static_assert(sizeof(shader_group_reveal) == 20U && alignof(shader_group_reveal) == 4U);
static_assert(sizeof(shader_radial_gauge) == 72U && alignof(shader_radial_gauge) == 8U);
static_assert(sizeof(shader_dry_media) == 64U && alignof(shader_dry_media) == 16U);
static_assert(sizeof(shader_dry_substrate) == 24U && alignof(shader_dry_substrate) == 8U);
static_assert(sizeof(shader_stroke_vertex) == 16U && alignof(shader_stroke_vertex) == 8U);
static_assert(sizeof(shader_stroke_piece) == 8U && alignof(shader_stroke_piece) == 4U);
static_assert(sizeof(shader_stroke_track) == 176U && alignof(shader_stroke_track) == 16U);
static_assert(sizeof(shader_flow_emission) == 24U && alignof(shader_flow_emission) == 8U);
static_assert(sizeof(shader_flow_particle) == 32U && alignof(shader_flow_particle) == 8U);
static_assert(sizeof(shader_flow_step) == 8U && alignof(shader_flow_step) == 4U);
static_assert(sizeof(shader_trail_style) == 32U && alignof(shader_trail_style) == 8U);
