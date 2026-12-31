#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/blending.h"

#include "paths.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/color/spaces.h"

#include "paints.h"
#endif

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t {
    vector_ink_limit MEMBER(vector_drawing, ink_limit) = 8U,
    vector_item_limit = 1U << 24U,
    vector_hit_limit = 4096U,
    vector_reach_limit = 1024U
};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [NODES]

typedef enum __attribute__((enum_extensibility(closed))) vector_node_kind : uint32_t { vector_node_kind_shape, vector_node_kind_group, vector_node_kind_instances } vector_node_kind;

typedef struct vector_node {
    packed_float3x2 transform MEANING("Into the space of the node around it, of the drawing at the top");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of the finished node");
    vector_node_kind kind;
    shading_blend_mode blend_mode;
    uint32_t item MEANING("Row of the record of that kind");
    uint32_t count MEANING("Nodes inside it at any depth, which follow it. 0 for a shape");
    uint32_t id MEANING("Name the caller gives, returned by a query and by the identity result, where 0 is empty ground. Random draws stay with it");
} vector_node;

typedef enum __attribute__((enum_extensibility(closed))) vector_paint_space : uint16_t {
    vector_paint_space_path MEANING("Moves with the path and with every copy of it"),
    vector_paint_space_copies MEANING("Stays in the space the copies around it are placed in"),
    vector_paint_space_drawing
} vector_paint_space;

typedef struct vector_shape {
    uint32_t path;
    uint32_t stroke MEANING("Stroke drawn along the path, vector_none to fill it");
    uint32_t paint MEANING("First paint row. On an ink page each consecutive row supplies three more tints with the same geometry and opacity");
    uint32_t overprint MEANING("Inks left as they are where the paint does not mark them, one bit each");
    vector_fill_rule fill_rule;
    vector_paint_space paint_space MEANING("Space the frame of the paint starts from");
} vector_shape;

typedef enum __attribute__((enum_extensibility(closed))) vector_knockout : uint16_t {
    vector_knockout_off MEANING("Each node composites with those below it"),
    vector_knockout_on MEANING("Each node composites with what the group stands on, so a later one replaces an earlier one"),
    vector_knockout_inherited MEANING("As in the group around it")
} vector_knockout;

typedef enum __attribute__((enum_extensibility(closed))) vector_mask_source : uint16_t {
    vector_mask_source_opacity,
    vector_mask_source_luminosity MEANING("Colors as the drawing stores them, as PDF reads a mask"),
    vector_mask_source_luminance MEANING("Colors as linear light, as SVG and CSS read one")
} vector_mask_source;

typedef struct vector_group {
    uint32_t clip MEANING("Path the group shows through, in the space of the group, vector_none for none");
    vector_fill_rule clip_rule;
    vector_knockout knockout;
    uint16_t isolated MEANING("1 where nodes inside blend with each other alone, and not with what the group stands on");
    uint16_t opacity_is_shape MEANING("1 where opacity and mask count as shape, so a half transparent group replaces half of what a knockout group holds");
    vector_mask_source mask_source;
    uint16_t mask_inverted;
    uint32_t mask_count MEANING("Nodes at its start, of any depth, that mask it and are not drawn themselves. 0 for no mask");
    uint32_t first_level;
    uint32_t level_count MEANING("Levels at even steps from 0 to 1 that the value of the mask goes through. 0 keeps the value");
    packed_float4 mask_backdrop MEANING("Straight color in the encoding of the drawing that a mask of colors is read over. Black hides the group where the mask has no artwork, white shows it");
    packed_float3 mask_weights MEANING("Share of red, green and blue in the value read from colors. 0 for those of the source: 0.3, 0.59 and 0.11 for luminosity, the luminance of each primary of the "
                                       "drawing for luminance");
} vector_group;

typedef struct vector_placement {
    packed_float3x2 transform MEANING("Of one copy. All zeros draws nothing");
    packed_float4 tint MEANING("Straight color and opacity multiplied into every paint");
} vector_placement;

typedef struct vector_instances {
    uint32_t first_placement;
    uint32_t placement_count MEANING("Copies in the order they are painted. 0 for one in place");
    packed_float3x2 step MEANING("From one copy to the next, each taken from the one before it");
    uint32_t step_count MEANING("Copies the step makes of every placement, with the first in place. 0 for no step");
    packed_float2 column MEANING("From one repeat of all copies to the next, without end inside the clip around it. 0 for no repeat");
    packed_float2 row MEANING("From one row of repeats to the next");
    float row_shift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a column by which every second row moves, 0.5 for a brick or a half drop");
} vector_instances;

typedef enum __attribute__((enum_extensibility(closed))) vector_process : uint32_t {
    vector_process_none = 0U,
    vector_process_black = 1U,
    vector_process_cmy = 3U,
    vector_process_cmyk = 4U
} vector_process;

// --- [QUERIES]

typedef struct vector_query {
    uint32_t view MEANING("View the points lie in");
    uint32_t point_count MEANING("0 where nothing is asked");
    uint32_t hit_count PARAMETER(parameter_unit_one, 1U, vector_hit_limit, "Rows each point receives, from the topmost node down") USUAL(1U, 16U);
    float reach PARAMETER(parameter_unit_pixel, 0.0F, vector_reach_limit, "Pixels from a node at which it still counts, beside the view as far as its spread. 0 finds only what a point lies on")
        USUAL(0.0F, 16.0F);
} vector_query;

typedef struct vector_hit {
    uint32_t id MEANING("Name of the node");
    uint32_t node MEANING("Row of the node in the drawing");
    uint32_t copy MEANING("Copy of it within one repeat, vector_none past the last hit");
    int32_t cell MEANING("Repeat along a row, and row, it lies in")[2];
    float distance MEANING("Pixels to the edge of what shows of the node, negative inside, and no farther than the reach");
    packed_float2 direction MEANING("Unit direction out of the node, 0 where its edge lies past the reach");
} vector_hit;

static_assert(sizeof(vector_node) == 48U && alignof(vector_node) == 4U);
static_assert(sizeof(vector_shape) == 20U && sizeof(vector_group) == 56U && sizeof(vector_placement) == 40U && sizeof(vector_instances) == 56U);
static_assert(sizeof(vector_query) == 16U && sizeof(vector_hit) == 32U && alignof(vector_hit) == 4U);

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [DRAWING]

typedef struct vector_drawing {
    vector_paths paths MEANING("Outlines the shapes and clips name, which may share them");
    const vector_node* _Nullable COUNTED_BY(node_count) nodes MEANING("From the lowest to the topmost, a group before the nodes in it");
    size_t node_count;
    const vector_shape* _Nullable COUNTED_BY(shape_count) shapes;
    size_t shape_count;
    const vector_group* _Nullable COUNTED_BY(group_count) groups;
    size_t group_count;
    const vector_instances* _Nullable COUNTED_BY(instances_count) instances;
    size_t instances_count;
    const vector_placement* _Nullable COUNTED_BY(placement_count) placements;
    size_t placement_count;
    const vector_stroke* _Nullable COUNTED_BY(stroke_count) strokes;
    size_t stroke_count;
    const float* _Nullable COUNTED_BY(dash_count) dashes;
    size_t dash_count;
    const vector_station* _Nullable COUNTED_BY(station_count) stations;
    size_t station_count;
    const vector_paint* _Nullable COUNTED_BY(paint_count) paints;
    size_t paint_count;
    const vector_stop* _Nullable COUNTED_BY(stop_count) stops;
    size_t stop_count;
    const vector_mesh_point* _Nullable COUNTED_BY(mesh_point_count) mesh_points;
    size_t mesh_point_count;
    const vector_color_site* _Nullable COUNTED_BY(site_count) sites;
    size_t site_count;
    const float* _Nullable COUNTED_BY(level_count) levels MEANING("Curves of masks");
    size_t level_count;
    METAL_OBJECT(MTLTexture) const _Nonnull* _Nullable COUNTED_BY(image_count) images MEANING("Every texture a paint names, in any order");
    size_t image_count;
    shading_color_encoding encoding MEANING("Color space of a page of light");
    uint32_t inks MEANING("0 for light, otherwise up to eight inks. Every three tints take the RGB channels of one paint row, with 0 for bare paper");
    vector_process process MEANING("Process inks come first, followed by spot inks");
} vector_drawing;

typedef struct vector_change {
    packed_float4 bounds MEANING("Least and greatest corners of all that looks different in the drawing. Omit the entire change when either axis is inverted");
    float margin MEANING("Pixels beyond the bounds that lines sized in pixels reach");
    float viewport_margin MEANING("Share of the longer viewport side beyond the bounds");
} vector_change;

// --- [VIEWS]

typedef struct vector_view {
    packed_float3x3 transform MEANING("Drawing to pixels of the page, perspective included, with the origin at the top left");
    packed_float4 background MEANING("Straight color under the drawing, or the opacity of bare paper on a page of inks");
    uint32_t origin MEANING("First pixel of the page to draw")[2];
    uint32_t extent MEANING("Pixels to draw, of any size")[2];
    uint32_t place MEANING("Pixel of the results where the first one goes")[2];
    uint32_t first_node;
    uint32_t node_count MEANING("Nodes to draw, with what is inside them. 0 for all from the first");
    uint32_t regions PARAMETER(parameter_unit_one, 2U, 512U, "Regions a pixel is divided into at most, where several edges cross it") USUAL(2U, 16U);
    float flatness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Pixels an outline may leave its curve by. 0 takes the finest step") USUAL(0x1p-11F, 0x1p-4F);
    float spread PARAMETER(parameter_unit_pixel,
        0.0F,
        32768.0F,
        "Pixels from an edge at which distance ends, which finds edges as far beside the view. A distance needs more than 0, and a stroke answers inside its line alone at 0") USUAL(0.0F, 256.0F);
    float dither PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Amplitude of the noise in a gradient. One step of the format of the result hides its steps");
    uint32_t strokes MEANING("1 to trace the middles of strokes, which the stroke result is read from");
    packed_float2 viewport MEANING("Whole viewport in pixels for relative lengths. Zero uses extent and is preserved when the view is cropped");
} vector_view;

typedef struct vector_viewing {
    const void* drawing MEANING("Block of vector_drawing_write");
    const vector_view* _Nullable COUNTED_BY(view_count) views;
    size_t view_count;
    const void* _Nullable SIZED_BY(counts_size) counts MEANING("Bytes of vector_picture_role_counts from the plan before, null at first. Without the resources that plan made they state the room to count with, so a page "
                                         "that moves is counted once");
    size_t counts_size;
    uint64_t scratch MEANING("Bytes the tiles with the most nodes may take while they composite, in batches where they need more. 0 for 64 megabytes");
    uint32_t blended MEANING("1 to state draws that blend the views over what the color result holds, for a render pass of the caller");
    uint32_t reserved;
    vector_query query;
} vector_viewing;

typedef enum __attribute__((enum_extensibility(closed))) vector_picture_role : uint32_t {
    vector_picture_role_color MEANING("Premultiplied light in the encoding of the drawing"),
    vector_picture_role_inks MEANING("Films of the first four inks"),
    vector_picture_role_later_inks MEANING("Films of the next four"),
    vector_picture_role_coverage MEANING("Share of each pixel the nodes cover, whatever their opacity"),
    vector_picture_role_distance MEANING("Pixels to the nearest edge, negative inside, then the unit direction out of the shape, then coverage"),
    vector_picture_role_multichannel_distance MEANING("Distance in three channels, for a map read larger than it was drawn"),
    vector_picture_role_stroke MEANING("Place in the stroke whose line reaches farthest over the pixel, whatever clips or covers it: distance along its path in units of the stroke, pixels from its "
                                       "middle, negative on the left as the path was drawn, half its width there in pixels, and its heading on the page in radians. All 0 past the spread"),
    vector_picture_role_identity MEANING("Name of the node on top over most of the pixel, 0 for empty ground"),
    vector_picture_role_drawing MEANING("Bytes vector_drawing_write made, in a buffer"),
    vector_picture_role_points MEANING("Points of the query as packed_float2, in pixels of the page"),
    vector_picture_role_hits MEANING("Rows of vector_hit, those of one point together"),
    vector_picture_role_counts MEANING("What the counting passes found. Read it back and ask again with its bytes, until a plan no longer writes it"),
    vector_picture_role_levels MEANING("This role and those after it hold what the views keep between plans. A plan makes each one the request does not hold"),
    vector_picture_role_placed,
    vector_picture_role_strips,
    vector_picture_role_tiles,
    vector_picture_role_arcs,
    vector_picture_role_crowded,
    vector_picture_role_lists,
    vector_picture_role_references,
    vector_picture_role_segments,
    vector_picture_role_middles,
    vector_picture_role_edges,
    vector_picture_role_areas,
    vector_picture_role_trees,
    vector_picture_role_ramps
} vector_picture_role;

static_assert(sizeof(vector_view) == 112U && alignof(vector_view) == 4U && sizeof(vector_change) == 24U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Prepares a drawing as one block of bytes and returns its size. previous is the block of the drawing before, null for an empty one. changed receives what looks different "
                         "from it, once storage holds the block") size_t
vector_drawing_write(const vector_drawing* drawing, const void* _Nullable previous, vector_change* _Nullable changed, void* _Nullable SIZED_BY(size) storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Cuts a view to the pixels that show a change, with its place in the results the whole view was drawn into. The extent is 0 where it shows none of it") vector_view
vector_view_changed(vector_view view, vector_change change);

[[gnu::nothrow]] MEANING("States the passes that draw the views") size_t vector_picture_plan(
    const vector_viewing* viewing, SCHEDULING_OUTPUT);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
