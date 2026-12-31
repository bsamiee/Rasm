#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/print/inks.h"
#include "graphics/imaging/print/sheet_light.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/paper.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/substances.h" // IWYU pragma: export

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#include "graphics/shading/motion.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_paint_limit : uint32_t {
    imaging_paint_limit_pigments = 12U,
    imaging_paint_limit_planes MEANING("Planes of four pigments") = imaging_paint_limit_pigments / 4U,
    imaging_paint_limit_scales = 14U,
    imaging_paint_limit_levels = 16U,
    imaging_paint_limit_rounds = 6U,
    imaging_paint_limit_lane_steps = 4096U,
    imaging_paint_limit_drawings = 16U,
    imaging_paint_limit_brushes MEANING("Brushes that paint from the picture whose strokes a clip keeps, or a caller hands over") = 16U,
    imaging_paint_limit_media = 8U,
    imaging_paint_limit_reach MEANING("Cells to each side whose strokes can cross a point. A painting starts with a stroke in one cell of four") = 6U,
    imaging_paint_limit_margin MEANING("Cells of strokes outside the sheet") = 2U
} imaging_paint_limit;

typedef enum __attribute__((enum_extensibility(closed))) imaging_paint_column : uint32_t {
    imaging_paint_column_grains = 4U,
    imaging_paint_column_facing,
    imaging_paint_column_edge,
    imaging_paint_column_middle
} imaging_paint_column;

typedef enum __attribute__((enum_extensibility(closed))) imaging_paint_table : uint32_t {
    imaging_paint_table_side = 33U,
    imaging_paint_table_columns = imaging_paint_column_facing,
    imaging_paint_table_rows = imaging_paint_limit_pigments + imaging_paint_limit_planes + 1U,
    imaging_paint_table_flakes = imaging_paint_column_middle - imaging_paint_column_grains
} imaging_paint_table;

typedef enum __attribute__((enum_extensibility(closed))) imaging_paint_constant : uint32_t { imaging_paint_constant_flakes } imaging_paint_constant;

CONSTANT float imaging_paint_water_weight = 1000.0F * shading_standard_gravity;
CONSTANT float imaging_paint_drying_depth MEANING("Depth in meters of the film whose drying time the medium states") = 1.0e-4F;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PAINT]

typedef struct SUBJECT(color) imaging_paint_pigment {
    shading_pigment body;
    float share PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Volume of its grains in a volume of the dry paint") USUAL(0.1F, 0.7F);
    float grain PARAMETER(parameter_unit_micrometer,
        0.01F,
        200.0F,
        "Diameter of its grains. Coarse ones sink and slide into the hollows of the tooth, those under 1 um stay between its fibers or ride with the water to the edge") USUAL(0.05F, 10.0F);
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 1000.0F, 23000.0F, "Weight of its grains") USUAL(1500.0F, 7000.0F);
    float staining PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share the sheet holds at once, which no water lifts again");
    imaging_ink_metal metal MEANING("Flakes among the grains. Cover is measured at one grain diameter of solid pigment. A zero cover leaves the body alone");
} imaging_paint_pigment;

typedef struct SUBJECT(color) imaging_paint_palette {
    imaging_paint_pigment pigments[imaging_paint_limit_pigments];
    uint32_t count COUNTS("pigments");
    float binder PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Refractive index of what holds the grains once dry, near 1 for a chalky paint and 1.5 for oil") USUAL(1.2F, 1.55F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the dry paint") USUAL(0.15F, 0.95F);
    float body PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Pigment in a full layer of paint that covers, 0 for one that lets the sheet show as far as a color asks") USUAL(0.0F, 100.0F);
} imaging_paint_palette;

typedef struct SUBJECT(relief) imaging_paint_sheet {
    packed_float3 color COLOR("Color of the bare sheet, linear Rec.709");
    float pixel SUPPLIED("Side of a pixel on the sheet, meters");
    shading_paper_tooth tooth MEANING("Height of the bare sheet, unless its relief is handed over in meters");
    float grain PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of that tooth on the painting") USUAL(-3.1415927F, 3.1415927F);
    float sizing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its pores the size closes. A sheet with little drinks a wash, lets it bleed past its edge and dries without a rim")
        USUAL(0.6F, 1.0F);
} imaging_paint_sheet;

// --- [WATER]

typedef struct SUBJECT(pattern) imaging_paint_water {
    float viscosity PARAMETER(parameter_unit_pascal_second, 0x1p-126F, __FLT_MAX__, "Viscosity of the wet paint at rest, 0.001 for water and over 1000 for paint that holds a brush mark")
        USUAL(1.0e-3F, 1.0e+4F);
    float drying PARAMETER(parameter_unit_second, 0x1p-126F, __FLT_MAX__, "Time a film 100 um deep takes to dry") USUAL(200.0F, 2000.0F);
    float rim PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Pigment fine enough to travel that a wash gathers where it ends, over what lies in its middle, for a dark edge") USUAL(0.0F, 2.0F);
    float rim_width PARAMETER(parameter_unit_meter, 1.0e-5F, 0.01F, "Width of that edge at half its height. Under two pixels it keeps its amount over two") USUAL(1.0e-4F, 5.0e-4F);
    float spreading PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance colors spread into each other in still water") USUAL(0.0F, 5.0e-3F);
    float straying PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Unevenness of the way water takes, at every size, which breaks fronts and rims") USUAL(0.2F, 0.9F);
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Angle the sheet is tilted by") USUAL(0.0F, 0.6F);
    float fall PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction downhill on the sheet, from the right toward the bottom") USUAL(-3.1415927F, 3.1415927F);
    uint32_t seed SEED("Draw of the ways water takes");
    float running PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the runs in which paint too deep to hang leaves a tilted sheet. 0 for paint that stays within its edge")
        USUAL(0.0F, 0.03F);
    float run_width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of a run below its root") USUAL(1.0e-3F, 5.0e-3F);
    float run_depth PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Depth of a run over that of the film that hangs still") USUAL(1.0F, 4.0F);
} imaging_paint_water;

typedef struct imaging_paint_lanes {
    packed_float2 first MEANING("Meters downhill and across to the first lane, from the corner of the sheet");
    float lane MEANING("Width of a lane, meters");
    float stride MEANING("Meters downhill from row to row");
    float hanging MEANING("Depth of the film that hangs still, meters");
    float farthest MEANING("Longest way a run goes in this time or before it dries, meters");
    float width MEANING("Width of a run below its root, meters, no wider than a lane");
    float leaving MEANING("Share of the paint too deep to hang that leaves the film in this time");
} imaging_paint_lanes;

typedef struct SUBJECT(color) imaging_paint_medium {
    imaging_paint_palette palette;
    imaging_paint_water water MEANING("How the water of its washes runs and dries, or how stiff the paint is");
} imaging_paint_medium;

typedef struct imaging_paint_round {
    float cell MEANING("Side of a cell of the grid, meters");
    float seconds MEANING("Time that passes in one round");
    float kept MEANING("Share of the water that may stay at most, 0 for the round that dries the sheet");
    uint32_t stride MEANING("Cells between two that exchange paint");
    uint32_t scale MEANING("Draw of the ways, one for each scale");
} imaging_paint_round;

// --- [WORK]

typedef struct SUBJECT(form) imaging_paint_wash {
    float mix PARAMETER(parameter_unit_one,
        0.0F,
        1000.0F,
        "Share of each of the palette's pigments in the paint of a drawing, or micrometers of each in a wash with neither drawing nor picture")[imaging_paint_limit_pigments];
    float strength PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Factor on the pigment, 0 for clean water") USUAL(0.0F, 2.0F);
    float water PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of water laid with it. A drawing states its own, up to this") USUAL(3.0e-5F, 1.0e-3F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which that depth varies from place to place") USUAL(0.0F, 0.8F);
    float pooling PARAMETER(parameter_unit_meter, 1.0e-4F, 1.0F, "Distance between the deeper pools") USUAL(5.0e-3F, 0.1F);
    float ending PARAMETER(parameter_unit_one, 0.01F, 16.0F, "Change of pigment between neighbors, as a share of what they hold, at which a wash painted from a picture ends") USUAL(0.1F, 1.0F);
    float bare PARAMETER(parameter_unit_micrometer, 0.0F, 100.0F, "Pigment under which a picture leaves the sheet dry") USUAL(0.0F, 0.1F);
    float stirring PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the loose pigment below that the brush stirs up again");
    float blotting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the water, and of what floats in it, taken away again");
    uint32_t seed SEED("Draw of the pools, and of the ways its water takes");
} imaging_paint_wash;

typedef struct SUBJECT(form) imaging_paint_brush {
    float mix PARAMETER(parameter_unit_one,
        0.0F,
        1000.0F,
        "Share of each of the palette's pigments in the paint of a brush that follows a drawing. A brush that paints a picture mixes its own for each stroke")[imaging_paint_limit_pigments];
    float second PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tuft in a second color, which lies beside the first unmixed. Where a brush paints a picture it is that of a stroke nearby")
        USUAL(0.0F, 0.5F);
    float second_mix PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Share of each of the palette's pigments in that color for a brush that follows a drawing")[imaging_paint_limit_pigments];
    float parting PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between streaks of the two colors") USUAL(1.0e-4F, 2.0e-3F);
    float width PARAMETER(parameter_unit_meter, 1.0e-4F, 0.5F, "Width of the mark under full pressure") USUAL(5.0e-4F, 0.05F);
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of wet paint a full brush lays, 0 for a clean brush that only moves what lies there") USUAL(2.0e-5F, 1.5e-3F);
    float pigment PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Volume of pigment in that wet paint. A palette that does not cover thins it by itself where it paints a picture") USUAL(0.005F, 0.4F);
    float spending PARAMETER(parameter_unit_meter, 1.0e-4F, 100.0F, "Distance over which a full brush empties to a third. A nearly empty one catches the high tooth alone") USUAL(0.02F, 1.0F);
    float bristle PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Distance between bristles") USUAL(1.0e-4F, 1.0e-3F);
    float furrow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the film the bristles plough into ridges") USUAL(0.1F, 0.7F);
    float bead PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Paint pushed up at the sides of the mark, over the film") USUAL(0.0F, 1.5F);
    float lip PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Paint a full brush pushes ahead of it and leaves across the end of the mark, over the film") USUAL(0.0F, 2.0F);
    float streaking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which the load differs from bristle to bristle") USUAL(0.0F, 0.6F);
    float rounding PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "How much lighter its sides press than its middle, 0 for a flat brush held flat, near 1 for a round or worn one. A drying stroke opens there first");
    float lifting PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Pressure at which the last bristle comes down. A light touch below it paints with some of them") USUAL(0.0F, 0.7F);
    packed_float2 pickup LANES("light", "full")
        PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wet paint under it the brush takes up, 0 to 1, under the lightest touch and under full pressure");
    packed_float2 mingling LANES("light", "full")
        PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of what it took up that it lays down again in its mark, 0 to 1, under the lightest touch and under full pressure");
    float carrying PARAMETER(parameter_unit_meter, 1.0e-4F, 10.0F, "Distance over which it keeps what it took up") USUAL(2.0e-3F, 0.1F);
    float stacking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the paint below that the mark covers without mixing, 0 for a wash and 1 for stiff paint");
    float length PARAMETER(parameter_unit_one, 1.0F, 16.0F, "Longest stroke that paints a picture, over the width") USUAL(3.0F, 8.0F);
    float spacing PARAMETER(parameter_unit_one, 0.25F, 8.0F, "Distance between strokes that paint a picture, over the width, and never under a sixth of their length") USUAL(0.6F, 1.5F);
    float tolerance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Difference in color from the picture below which a place is left alone, in Oklab. 0 covers everything") USUAL(0.0F, 0.12F);
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction of the hand where the picture has no form of its own") USUAL(-3.1415927F, 3.1415927F);
    float following PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which strokes turn along the form of the picture");
    float swing PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Largest turn of a stroke from that direction") USUAL(0.0F, 0.6F);
    packed_float3 variation LANES("lightness", "chroma", "hue")
        PARAMETER(parameter_unit_one, 0.0F, 6.2832F, "Largest change of lightness, of chroma as a share and of hue in radians from stroke to stroke");
    uint32_t refill PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Strokes painted before the brush is loaded again") USUAL(1.0F, 8.0F);
    float dirt PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the last stroke's color still in the brush when it starts the next one");
    uint32_t seed SEED("Draw of the hand");
} imaging_paint_brush;

typedef struct SUBJECT(form) imaging_paint_spray {
    float mix PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Share of each of the palette's pigments in the paint")[imaging_paint_limit_pigments];
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Mean depth of wet paint where it points at") USUAL(1.0e-6F, 1.0e-4F);
    float pigment PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Volume of pigment in that wet paint") USUAL(0.05F, 0.4F);
    float mist PARAMETER(parameter_unit_meter, 1.0e-5F, 1.0F, "Distance past the place it points at where half as much lands. It grows with the distance it is held at") USUAL(2.0e-3F, 0.02F);
    float finest PARAMETER(parameter_unit_meter, 1.0e-6F, 0.1F, "Width on the sheet of the finest drops. Every width twice another holds as much paint") USUAL(5.0e-5F, 5.0e-4F);
    float coarsest PARAMETER(parameter_unit_meter, 1.0e-6F, 0.1F, "Width of the coarsest drops") USUAL(3.0e-4F, 5.0e-3F);
    float flatness PARAMETER(parameter_unit_one, 0.001F, 1.0F, "Height of a drop on the sheet over its width") USUAL(0.05F, 0.2F);
    float standoff PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width over which the edge of a stencil fades, which grows with its distance from the sheet. 0 for one that lies on it")
        USUAL(0.0F, 3.0e-3F);
    uint32_t seed SEED("Draw of the drops");
} imaging_paint_spray;

typedef struct SUBJECT(form) imaging_paint_rub {
    float pressure PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of dry pigment the tool can lift at full contact");
    float width PARAMETER(parameter_unit_meter, 1.0e-6F, 1.0F, "Width of the tool across its way") USUAL(0.001F, 0.02F);
    float direction PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction on the page or turn from the drawn stroke");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Farthest the tool carries powder");
    float settling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the powder that travels only from crests into hollows");
    float removal PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of lifted powder that leaves the page");
} imaging_paint_rub;

typedef struct imaging_paint_mist {
    float reach MEANING("Meters past an edge after which half of the paint is left, or over which it fades there");
    float pixel;
} imaging_paint_mist;

typedef enum __attribute__((enum_extensibility(closed))) imaging_paint_step_kind : uint32_t {
    imaging_paint_step_kind_wash MEANING("Water, with or without pigment. Clean water is a drop, stirring and blotting lift paint"),
    imaging_paint_step_kind_brush MEANING("Marks of a loaded brush"),
    imaging_paint_step_kind_glaze MEANING("The dry painting becomes the ground of the layers after it, out of reach of their water"),
    imaging_paint_step_kind_spray MEANING("Drops from a can or a flicked brush, through a stencil where one is drawn"),
    imaging_paint_step_kind_rub MEANING("A finger, stump or eraser moving dry pigment on this layer")
} imaging_paint_step_kind;

typedef struct SUBJECT(form) imaging_paint_step {
    imaging_paint_step_kind kind;
    uint32_t drawing PARAMETER(parameter_unit_one,
        0,
        imaging_paint_limit_drawings,
        "Drawn stroke it follows, counted from 1. 0 follows the picture, or covers the sheet where there is none. A spray without one covers the sheet");
    uint32_t medium PARAMETER(parameter_unit_one,
        0,
        imaging_paint_limit_media,
        "Medium it is painted in, counted from 1. 0 goes on in that of the step before. Paint of another palette lies over the dry painting, out of reach of its water");
    float seconds PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time the paint then runs before the next step. Past the time it takes to dry, it is dry. A glaze is dry already");
    imaging_paint_wash wash ACTIVE_WHEN(kind, imaging_paint_step_kind_wash);
    imaging_paint_brush brush ACTIVE_WHEN(kind, imaging_paint_step_kind_brush);
    imaging_paint_spray spray ACTIVE_WHEN(kind, imaging_paint_step_kind_spray);
    imaging_paint_rub rub ACTIVE_WHEN(kind, imaging_paint_step_kind_rub);
} imaging_paint_step;

typedef enum __attribute__((enum_extensibility(closed))) imaging_paint_map : uint32_t {
    imaging_paint_map_relief MEANING("Height in meters, slope to the right and down, and roughness of the binder"),
    imaging_paint_map_diffuse MEANING("Diffuse linear Rec.709 after the flakes intercept light, and the binder's normal reflectance"),
    imaging_paint_map_facing MEANING("Flake reflectance head on in linear Rec.709 weighted by visible cover, then that cover"),
    imaging_paint_map_edge MEANING("Flake reflectance at grazing incidence weighted by visible cover, then roughness of the flakes"),
    imaging_paint_map_middle MEANING("Flake reflectance halfway between those cosines in the binder weighted by visible cover, then grain diameter in micrometers")
} imaging_paint_map;

typedef enum __attribute__((enum_extensibility(open))) imaging_paint_role : uint32_t {
    imaging_paint_role_shown MEANING("The finished picture, premultiplied linear Rec.709"),
    imaging_paint_role_surface MEANING("Unlit map of the painting selected by the work"),
    imaging_paint_role_painting
    MEANING("The painting after the last step, for a caller who paints on. Planes of floating pigment, of settled pigment, then height, water and wet share, in micrometers, and the roughness "
            "of what is dry below"),
    imaging_paint_role_ground MEANING("What is dry below it, as reflectance seen in air in eight bands on two planes. With flakes in any palette, three more carry facing, edge and middle, with cover "
                                      "then cover times squared roughness and squared diameter"),
    imaging_paint_role_painted_before MEANING("A painting to go on from, with the planes of the medium it was left in. It comes with its ground"),
    imaging_paint_role_ground_before MEANING("Keep the media of the earlier painting to retain the flakes in its ground"),
    imaging_paint_role_picture MEANING("Picture to paint from, premultiplied linear Rec.709"),
    imaging_paint_role_relief MEANING("Height of the bare sheet over the painting in meters, as a formed sheet or a print gives it, or the prepared picture its tooth repeats"),
    imaging_paint_role_labels MEANING("A whole number for each region, stored as an integer. Paint stays inside its own"),
    imaging_paint_role_numbers MEANING("The same for a picture that stores its numbers as fractions"),
    imaging_paint_role_outlines
    MEANING("Red on the near side of an outline and green on its far side, as the outlines kernels write them, and both on a drawn line. A stroke begins and ends there, and a wash stops"),
    imaging_paint_role_form MEANING("Direction of form as a structure tensor, for strokes that turn along another form than that of the picture"),
    imaging_paint_role_air MEANING("Air over the wet sheet, meters per second to the right and down"),
    imaging_paint_role_motion MEANING("Motion that carries the strokes of the frame before, which the stream of the run keeps. Without a stream every frame lays them anew"),
    imaging_paint_role_mixtures MEANING("Films of pigment for each color of the picture, by the palette of a medium"),
    imaging_paint_role_drawings
    MEANING("First of the drawn strokes. Each takes two roles: what it leaves (micrometers of pigment, micrometers of water, load, coverage), then its contact (meters along, "
            "place across from -1 to 1, pressure, heading in radians). A spray points at the coverage of the first, and passes where the second, its stencil, is open in red. After the last of them "
            "come the strokes of each brush that paints from the picture, one role each, a texel for a stroke: "
            "its middle in meters, heading and place in the order of painting, 0 or less for none, then the meters it reaches back and ahead, curvature a meter and load, then the pigment of its "
            "two colors in micrometers")
} imaging_paint_role;

static_assert(sizeof(imaging_paint_pigment) == sizeof(shading_pigment) + sizeof(imaging_ink_metal) + 16U
              && sizeof(imaging_paint_palette) == imaging_paint_limit_pigments * sizeof(imaging_paint_pigment) + 16U && alignof(imaging_paint_palette) == 4U);
static_assert(imaging_paint_limit_pigments == 4U * imaging_paint_limit_planes);
static_assert(sizeof(imaging_paint_sheet) == 24U + sizeof(shading_paper_tooth) && sizeof(imaging_paint_water) == 48U && sizeof(imaging_paint_lanes) == 32U && sizeof(imaging_paint_round) == 20U
              && sizeof(imaging_paint_wash) == 36U + 4U * imaging_paint_limit_pigments && sizeof(imaging_paint_brush) == 124U + 8U * imaging_paint_limit_pigments);
static_assert(sizeof(imaging_paint_medium) == sizeof(imaging_paint_palette) + sizeof(imaging_paint_water)
              && sizeof(imaging_paint_step) == 16U + sizeof(imaging_paint_wash) + sizeof(imaging_paint_brush) + sizeof(imaging_paint_spray) + sizeof(imaging_paint_rub)
              && sizeof(imaging_paint_rub) == 24U && sizeof(imaging_paint_spray) == 32U + 4U * imaging_paint_limit_pigments && sizeof(imaging_paint_mist) == 8U && alignof(imaging_paint_step) == 4U);
static_assert(imaging_paint_role_drawings + 2U * imaging_paint_limit_drawings + imaging_paint_limit_brushes <= 64U);

#ifndef __METAL_VERSION__

typedef struct SUBJECT(form) imaging_paint_work {
    imaging_paint_sheet sheet;
    imaging_sheet_light light MEANING("Lamp over the finished sheet, all ambient for its color alone");
    imaging_paint_map map MEANING("What to hand on where the surface is asked for");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Deepest water still on a painting it goes on from");
    uint32_t before PARAMETER(parameter_unit_one, 0, imaging_paint_limit_media, "Medium that painting was left in, counted from 1. 0 counts as 1");
    float interval SUPPLIED("Seconds since the frame before, for strokes that stay on what moves");
    shading_motion_field motion SUPPLIED("What the picture of motion holds");
    const imaging_paint_medium* _Nullable COUNTED_BY(medium_count) media MEANING("Paints it is made with, the first one for steps that name none");
    uint32_t medium_count;
    const imaging_paint_step* _Nullable COUNTED_BY(step_count) steps MEANING("What is done to the sheet, in order");
    uint32_t step_count;
} imaging_paint_work;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] size_t imaging_paint_plan(const imaging_paint_work* _Nonnull work, SCHEDULING_OUTPUT);

#ifdef __cplusplus
}
#endif
#endif
