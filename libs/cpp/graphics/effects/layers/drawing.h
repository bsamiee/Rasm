#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/textures.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/effects/effect.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/surfaces/tile.h"

#include "body.h"
#include "finishes.h"
#include "lines.h"
#include "regions.h"
#include "styles.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

#ifndef __METAL_VERSION__
#pragma clang assume_nonnull begin
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_layer_group_corners = 10, effect_layer_most_pictures = 62 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [GROUPS]

typedef struct effect_layer_canvas {
    packed_float2 size PARAMETER(parameter_unit_drawing, 0x1p-126F, __FLT_MAX__, "Points across and down the target");
    packed_float2 texel PARAMETER(parameter_unit_drawing, 0x1p-10F, 1024.0F, "Points across and down one of its pixels");
    shading_color_encoding encoding MEANING("Form of its colors");
} effect_layer_canvas;

typedef struct effect_layer_group {
    simd_float4 rectangle PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Place of the group on the target, as origin and size in points. Its regions count from that corner");
    float reach PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points drawn around it, for what its styles and lines throw outside");
    float opening PARAMETER(parameter_unit_drawing, -1.0F, INFINITY, "Points in from its sides to the empty middle, which is left out. Below 0 to draw all of it");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the group in the result");
    uint32_t body MEANING("Bytes from the first body to that of the group, whose rows follow it");
    uint32_t colors MEANING("Bytes from the first body to the first of this group's premultiplied half4 colors, 0 for none");
    shading_texture_wrap across MEANING("What its body shows to the left and right of its picture");
    shading_texture_wrap down MEANING("The same above and below it");
    uint32_t color_count MEANING("Colors there");
} effect_layer_group;

static_assert(
    sizeof(effect_layer_canvas) == 20U && alignof(effect_layer_canvas) == 4U && __builtin_offsetof(effect_layer_canvas, texel) == 8U && __builtin_offsetof(effect_layer_canvas, encoding) == 16U);
static_assert(sizeof(effect_layer_group) == 48U && alignof(effect_layer_group) == 16U && __builtin_offsetof(effect_layer_group, color_count) == 44U);

#ifndef __METAL_VERSION__

// --- [LAYERS]

typedef struct effect_layer {
    effect_layer_body body MEANING("The body, which counts the regions, styles, lines and lamps below");
    const effect_layer_region* _Nullable regions;
    const effect_layer_style* _Nullable styles;
    const effect_layer_line* _Nullable lines;
    const shading_light* _Nullable lamps;
    const field_knot* _Nullable knots MEANING("Knots of the curves of all styles in one list");
    const effect_layer_side* _Nullable sides MEANING("Sides of the drawn outlines of all regions in one list");
    const simd_half4* _Nullable colors MEANING("Colors the regions and lines name by their place, premultiplied and encoded as the layer is");
    const shading_surface_tile* _Nullable tile MEANING("Cells of a material that varies, with their lanes behind the record. Null for an even one");
    uint32_t knot_count;
    uint32_t side_count;
    uint32_t color_count;
} effect_layer;

typedef struct effect_layer_reach {
    float read PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points from its own place at which a pixel still reads the layer");
    float thrown PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points past the bounds of the layer its styles draw");
    float opening PARAMETER(
        parameter_unit_drawing, -1.0F, INFINITY, "Points in from its sides to the empty middle, where lines along one plain outline are all it draws. Below 0 where anything can fill it");
} effect_layer_reach;

typedef enum __attribute__((enum_extensibility(closed))) effect_layer_role : uint32_t {
    effect_layer_role_layer MEANING("The layer, premultiplied. A body needs none, as a plate on empty ground"),
    effect_layer_role_beside MEANING("Picture beside the layer, in red: the distances of a drawn outline, or the heights a relief follows. Where the outline is the layer's own opacity, the plan "
                                     "measures its distances in points"),
    effect_layer_role_levels MEANING("The layer in linear light at every mip level, for a caller that keeps them while the layer stays the same"),
    effect_layer_role_picture MEANING("The finished layer, premultiplied")
} effect_layer_role;

typedef struct effect_layer_drawing {
    effect_layer layer;
    const effect_layer_finish* _Nullable finish MEANING("Foil and flakes over the layer, none where it is null. The body it holds is that of the layer");
    packed_float4 margin PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Points of room the texture holds past the layer for what its styles throw: left, top, right and bottom");
    packed_float2 size PARAMETER(parameter_unit_drawing, 0x1p-126F, __FLT_MAX__, "Points across and down the whole texture, each from 1/1024 to 1024 for a pixel") LANES("width", "height");
    shading_color_encoding encoding MEANING("Form of the colors of the layer and of the result");
    uint32_t reads PARAMETER(parameter_unit_one, 1U, effect_most_reads, "Most reads of the layer a pixel takes to soften it") USUAL(8U, 64U);
    shading_texture_wrap across MEANING("What the body shows to the left and right of its picture, which ends where the layer does, or the texture where that ends first. A margin is room for the "
                                        "styles and no part of the picture");
    shading_texture_wrap down MEANING("The same above and below it");
} effect_layer_drawing;

// --- [SHEETS]

typedef struct effect_layer_placed {
    simd_float4 rectangle PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Place on the target, as origin and size in points. The regions of the layer count from that corner");
    const effect_layer* layer MEANING("Several groups can share one");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the group in the result");
    uint32_t picture PARAMETER(parameter_unit_one, 0U, effect_layer_most_pictures, "Picture of the caller that fills the rectangle, counted from 1. 0 for none");
    uint32_t beside PARAMETER(parameter_unit_one, 0U, effect_layer_most_pictures, "Picture of the caller that holds the distances or heights, counted from 1. 0 for none");
    shading_texture_wrap across MEANING("What the body shows to the left and right of its picture, which ends at the sides of the rectangle");
    shading_texture_wrap down MEANING("The same above and below it");
} effect_layer_placed;

typedef enum __attribute__((enum_extensibility(open))) effect_layer_sheet_role : uint32_t {
    effect_layer_sheet_role_pictures MEANING("First picture of the caller. The others follow in order") = 0,
    effect_layer_sheet_role_target MEANING("What the groups are drawn into") = effect_layer_most_pictures
} effect_layer_sheet_role;

typedef struct effect_layer_sheet {
    const effect_layer_placed* _Nullable groups MEANING("From the bottom up");
    size_t group_count;
    packed_float2 size PARAMETER(parameter_unit_drawing, 0x1p-126F, __FLT_MAX__, "Points across and down the whole target, each from 1/1024 to 1024 for a pixel") LANES("width", "height");
    shading_color_encoding encoding MEANING("Form of the colors of the target and of every picture");
    uint32_t cleared PARAMETER(parameter_unit_one, 0U, 1U, "1 to start from a clear target, 0 to draw over what it holds");
} effect_layer_sheet;

static_assert(sizeof(effect_layer_sheet) == 32U && alignof(effect_layer_sheet) == 8U && __builtin_offsetof(effect_layer_sheet, size) == 16U && __builtin_offsetof(effect_layer_sheet, encoding) == 24U);
static_assert(sizeof(effect_layer_drawing) == sizeof(effect_layer) + 48U && alignof(effect_layer_drawing) == 16U && __builtin_offsetof(effect_layer_drawing, size) == sizeof(effect_layer) + 24U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("How far a layer this wide and high reads and draws, and how much of its middle it leaves empty. A rim, a dome and a relief count as bending the view as far as it can bend")
[[gnu::nothrow]] effect_layer_reach
effect_layer_reach_of(const effect_layer* layer, float width, float height);

MEANING("Rows of a layer in one block, as its shaders read them after the record. The record it fills counts them. Returns their bytes, and writes them where the size holds all")
[[gnu::nothrow]] size_t
effect_layer_rows(const effect_layer* layer, effect_layer_body* counted, void* _Nullable rows, size_t size);

[[gnu::nothrow]] MEANING("Whether a pixel of a layer of this extent can visit every place its flakes ask for, both in points and the texel being one pixel. Past that flakes would go missing. "
                         "Where not, the refusal names the control to change, its value and the nearest one that passes. effect_layer_plan refuses the same way") bool
effect_layer_finish_fits(const effect_layer_finish* finish, packed_float2 extent, packed_float2 texel, scheduling_refusal* _Nullable refusal);

MEANING("Passes that draw one layer over the whole of a texture. They measure its outline and soften it only where the layer reads that") [[gnu::nothrow]] size_t effect_layer_plan(
    const effect_layer_drawing* drawing, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

MEANING("Draws that place groups on a target, neighbors with the same pictures in one") [[gnu::nothrow]] size_t effect_layer_sheet_plan(
    const effect_layer_sheet* sheet, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
