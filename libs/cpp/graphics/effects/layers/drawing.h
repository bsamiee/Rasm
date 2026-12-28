#pragma once

#include <simd/vector_types.h>
#include <stddef.h>
#include <stdint.h>

#include "body.h"
#include "graphics/effects/effect.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/response.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "lines.h"
#include "regions.h"
#include "styles.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_layer_most_pictures = 62 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LAYERS]

typedef struct effect_layer {
    effect_layer_body body MEANING("The body, which counts the regions, styles, lines and lamps below");
    const effect_layer_region* _Nullable regions;
    const effect_layer_style* _Nullable styles;
    const effect_layer_line* _Nullable lines;
    const metal_light* _Nullable lamps;
    const field_knot* _Nullable knots MEANING("Knots of the curves of all styles in one list");
    const simd_half4* _Nullable colors MEANING("Colors the regions and lines name by their place, premultiplied and encoded as the layer is");
    uint32_t knot_count;
    uint32_t color_count;
} effect_layer;

typedef enum __attribute__((enum_extensibility(closed))) effect_layer_role : uint32_t {
    effect_layer_role_layer MEANING("The layer, premultiplied. A body needs none, as a plate on empty ground"),
    effect_layer_role_beside MEANING(
        "Picture beside the layer, in red: the distances of a drawn outline, or the heights a relief follows. Where the outline is the layer's own opacity, the plan measures its distances in points"),
    effect_layer_role_levels MEANING("The layer in linear light at every mip level, for a caller that keeps them while the layer stays the same"),
    effect_layer_role_picture MEANING("The finished layer, premultiplied")
} effect_layer_role;

typedef struct effect_layer_drawing {
    effect_layer layer;
    packed_float4 margin MEANING("Points of room the texture holds past the layer for what its styles throw: left, top, right and bottom");
    float pixel PARAMETER(parameter_unit_drawing, 0x1p-10F, 1024.0F, "Points across a pixel of the layer") USUAL(0.25F, 1.0F);
    shading_color_encoding encoding MEANING("Form of the colors of the layer and of the result");
    uint32_t reads PARAMETER(parameter_unit_one, 1U, effect_most_reads, "Most reads of the layer a pixel takes to soften it") USUAL(8U, 64U);
} effect_layer_drawing;

// --- [SHEETS]

typedef struct effect_layer_placed {
    simd_float4 rectangle MEANING("Place on the target, as origin and size in points. The regions of the layer count from that corner");
    const effect_layer* layer MEANING("Several groups can share one");
    float opening MEANING("Points in from the sides to an empty middle, which is left out, as effect_layer_opening gives it. Below 0 to draw all of it") USUAL(-1.0F, 64.0F);
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the group in the result");
    uint32_t picture PARAMETER(parameter_unit_one, 0U, effect_layer_most_pictures, "Picture of the caller that fills the rectangle, counted from 1. 0 for none");
    uint32_t beside PARAMETER(parameter_unit_one, 0U, effect_layer_most_pictures, "Picture of the caller that holds the distances or heights, counted from 1. 0 for none");
} effect_layer_placed;

typedef enum __attribute__((enum_extensibility(open))) effect_layer_sheet_role : uint32_t {
    effect_layer_sheet_role_pictures MEANING("First picture of the caller. The others follow in order"),
    effect_layer_sheet_role_target = effect_layer_most_pictures MEANING("What the groups are drawn into")
} effect_layer_sheet_role;

typedef struct effect_layer_sheet {
    const effect_layer_placed* _Nullable groups MEANING("From the bottom up");
    size_t group_count;
    float pixel PARAMETER(parameter_unit_drawing, 0x1p-10F, 1024.0F, "Points across a pixel of the target") USUAL(0.25F, 1.0F);
    shading_color_encoding encoding MEANING("Form of the colors of the target and of every picture");
    uint32_t cleared PARAMETER(parameter_unit_one, 0U, 1U, "1 to start from a clear target, 0 to draw over what it holds");
    uint32_t reserved;
} effect_layer_sheet;

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Passes that draw one layer over the whole of a texture. They measure its outline and soften it only where the layer reads that")
[[gnu::nothrow]] size_t effect_layer_plan(const effect_layer_drawing* drawing, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

MEANING("Draws that place groups on a target, neighbors with the same pictures in one")
[[gnu::nothrow]] size_t effect_layer_sheet_plan(const effect_layer_sheet* sheet, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
