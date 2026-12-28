#pragma once

#include "graphics/shading/color/spectra.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/folding.h"
#include "sheet_light.h"
#include "tearing.h"
#include "variation.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

typedef enum Paper_limit { paper_limit_folds = 64U, paper_limit_curls = 8U } Paper_limit;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [STOCK]

typedef struct Paper_stock {
    metal_sampled_spectrum reflectance MEANING("Reflectance of a thick stack of the bare sheet");
    packed_float3 dye MEANING("Optical density of the stock's own dye in red, green and blue light, 0 for the sheet as measured");
    float weight PARAMETER(parameter_unit_kilogram_per_square_meter, 0.001F, 2.0F, "Weight of a square meter of the sheet") USUAL(0.04F, 0.35F);
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 100.0F, 1600.0F, "Weight of a cubic meter of it, which with the weight gives the caliper") USUAL(500.0F, 1200.0F);
    float scattering PARAMETER(parameter_unit_square_meter_per_kilogram, 1.0F, 200.0F, "Light its fibers and fillers turn back, as ISO 9416 measures it") USUAL(20.0F, 80.0F);
    float spread PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Mean distance light travels sideways inside the sheet") USUAL(3.0e-5F, 1.5e-4F);
    float grain PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction the machine laid the fibers in, which rips and cockle follow");
    float tooth PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Standard deviation of the surface's height");
    float tooth_size PARAMETER(parameter_unit_meter, 1.0e-5F, 0.01F, "Distance between fibers, crests or wires");
    float fiber_aspect PARAMETER(parameter_unit_one, 1.0F, 32.0F, "Length of a fiber at the surface over its width");
    float formation PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Standard deviation of the weight from the clumping of fibers, seen against light");
    float formation_size PARAMETER(parameter_unit_meter, 1.0e-4F, 0.1F, "Size of one clump");
    float fleck_spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between dark fibers and shives, 0 for none");
    float fleck_length PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Length of a dark fiber");
    float fleck_depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light a dark fiber takes away");
    float roughness PARAMETER(parameter_unit_one, 0.02F, 1.0F, "Roughness of the bare sheet");
    float relaxation PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Distance from a crease to where the sheet lies flat again") USUAL(0.005F, 0.08F);
    float softness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Roundness of the ridges a crushed sheet keeps, 0 for a stock that creases sharp") USUAL(0.1F, 1.0F);
    float crossing PARAMETER(parameter_unit_meter, 1.0e-5F, 0.1F, "Distance from a crossing of two folds within which both lose more of their print") USUAL(0.002F, 0.006F);
} Paper_stock;

// --- [ROWS]

typedef struct Paper_curl {
    packed_float2 from MEANING("Line the sheet bends at, from the sheet's center, meters. What lies to its left turns up");
    packed_float2 to;
    packed_float2 radius MEANING("Radius of the bend at either end of that line, meters. Two values turn a corner up as a cone");
    float turn PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Angle the sheet turns through, under a quarter turn a lifted corner and a half turn a flap lying back up") USUAL(0.1F, 3.1415927F);
} Paper_curl;

// --- [RELIEF]

typedef struct Paper_waves {
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of the height, or the height of one wrinkle");
    float width PARAMETER(parameter_unit_meter, 1.0e-4F, 1.0F, "Distance between waves");
    float length PARAMETER(parameter_unit_meter, 1.0e-4F, 10.0F, "Length of a wave");
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction the waves run in");
    float sharpness PARAMETER(parameter_unit_one, 0.0F, 64.0F, "0 for swells, larger for narrow wrinkles with flat sheet between them");
} Paper_waves;

typedef struct Paper_flutes {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance between the flutes of a corrugated board, 0 for a plain sheet");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Sink of the liner between two flutes");
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction of the flutes");
} Paper_flutes;

typedef struct Paper_paste {
    float lap_spacing PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Mean distance between pleats, where a wet sheet lapped over itself as it was brushed on, 0 for none") USUAL(0.0F, 0.4F);
    float lap_length PARAMETER(parameter_unit_meter, 1.0e-3F, 2.0F, "Length of the longest pleat") USUAL(0.05F, 0.5F);
    float lap_width PARAMETER(parameter_unit_meter, 1.0e-4F, 0.1F, "Width of the ramp on one side of a pleat. The other side is a cut edge with its shadow") USUAL(0.004F, 0.012F);
    float lap_height PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of that edge, two sheets and the paste between") USUAL(1.5e-4F, 1.0e-3F);
    float ridge_spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between thin ridges that fork and die out, 0 for none") USUAL(0.0F, 0.1F);
    float ridge_length PARAMETER(parameter_unit_meter, 1.0e-3F, 1.0F, "Length of the longest ridge") USUAL(0.01F, 0.08F);
    float ridge_width PARAMETER(parameter_unit_meter, 1.0e-5F, 0.01F, "Width of a ridge") USUAL(4.0e-4F, 8.0e-4F);
    float ridge_height PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Height of a ridge") USUAL(1.0e-4F, 6.0e-4F);
    float bubble_spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between bubbles of air under the sheet, which keep it pale, 0 for none") USUAL(0.0F, 0.02F);
    float bubble_size PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Width of the largest bubble") USUAL(4.0e-4F, 2.5e-3F);
    float soaked PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet whose paste is still wet and clears it, so the wall beneath shows");
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction the brush pulled, which pleats and ridges run along");
} Paper_paste;

typedef struct Paper_plate_mark {
    packed_float2 center MEANING("Middle of the plate from the sheet's center, meters");
    packed_float2 size MEANING("Width and height of the plate, meters. 0 for none");
    float turn PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the plate on the sheet");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Depth to which the plate pressed the damp sheet") USUAL(1.0e-4F, 5.0e-4F);
    float corner PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius the corners of the plate were filed to") USUAL(5.0e-4F, 4.0e-3F);
    float bevel PARAMETER(parameter_unit_meter, 1.0e-5F, 0.02F, "Width of the slope its beveled edge leaves") USUAL(5.0e-4F, 2.5e-3F);
    float flattening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tooth it pressed flat");
} Paper_plate_mark;

typedef struct Paper_rubbing {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance between the tracks of a baren, spoon or bone folder, 0 for none") USUAL(1.0e-3F, 4.0e-3F);
    float swing PARAMETER(parameter_unit_meter, 1.0e-3F, 0.5F, "Radius of the arcs the hand rubbed in") USUAL(0.02F, 0.08F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Depth of a track") USUAL(0.0F, 4.0e-5F);
    float flattening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tooth a track pressed flat, which leaves it glossy");
} Paper_rubbing;

// --- [LOSS]

typedef struct Paper_burn {
    packed_float4 sides MEANING("Depth burned away from the left, top, right and bottom edge, meters");
    packed_float2 center MEANING("Middle of a hole burned through, meters from the sheet's center");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean radius of that hole, 0 for none");
    float wander PARAMETER(parameter_unit_meter, 1.0e-4F, 0.5F, "Distance between tongues of the flame");
    float charring PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Char at the front, as its absorption over the scattering of the sheet") USUAL(0.5F, 4.0F);
    float char_reach PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Distance behind the front over which char falls to a third") USUAL(4.0e-4F, 3.0e-3F);
    float tar PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Tar at the front, in the same measure for blue light") USUAL(1.0F, 4.0F);
    float tar_reach PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Distance over which tar falls to a third") USUAL(8.0e-4F, 5.0e-3F);
    float plateau PARAMETER(parameter_unit_one, 0.0F, 5.0F, "Tar in the even yellow band behind it") USUAL(0.05F, 0.5F);
    float plateau_reach PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from the front to where that band ends in a toothed line") USUAL(0.003F, 0.015F);
    float tooth PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Length of the teeth of that line, which follow the fibers") USUAL(6.0e-4F, 2.0e-3F);
    float flake PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the splits that part the char into flakes, 0 for none") USUAL(0.004F, 0.02F);
    float flake_lift PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height to which the edges of a flake curl") USUAL(0.0F, 1.5e-3F);
} Paper_burn;

typedef struct Paper_age {
    packed_float3 color MEANING("Color white paper takes after one unit of browning, linear Rec.709");
    float yellowing PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning of the whole sheet by its own acid");
    float edge PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning added at the edges, where air and light reach first");
    float edge_reach PARAMETER(parameter_unit_meter, 1.0e-4F, 0.5F, "Distance over which that fades");
    float foxing_spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between brown spots, 0 for none");
    float foxing_size PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Median diameter of a spot");
    float foxing_depth PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Mean browning in the middle of a spot");
    float stain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet once wet");
    float stain_size PARAMETER(parameter_unit_meter, 1.0e-3F, 1.0F, "Size of a wet patch");
    float stain_depth PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning a patch leaves inside");
    float tide PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning of the rim where a patch, a drop or a run dried");
    float tide_width PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Width of a dried rim");
} Paper_age;

typedef struct Paper_punches {
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Radius of a filing hole, 0 for none");
    float spacing PARAMETER(parameter_unit_meter, 1.0e-3F, 0.5F, "Distance between holes down the left edge");
    float inset PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance of the holes from the left edge");
    uint32_t count;
} Paper_punches;

typedef struct Paper_rain {
    float drop_spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between drops, 0 for none") USUAL(0.0F, 0.05F);
    float drop_size PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Width of the largest drop once it soaked in") USUAL(0.002F, 0.012F);
    float run_spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between runs across the fall, 0 for none") USUAL(0.0F, 0.1F);
    float run_width PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Width of a run") USUAL(0.001F, 0.008F);
    float run_length PARAMETER(parameter_unit_meter, 1.0e-3F, 2.0F, "Length of the longest run") USUAL(0.03F, 0.4F);
    float fall PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction in which water ran as the sheet hung, from its right edge toward its foot at a quarter turn");
    float bleeding PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance water carries ink that dissolves") USUAL(0.0F, 0.02F);
    float wet PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Water still in the wetted places, 0 once they dried and left their rims");
    float cockle PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the waves the sheet dried in") USUAL(0.0F, 2.0e-3F);
    float cockle_size PARAMETER(parameter_unit_meter, 1.0e-3F, 1.0F, "Distance between them across the grain") USUAL(0.01F, 0.08F);
} Paper_rain;

// --- [SHEET]

typedef struct Paper_sheet {
    packed_float2 size MEANING("Width and height of the whole sheet, meters");
    uint32_t fold_count MEANING("Rows of Sheet_crease that follow this record in the same buffer, in the order of folding");
    uint32_t curl_count MEANING("Rows of Paper_curl after them");
    uint32_t rip_count MEANING("Rows of Paper_rip after them");
    uint32_t point_count MEANING("Points of the drawn rips after them, two floats each, meters from the sheet's center");
    uint32_t fastener_count MEANING("Rows of Paper_fastener after them");
    metal_seed_parameters seed MEANING("Draw of fibers, spots, drops and torn edges. Folds, rips and fasteners stay where they were made");
    float contact PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light that returns through the sheet from what lies behind it, 1 pasted down or on a pile, 0 hanging free");
    float duplex PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ink printed on the back too, the same print turned over");
    Sheet_crushing crushing;
    Paper_waves swells;
    Paper_waves wrinkles;
    Paper_paste paste;
    Paper_flutes flutes;
    Paper_plate_mark plate_mark;
    Paper_rubbing rubbing;
    Paper_tear tear;
    Paper_burn burn;
    Paper_age age;
    Paper_punches punches;
    Paper_rain rain;
    Sheet_light light;
} Paper_sheet;

typedef struct Imaging_sheet_light {
    Sheet_light light;
    float texel_size PARAMETER(parameter_unit_meter, 1.0e-7F, 0.1F, "Width of sheet one pixel shows");
    float highest PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Height of the tallest flap or fold over the sheet around it, for which shadows are sought. 0 for none");
} Imaging_sheet_light;

typedef enum Sheet_scatter_constant { sheet_scatter_constant_down MEANING("1 to average down the sheet, 0 across it") } Sheet_scatter_constant;

static_assert(sizeof(Paper_stock) == 152U && alignof(Paper_stock) == 4U);
static_assert(sizeof(Paper_curl) == 28U && sizeof(Paper_waves) == 20U && sizeof(Paper_flutes) == 12U && sizeof(Paper_paste) == 48U);
static_assert(sizeof(Paper_plate_mark) == 36U && sizeof(Paper_rubbing) == 16U && sizeof(Paper_burn) == 68U && sizeof(Paper_age) == 56U);
static_assert(sizeof(Paper_punches) == 16U && sizeof(Paper_rain) == 40U && alignof(Paper_sheet) == 4U && sizeof(Paper_sheet) == 468U && sizeof(Imaging_sheet_light) == 36U);

// --- [SHEET_PRESETS]

PRESET Paper_sheet paper_sheet_flat = {
    .size = {0.21F, 0.297F},
    .contact = 1.0F,
    .age = {.color = {0.93F, 0.8F, 0.5F}, .edge_reach = 0.01F, .tide_width = 5.0e-4F},
    .light = {.toward = {-0.5F, -0.6F, 1.0F}, .ambient = 0.55F, .spread = 0.1F}
};

PRESET Paper_sheet paper_sheet_folded = {
    .size = {0.21F, 0.297F},
    .fold_count = 3U,
    .seed = {.seed = 1},
    .contact = 1.0F,
    .swells = {.height = 2.5e-4F, .width = 0.05F, .length = 0.08F, .angle = 0.4F},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.25F, .edge = 0.5F, .edge_reach = 0.008F, .tide_width = 5.0e-4F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Sheet_crease paper_folds_quarter[] = {
    {.from = {-0.5F, 0.0F}, .to = {0.5F, 0.0F}, .angle = 0.22F, .radius = 1.8e-4F, .wear = 0.55F, .band = 7.0e-4F, .crossing = sheet_crossing_turning},
    {.from = {0.0F, -0.5F}, .to = {0.0F, 0.5F}, .angle = -0.2F, .radius = 1.6e-4F, .wear = 0.45F, .band = 6.0e-4F, .crossing = sheet_crossing_turning},
    {.from = {-0.06F, 0.071F}, .to = {0.09F, 0.073F}, .angle = -0.16F, .radius = 1.4e-4F, .taper = 0.03F, .wear = 0.3F, .band = 5.0e-4F, .crossing = sheet_crossing_apart}
};

PRESET Paper_sheet paper_sheet_crumpled = {
    .size = {0.21F, 0.297F},
    .seed = {.seed = 2},
    .contact = 1.0F,
    .crushing = {.size = 0.055F, .ratio = 0.62F, .count = 6U, .slope = 0.085F, .evenness = 0.15F, .patch = 0.1F, .width = 2.0e-4F, .wear = 0.35F, .seed = 5U},
    .swells = {.height = 4.0e-4F, .width = 0.04F, .length = 0.05F},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.1F, .edge_reach = 0.01F, .tide_width = 5.0e-4F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.45F, .spread = 0.05F}
};

PRESET Paper_sheet paper_sheet_torn = {
    .size = {0.19F, 0.26F},
    .rip_count = 1U,
    .point_count = 5U,
    .seed = {.seed = 3},
    .contact = 1.0F,
    .swells = {.height = 3.0e-4F, .width = 0.05F, .length = 0.07F},
    .tear = {.sides = {0.0F, 0.0F, 0.0F, 0.012F}, .wander = 0.06F, .core = 2.0e-3F},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.2F, .edge_reach = 0.01F, .tide_width = 5.0e-4F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Paper_rip paper_rips_corner[] = {{.count = 5U, .action = rip_action_removed, .following = 0.5F, .straying = 4.0e-3F, .core = 2.2e-3F, .lift = 6.0e-4F}};

PRESET packed_float2 paper_points_corner[] = {{0.1F, -0.02F}, {0.07F, -0.045F}, {0.045F, -0.06F}, {0.03F, -0.095F}, {0.012F, -0.135F}};

PRESET Paper_sheet paper_sheet_burned = {
    .size = {0.19F, 0.26F},
    .seed = {.seed = 4},
    .contact = 1.0F,
    .swells = {.height = 5.0e-4F, .width = 0.03F, .length = 0.04F},
    .burn =
        {.sides = {0.022F, 0.0F, 0.0F, 0.03F},
            .wander = 0.045F,
            .charring = 1.6F,
            .char_reach = 1.1e-3F,
            .tar = 2.3F,
            .tar_reach = 2.0e-3F,
            .plateau = 0.17F,
            .plateau_reach = 7.0e-3F,
            .tooth = 1.2e-3F,
            .flake = 0.009F,
            .flake_lift = 6.0e-4F},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.3F, .edge = 0.4F, .edge_reach = 0.01F, .tide_width = 5.0e-4F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Paper_sheet paper_sheet_aged = {
    .size = {0.2F, 0.28F},
    .fold_count = 1U,
    .seed = {.seed = 5},
    .contact = 1.0F,
    .swells = {.height = 3.0e-4F, .width = 0.06F, .length = 0.08F},
    .age =
        {.color = {0.93F, 0.8F, 0.5F},
            .yellowing = 0.9F,
            .edge = 1.6F,
            .edge_reach = 0.012F,
            .foxing_spacing = 0.02F,
            .foxing_size = 9.0e-4F,
            .foxing_depth = 2.0F,
            .stain = 0.18F,
            .stain_size = 0.09F,
            .stain_depth = 0.35F,
            .tide = 1.3F,
            .tide_width = 5.0e-4F},
    .punches = {.spacing = 0.08F},
    .light = {.toward = {-0.6F, -0.6F, 1.0F}, .ambient = 0.6F, .spread = 0.1F}
};

PRESET Sheet_crease paper_folds_half[] = {{.from = {-0.5F, 0.0F}, .to = {0.5F, 0.0F}, .angle = 0.12F, .radius = 2.0e-4F, .wear = 0.4F, .band = 6.0e-4F, .crossing = sheet_crossing_turning}};

PRESET Paper_sheet paper_sheet_pasted = {
    .size = {0.6F, 0.85F},
    .seed = {.seed = 6},
    .contact = 1.0F,
    .swells = {.height = 1.0e-4F, .width = 0.03F, .length = 0.05F},
    .paste =
        {.lap_spacing = 0.22F,
            .lap_length = 0.32F,
            .lap_width = 0.008F,
            .lap_height = 3.5e-4F,
            .ridge_spacing = 0.055F,
            .ridge_length = 0.05F,
            .ridge_width = 6.0e-4F,
            .ridge_height = 2.5e-4F,
            .bubble_spacing = 0.012F,
            .bubble_size = 2.2e-3F,
            .angle = -1.1F},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.2F, .edge_reach = 0.02F, .tide_width = 5.0e-4F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.55F, .spread = 0.08F}
};

PRESET Paper_sheet paper_sheet_corrugated = {
    .size = {0.3F, 0.4F},
    .seed = {.seed = 7},
    .contact = 1.0F,
    .flutes = {.pitch = 7.2e-3F, .depth = 6.0e-5F, .angle = 1.5707964F},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .edge_reach = 0.01F, .tide_width = 5.0e-4F},
    .light = {.toward = {-0.8F, -0.5F, 0.9F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Paper_sheet paper_sheet_rained_on = {
    .size = {0.42F, 0.594F},
    .fold_count = 3U,
    .seed = {.seed = 8},
    .contact = 1.0F,
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.3F, .edge = 0.4F, .edge_reach = 0.012F, .stain = 0.12F, .stain_size = 0.12F, .stain_depth = 0.12F, .tide = 0.5F, .tide_width = 7.0e-4F},
    .rain =
        {.drop_spacing = 0.03F, .drop_size = 9.0e-3F, .run_spacing = 0.06F, .run_width = 4.0e-3F, .run_length = 0.3F, .fall = 1.5707964F, .bleeding = 0.012F, .cockle = 8.0e-4F, .cockle_size = 0.035F},
    .light = {.toward = {-0.8F, -0.5F, 0.8F}, .ambient = 0.5F, .spread = 0.06F}
};

PRESET Paper_sheet paper_sheet_intaglio = {
    .size = {0.28F, 0.38F},
    .seed = {.seed = 9},
    .contact = 1.0F,
    .plate_mark = {.size = {0.18F, 0.24F}, .depth = 2.2e-4F, .corner = 1.8e-3F, .bevel = 1.4e-3F, .flattening = 0.75F},
    .tear = {.sides = {1.5e-3F, 1.5e-3F, 1.5e-3F, 1.5e-3F}, .wander = 0.02F, .core = 8.0e-4F},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.1F, .edge_reach = 0.01F, .tide_width = 5.0e-4F},
    .light = {.toward = {-1.0F, -0.35F, 0.45F}, .ambient = 0.4F, .spread = 0.05F}
};

PRESET Paper_curl paper_curls_dog_ear[] = {{.from = {0.075F, -0.15F}, .to = {0.106F, -0.112F}, .radius = {9.0e-4F, 1.6e-3F}, .turn = 2.7F}};

#ifdef __METAL_VERSION__

// --- [ROWS]

struct Paper_rows {
    const device Paper_sheet* sheet;

    auto folds() const -> const device Sheet_crease* { return reinterpret_cast<const device Sheet_crease*>(sheet + 1); }

    auto curls() const -> const device Paper_curl* { return reinterpret_cast<const device Paper_curl*>(folds() + sheet->fold_count); }

    auto rips() const -> const device Paper_rip* { return reinterpret_cast<const device Paper_rip*>(curls() + sheet->curl_count); }

    auto points() const -> const device packed_float2* { return reinterpret_cast<const device packed_float2*>(rips() + sheet->rip_count); }

    auto fasteners() const -> const device Paper_fastener* { return reinterpret_cast<const device Paper_fastener*>(points() + sheet->point_count); }
};

// --- [LIGHT]

struct Paper_body {
    Band_spectrum absorption;
    Band_spectrum scattering;

    auto stained(const Band_spectrum ratio, const float dose) const -> Paper_body { return {absorption + scattering * ratio * dose, scattering}; }

    auto thinned(const float share) const -> Paper_body { return {absorption * share, scattering * share}; }

    auto reflected(const Band_spectrum ground) const -> Band_spectrum {
        return {kubelka_munk_reflectance(absorption.shorter, scattering.shorter, ground.shorter), kubelka_munk_reflectance(absorption.longer, scattering.longer, ground.longer)};
    }

    auto passed() const -> Band_spectrum {
        return absorption.mapped(scattering, [](const float4 absorbed, const float4 turned) { return kubelka_munk_transmittance(absorbed, turned); });
    }
};

// --- [FORM]

struct Sheet_cut {
    float inside MEANING("Distance into the sheet from its nearest edge, below 0 where it is gone");
    float bare;
    float left MEANING("Share of the sheet's weight left where it split");
    float height;
    float2 slope;
    float front MEANING("Distance behind the front of a burn, infinite without one");
    float along MEANING("Distance along that front");
    float2 heading MEANING("Direction in which that grows");
};

struct Sheet_relief {
    float height;
    float2 slope;

    friend auto operator+(const Sheet_relief a, const Sheet_relief b) -> Sheet_relief { return {a.height + b.height, a.slope + b.slope}; }
};

struct Sheet_water {
    float held;
    float rim;
};

struct Curled_place {
    float2 point MEANING("Place on the sheet laid flat");
    float height;
    float2 slope;
    float2 heading;
    float stretch MEANING("Rate at which that place moves with the pixel along the heading, below 0 on a flap that came back");
    float face MEANING("1 for the front and -1 for the back, 0 past the bend where nothing lies");
};

struct Sheet_form {
    float height;
    float2 slope;
    float inside;
    float2 shift;
    float bare;
    float left;
    float browning;
    float tar;
    float charred;
    float water;
    float face;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STOCK]

template <typename Stock>
static inline auto caliper(const Stock& stock) -> float {
    return stock.weight / stock.density;
}

template <typename Stock>
static inline auto sheet_body(const Stock& stock) -> Paper_body {
    const Band_spectrum stack = Band_spectrum::sampled(stock.reflectance) * Band_spectrum::reflecting(metal::exp10(-float3(stock.dye)));
    const Band_spectrum scattering(stock.scattering * stock.weight);
    return {stack.mapped([](const float4 seen) { return kubelka_munk_ratio(metal::clamp(seen, 0.0F, 1.0F)); }) * scattering, scattering};
}

static inline auto tooth_of(const thread Paper_stock& stock, const float2 point, const float texel, const uint field) -> Dual<2> {
    constexpr uint directions = 3U;
    const float seen = frequency_clamp(texel / stock.tooth_size);
    const auto strand = [&](const uint index, const Dual<2> held) {
        const metal::float2x2 frame = rotation(M_PI_F * float(index) / float(directions) - stock.grain);
        const float2 size(stock.tooth_size * stock.fiber_aspect, stock.tooth_size);
        const float4 noise = gradient_noise<float4>(float2(frame * point / size), branch(field, index));
        return held + Dual<2>(noise.w, metal::transpose(frame) * (noise.xy / size));
    };
    return seen > 0.0F ? fold(Steps<directions>(), Dual<2>(0.0F), strand) * Dual<2>(seen / (noise_deviation * metal::sqrt(float(directions)))) : Dual<2>(0.0F);
}

// --- [WAVES]

static inline auto swell(const float2 point, const float2 size, const float angle, const uint field) -> Dual<2> {
    const metal::float2x2 frame = rotation(-angle);
    const float4 noise = gradient_noise<float4>(float2(frame * point / size), field) / noise_deviation;
    return {noise.w, metal::transpose(frame) * (noise.xy / size)};
}

static inline auto waved(const Paper_waves waves, const float2 point, const uint field) -> Sheet_relief {
    const auto drawn = [&]() -> Sheet_relief {
        const Dual<2> swelling = swell(point, float2(waves.length, waves.width), waves.angle, field);
        const auto wrinkle = [&] {
            const Dual<2> crest = exp(-(swelling * swelling) * Dual<2>(waves.sharpness * waves.sharpness));
            const Dual<2> envelope = saturate(swell(point, float2(waves.length), 0.0F, branch(field, 1U)) - Dual<2>(0.25F));
            return crest * envelope;
        };
        const Dual<2> level = waves.sharpness > 0.0F ? wrinkle() : swelling;
        return {level.value * waves.height, level.slope * waves.height};
    };
    return waves.height > 0.0F ? drawn() : Sheet_relief{0.0F, float2(0.0F)};
}

static inline auto fluted(const Paper_flutes flutes, const float2 point) -> Sheet_relief {
    const float2 across = float2(-metal::sin(flutes.angle), metal::cos(flutes.angle));
    const float rate = safe_div(math_tau, flutes.pitch);
    const float2 turn = bearing(metal::dot(point, across) * rate);
    return {0.5F * flutes.depth * turn.x, -0.5F * flutes.depth * rate * turn.y * across};
}

// --- [PASTE]

template <typename Section>
static inline auto pasted_marks(const float2 point, const float texel, const float spacing, const float length, const float angle, const uint field, const Section section) -> Sheet_relief {
    const Boolean_model law{.size = length, .least = 0.35F, .spacing = spacing};
    const auto painted = [&](const float3 held, const Boolean_element<2> element) {
        const float turn = angle + 0.35F * (2.0F * element.draw.y - 1.0F);
        const metal::float2x2 frame = rotation(-turn);
        const float2 at = frame * (float2(element.local[0].value, element.local[1].value) * element.radius);
        const float bow = 0.12F * (2.0F * element.draw.z - 1.0F) / element.radius;
        const float share = at.x / element.radius;
        const float3 drawn = section(share, at.y - bow * at.x * at.x, element.radius, element.draw);
        return drawn.x > held.x ? float3(drawn.x, metal::transpose(frame) * float2(-2.0F * bow * at.x * drawn.y + drawn.z, drawn.y)) : held;
    };
    const auto merged = [](const float3 held, const float3 drawn, const Boolean_level) { return drawn.x > held.x ? drawn : held; };
    const Surface_location at{float3(point, 0.0F), float3(texel, 0.0F, 0.0F), float3(0.0F, texel, 0.0F)};
    const float3 found = spacing > 0.0F ? boolean_fold<2>(law, at, field, float3(0.0F), painted, merged) : float3(0.0F);
    return {found.x, found.yz};
}

static inline auto pasted(const Paper_paste paste, const float2 point, const float texel, const uint field) -> Sheet_relief {
    const auto lapped = [&](const float share, const float beside, const float, const float4 drawn) {
        const float kept = metal::max(1.0F - share * share, 0.0F);
        const float width = paste.lap_width * (0.35F + 0.65F * drawn.w) * metal::max(share + 1.0F, 0.05F);
        const float side = drawn.x < 0.5F ? 1.0F : -1.0F;
        const float ramp = side * beside / width;
        const float covered = shape_coverage(-side * beside, texel);
        const float raised = paste.lap_height * metal::sqrt(kept);
        return ramp < 1.0F && kept > 0.0F ? float3(covered * raised * (1.0F - metal::max(ramp, 0.0F)), covered * -raised * side / width, 0.0F) : float3(0.0F);
    };
    const auto ridged = [&](const float share, const float beside, const float radius, const float4 drawn) {
        const float width = 0.5F * paste.ridge_width;
        const float lean = 0.32F * (drawn.w < 0.5F ? 1.0F : -1.0F);
        const float branched = share > 0.0F ? beside - lean * share * radius : INFINITY;
        const bool forked = metal::abs(branched) < metal::abs(beside);
        const float offset = forked ? branched : beside;
        const float kept = metal::sqrt(metal::saturate((forked ? 0.8F : 1.0F) - share * share));
        const float level = paste.ridge_height * kept * metal::exp(-offset * offset / (width * width));
        const float rate = -2.0F * offset / (width * width) * level;
        return float3(level, rate, forked ? -lean * rate : 0.0F);
    };
    const Sheet_relief laps = pasted_marks(point, texel, paste.lap_spacing, paste.lap_length, paste.angle, branch(field, 0U), lapped);
    const Sheet_relief ridges = pasted_marks(point, texel, paste.ridge_spacing, paste.ridge_length, paste.angle, branch(field, 1U), ridged);
    return laps + ridges;
}

static inline auto pasted_water(const Paper_paste paste, const float2 point, const float texel, const uint field) -> float {
    const auto soaked = [&] {
        const float wet = share_below(paste.soaked, roughened(point, 0.12F, texel, branch(field, 2U)), texel / 0.12F);
        const Boolean_model air{.size = paste.bubble_size, .least = 0.2F, .falloff = 2.0F, .levels = 2U, .spacing = paste.bubble_spacing};
        return wet * (1.0F - (paste.bubble_spacing > 0.0F ? specks(air, point, texel, branch(field, 3U)) : 0.0F));
    };
    return paste.soaked > 0.0F ? soaked() : 0.0F;
}

// --- [PRESSING]

static inline auto plate_marked(const Paper_plate_mark mark, const float2 point) -> float4 {
    const auto pressed = [&] {
        const metal::float2x2 frame = rotation(-mark.turn);
        const auto place = Dual_vector<2, 2>::variables(frame * (point - float2(mark.center)));
        const Dual<2> distance = rounded_box(0.5F * float2(mark.size), mark.corner)(place[0], place[1]).distance;
        const Dual<2> down = smoothstep(0.0F, 1.0F, -distance / Dual<2>(mark.bevel));
        const float bulge = distance.value > 0.0F ? 0.12F * mark.depth * metal::exp(-distance.value / mark.bevel) : 0.0F;
        const float2 slope = -mark.depth * down.slope - bulge / mark.bevel * distance.slope;
        return float4(bulge - mark.depth * down.value, metal::transpose(frame) * slope, 1.0F - mark.flattening * down.value);
    };
    return mark.size[0] > 0.0F && mark.depth > 0.0F ? pressed() : float4(0.0F, 0.0F, 0.0F, 1.0F);
}

static inline auto rubbed(const Paper_rubbing rubbing, const float2 point, const float texel, const uint field) -> float4 {
    const auto tracked = [&] {
        const float2 at = point / rubbing.swing;
        const int2 home = int2(metal::floor(at));
        const float4 nearest = fold(Steps<9U>(), float4(0.0F, 0.0F, INFINITY, 0.0F), [&](const uint index, const float4 held) {
            const int2 owner = home + int2(int(index % 3U), int(index / 3U)) - 1;
            const float2 offset = at - float2(owner) - unit_draws(owner, field).xy;
            const float squared = metal::length_squared(offset);
            return squared < held.z ? float4(offset, squared, 0.0F) : held;
        });
        const float distance = metal::sqrt(nearest.z) * rubbing.swing;
        const float rate = math_tau / rubbing.pitch;
        const float seen = frequency_clamp(texel / rubbing.pitch);
        const float2 turn = bearing(distance * rate) * seen;
        return float4(-0.5F * rubbing.depth * (1.0F + turn.x), 0.5F * rubbing.depth * rate * turn.y * safe_normalize(nearest.xy), 1.0F - rubbing.flattening * (0.5F + 0.5F * turn.x));
    };
    return rubbing.pitch > 0.0F ? tracked() : float4(0.0F, 0.0F, 0.0F, 1.0F);
}

// --- [WATER]

static inline auto rained(const Paper_rain rain, const float2 point, const float texel, const float tide_width, const uint field) -> Sheet_water {
    const auto joined = [&](const Sheet_water held, const float inside) {
        return Sheet_water{metal::max(held.held, shape_coverage(-inside, metal::max(texel, 0.5F * tide_width))), metal::max(held.rim, inside > -tide_width ? tide_mark(inside, tide_width) : 0.0F)};
    };
    const auto dropped = [&](const Sheet_water held) {
        const float2 at = point / rain.drop_spacing;
        const int2 home = int2(metal::floor(at));
        const float ragged = 0.18F * roughened(point, 0.4F * rain.drop_size, texel, branch(field, 0U));
        return fold(Steps<9U>(), held, [&](const uint index, const Sheet_water found) {
            const int2 owner = home + int2(int(index % 3U), int(index / 3U)) - 1;
            const float4 drawn = unit_draws(owner, branch(field, 1U));
            const float radius = 0.5F * rain.drop_size * metal::mix(0.25F, 1.0F, drawn.z * drawn.z) * (1.0F + ragged);
            return joined(found, radius - metal::distance(at, float2(owner) + drawn.xy) * rain.drop_spacing);
        });
    };
    const auto ran = [&](const Sheet_water held) {
        const float2 at = rotation(-rain.fall) * point;
        const float column = metal::floor(at.y / rain.run_spacing);
        const float period = 1.7F * rain.run_length;
        return fold(Steps<3U>(), held, [&](const uint index, const Sheet_water found) {
            const int owner = int(column) + int(index) - 1;
            const float4 lane = unit_draws(int2(owner, 0), branch(field, 2U));
            const float place = at.x / period + lane.y;
            const float4 drawn = unit_draws(int2(owner, int(metal::floor(place))), branch(field, 3U));
            const float length = rain.run_length * metal::mix(0.3F, 1.0F, drawn.x);
            const float passed = metal::fract(place) * period;
            const float wander = 0.9F * rain.run_width * gradient_noise(float2(at.x / (14.0F * rain.run_width), float(owner)), branch(field, 4U)) / noise_deviation;
            const float middle = (float(owner) + 0.2F + 0.6F * lane.x) * rain.run_spacing + wander;
            const float width = 0.5F * rain.run_width * metal::mix(0.5F, 1.0F, drawn.y) * (0.65F + 0.35F * metal::smoothstep(0.75F, 1.0F, passed / length));
            const float past = metal::max(metal::max(width - passed, passed - length + width), 0.0F);
            const float inside = width - metal::length(float2(at.y - middle, past));
            return drawn.w < 0.75F ? joined(found, inside) : found;
        });
    };
    const Sheet_water drops = rain.drop_spacing > 0.0F ? dropped({0.0F, 0.0F}) : Sheet_water{0.0F, 0.0F};
    return rain.run_spacing > 0.0F ? ran(drops) : drops;
}

// --- [LOSS]

static inline auto edge_depths(const float2 size, const float2 point) -> float4 { return float4(point + 0.5F * size, 0.5F * size - point); }

static inline auto spotted(const Paper_age age, const float2 point, const float texel, const uint field) -> float {
    constexpr float size_spread = 0.75F;
    const float cell = age.foxing_spacing;
    const float2 at = point / cell;
    const int2 home = int2(metal::floor(at));
    return fold(Steps<9U>(), 0.0F, [&](const uint index, const float held) {
        const int2 owner = home + int2(int(index % 3U), int(index / 3U)) - 1;
        const float4 drawn = unit_draws(owner, field);
        const float radius = metal::min(0.5F * age.foxing_size * metal::exp(size_spread * normal_quantile(drawn.z)), 0.5F * cell);
        const float distance = metal::distance(at, float2(owner) + drawn.xy) * cell;
        return held - age.foxing_depth * metal::log(drawn.w) * metal::exp(-2.0F * metal::pow(distance / metal::max(radius, 0.5F * texel), 2.0F));
    });
}

static inline auto browned(const Paper_age age, const float2 point, const float edge, const float strands, const float texel, const uint field) -> float {
    const auto stained = [&] {
        const float level = roughened(point, age.stain_size, texel, branch(field, 1U)) - normal_quantile(1.0F - age.stain);
        return level > 0.0F ? age.stain_depth + age.tide * tide_mark(level * age.stain_size, age.tide_width) : 0.0F;
    };
    return age.yellowing + age.edge * metal::exp(-metal::max(edge, 0.0F) / age.edge_reach * (1.0F + 0.25F * strands))
           + (age.foxing_spacing > 0.0F ? spotted(age, point, texel, branch(field, 0U)) : 0.0F) + (age.stain > 0.0F ? stained() : 0.0F);
}

template <typename Paths>
[[gnu::always_inline]] static inline auto sheet_cut(
    const Paper_rows rows, const Paths paths, const float2 grain, const float2 point, const float fibers, const float strands, const float tooth_size, const float texel, const uint field)
    -> Sheet_cut {
    const device Paper_sheet& sheet = *rows.sheet;
    const float fray = tooth_size * (fibers + strands);
    const float4 sides = edge_depths(float2(sheet.size), point);

    const float4 torn(sheet.tear.sides);
    const auto ragged = [&]() -> Sheet_cut {
        const float4 depths = sides - ragged_depths(torn, point, sheet.tear.wander, texel, branch(field, 0U));
        const float4 cores = ragged_depths(metal::select(float4(0.0F), float4(2.0F * sheet.tear.core), torn > 0.0F), point, 0.3F * sheet.tear.wander, texel, branch(field, 1U));
        const float4 frayed = metal::select(float4(0.0F), float4(fray), torn > 0.0F);
        const float printed = least(depths - cores - frayed);
        const float edge = least(depths - 0.5F * frayed);
        return {
            edge,
            shape_coverage(printed, texel),
            printed < 0.0F ? metal::mix(0.35F, 1.0F, metal::saturate(safe_div(edge, edge - printed, 1.0F))) : 1.0F,
            0.0F,
            float2(0.0F),
            INFINITY,
            0.0F,
            float2(0.0F)
        };
    };
    const Sheet_cut trimmed = metal::any(torn > 0.0F) ? ragged() : Sheet_cut{least(sides), 0.0F, 1.0F, 0.0F, float2(0.0F), INFINITY, 0.0F, float2(0.0F)};

    const float fastened_by = fold(Steps<tearing_limit_fasteners>(sheet.rip_count > 0U ? sheet.fastener_count : 0U), INFINITY, [&](const uint index, const float held) {
        const Paper_fastener fastener = rows.fasteners()[index];
        return metal::min(held, fastener_distance(fastener, point));
    });
    const Sheet_cut ripped_apart = fold(Steps<tearing_limit_rips>(sheet.rip_count), trimmed, [&](const uint index, const Sheet_cut held) -> Sheet_cut {
        const Paper_rip rip = rows.rips()[index];
        const Rip_place place = ripped(rip, index, paths, point, grain, 0.5F * fray, texel, branch(field, 8U + index));
        const float kept = rip.action == rip_action_removed ? metal::max(place.inside, 2.0F * rip.core - fastened_by + fray) : place.inside;
        const float reach = metal::max(4.0F * rip.core, 8.0F * texel);
        const float lifted = place.inside > 0.0F ? place.lift * metal::exp(-place.inside / reach) : 0.0F;
        return {
            metal::min(held.inside, kept),
            metal::max(held.bare, kept > place.inside ? 0.0F : place.bare),
            metal::min(held.left, place.left),
            held.height + lifted,
            held.slope - lifted / reach * place.toward,
            held.front,
            held.along,
            held.heading
        };
    });

    const float gaps = float(metal::max(sheet.punches.count, 1U) - 1U);
    const float row = metal::clamp(metal::rint(point.y / sheet.punches.spacing + 0.5F * gaps), 0.0F, gaps) - 0.5F * gaps;
    const float punched = sheet.punches.radius > 0.0F ? metal::distance(float2(sides.x, point.y), float2(sheet.punches.inset, row * sheet.punches.spacing)) - sheet.punches.radius : INFINITY;

    const float4 fire(sheet.burn.sides);
    const bool holed = sheet.burn.radius > 0.0F;
    const auto burning = [&] {
        const float2 around = point - float2(sheet.burn.center);
        const float wander = sheet.burn.wander;
        const float4 tongues = ragged_depths(fire, point, wander, texel, branch(field, 2U));
        const float4 fronts = metal::select(float4(INFINITY), sides - tongues, fire > 0.0F);
        const float hole = holed ? metal::length(around) - sheet.burn.radius * (1.0F + 0.22F * roughened(point, wander, texel, branch(field, 3U), 1.15F)) : INFINITY;
        const float front = least(fronts);
        const float2 side = front == fronts.x || front == fronts.z ? float2(0.0F, 1.0F) : float2(1.0F, 0.0F);
        const bool round = hole < front;
        const float along = round ? sheet.burn.radius * metal::precise::atan2(around.y, around.x) : metal::dot(point, side);
        return with<&Sheet_cut::inside, &Sheet_cut::front, &Sheet_cut::along, &Sheet_cut::heading>(ripped_apart,
            metal::min3(ripped_apart.inside, punched, metal::min(front, hole) + 0.4F * fray),
            metal::min(front, hole) + 0.4F * fray,
            along,
            round ? safe_normalize(float2(-around.y, around.x)) : side);
    };
    return holed || metal::any(fire > 0.0F) ? burning() : with<&Sheet_cut::inside>(ripped_apart, metal::min(ripped_apart.inside, punched));
}

// --- [CURLS]

template <typename Reached>
[[gnu::always_inline]] static inline auto curled(const Paper_rows rows, const float2 point, const Reached reached) -> Curled_place {
    const auto bent = [&](const uint index, const Curled_place held) -> Curled_place {
        const Paper_curl curl = rows.curls()[index];
        const float2 from(curl.from);
        const float2 span = float2(curl.to) - from;
        const float extent = metal::length(span);
        const float2 along = span / extent;
        const float2 outward(along.y, -along.x);
        const float2 offset = point - from;
        const float past = metal::dot(offset, outward);
        const float radius = metal::max(metal::mix(curl.radius[0], curl.radius[1], metal::saturate(metal::dot(offset, along) / extent)), FLT_EPSILON);
        const float2 end = bearing(curl.turn);
        const float arc = radius * curl.turn;
        const float ratio = past / radius;
        constexpr float steepest = 8.0F;

        const auto flap = [&] {
            const float beyond = (past - radius * end.y) / end.x;
            const float run = arc + beyond;
            return Curled_place{
                point + (run - past) * outward, radius * (1.0F - end.x) + beyond * end.y, metal::clamp(end.y / end.x, -steepest, steepest) * outward, outward, 1.0F / end.x, metal::sign(end.x)
            };
        };
        const auto rolled = [&](const float side) {
            const float rise = metal::sqrt(metal::max(1.0F - ratio * ratio, 0.0F));
            const float run = side > 0.0F ? radius * metal::asin(ratio) : radius * (M_PI_F - metal::asin(ratio));
            const float steep = metal::min(ratio / metal::max(rise, FLT_EPSILON), steepest);
            return Curled_place{point + (run - past) * outward, radius * (1.0F - side * rise), side * steep * outward, outward, side / metal::max(rise, 1.0F / steepest), side};
        };
        const bool returns = curl.turn > M_PI_2_F;
        const float turned = radius * (returns ? 1.0F : end.y);
        const bool over = returns && past <= radius;
        const Curled_place upper = over ? past > radius * end.y ? rolled(-1.0F) : flap() : held;
        const Curled_place lower = past <= 0.0F ? held : past <= turned ? rolled(1.0F) : returns ? with<&Curled_place::face>(held, 0.0F) : flap();
        return over && reached(upper.point) ? upper : lower;
    };
    return fold(Steps<paper_limit_curls>(rows.sheet->curl_count), Curled_place{point, 0.0F, float2(0.0F), float2(1.0F, 0.0F), 1.0F, 1.0F}, bent);
}

// --- [FORM]

template <typename Paths>
[[gnu::always_inline]] static inline auto sheet_form(const Paper_rows rows, const Paths paths, const thread Paper_stock& stock, const float2 pixel, const float texel) -> Sheet_form {
    const device Paper_sheet& sheet = *rows.sheet;
    const uint field = seeded(sheet.seed);
    const float tooth_size = stock.tooth_size;
    const float2 grain = bearing(stock.grain);
    const auto fibers_at = [&](const float2 point) { return gradient_noise(point / tooth_size, branch(field, 0U)) / noise_deviation * frequency_clamp(texel / tooth_size); };
    const auto strands_at = [&](const float2 point) { return roughened(point, 12.0F * tooth_size, texel, branch(field, 1U)); };
    const auto cut_at = [&](const float2 point) { return sheet_cut(rows, paths, grain, point, fibers_at(point), strands_at(point), tooth_size, texel, branch(field, 2U)); };

    const Curled_place place = curled(rows, pixel, [&](const float2 point) { return cut_at(point).inside > 0.0F; });
    const float2 point = place.point;
    const float fibers = fibers_at(point);
    const float strands = strands_at(point);
    const float torn_strands = fibers + strands;
    const Sheet_cut cut = cut_at(point);

    const Sheet_stiffness stiffness{caliper(stock), stock.relaxation, stock.softness, stock.crossing};
    const Creased_sheet folded = fold(Steps<paper_limit_folds>(sheet.fold_count),
        Creased_sheet::laid(Dual<2>(point.x, float2(1.0F, 0.0F)), Dual<2>(point.y, float2(0.0F, 1.0F))),
        [&](const uint index, const thread Creased_sheet& held) __attribute__((always_inline)) { return creased(held, rows.folds()[index], stiffness); });
    const Creased_sheet crushed_sheet = crushed(folded, sheet.crushing, stiffness);
    const float crossed = metal::saturate(crushed_sheet.crossing);
    const float broken = 1.0F - metal::powr(1.0F - metal::saturate(crushed_sheet.strain), 1.0F + 3.5F * crossed);
    const float worn = broken > 0.0F ? share_below(broken, -torn_strands * M_SQRT1_2_F, texel / tooth_size) : 0.0F;
    const float hole = crossed > 0.0F ? (0.85F - crossed * crushed_sheet.strain) * stock.crossing + tooth_size * torn_strands : INFINITY;

    const float4 plate = plate_marked(sheet.plate_mark, point);
    const float4 rubbing = rubbed(sheet.rubbing, point, texel, branch(field, 3U));
    const Sheet_water rain = rained(sheet.rain, point, texel, sheet.age.tide_width, branch(field, 4U));
    const Paper_waves dried{sheet.rain.cockle, sheet.rain.cockle_size, 2.5F * sheet.rain.cockle_size, stock.grain, 0.0F};
    const float soaked = pasted_water(sheet.paste, point, texel, branch(field, 5U));

    const Paper_burn burn = sheet.burn;
    const bool burns = metal::isfinite(cut.front);
    const auto charred = [&] {
        const float behind = metal::max(cut.front, 0.0F);
        const float fallen = burn.charring * metal::exp(-behind / burn.char_reach * (1.0F + 0.3F * strands));
        const auto toothed = [&] {
            const float2 along(metal::dot(point, grain), wedge(grain, point));
            const float line = burn.plateau_reach + burn.tooth * gradient_noise(along / float2(metal::max(burn.tooth, tooth_size), 2.0F * tooth_size), branch(field, 6U)) / noise_deviation;
            return burn.plateau * (shape_coverage(behind - line, metal::max(texel, tooth_size)) + 1.2F * tide_mark(behind - line, tooth_size));
        };
        return float2(fallen, burn.tar * metal::exp(-behind / burn.tar_reach) + (burn.plateau > 0.0F ? toothed() : 0.0F));
    };
    const float2 fire = burns ? charred() : float2(0.0F);
    const auto flaked = [&] {
        const float turn = cut.along / burn.flake + 0.35F * gradient_noise(float2(cut.along / burn.flake, 0.5F), branch(field, 7U)) / noise_deviation;
        const float split = metal::fract(turn) - 0.5F;
        const float deep = metal::exp(-metal::max(cut.front, 0.0F) / (2.0F * burn.char_reach));
        return float3(4.0F * split * split * deep, 8.0F * split / burn.flake * deep, (0.5F - metal::abs(split)) * burn.flake - 0.12F * burn.flake * deep * deep);
    };
    const float3 flake = burns && burn.flake > 0.0F ? flaked() : float3(0.0F, 0.0F, INFINITY);

    const Sheet_relief relief = Sheet_relief{crushed_sheet.height.value, crushed_sheet.height.slope} + waved(sheet.swells, point, branch(field, 8U)) + waved(sheet.wrinkles, point, branch(field, 9U))
                                + waved(dried, point, branch(field, 10U)) + pasted(sheet.paste, point, texel, branch(field, 11U)) + fluted(sheet.flutes, point) + Sheet_relief{plate.x, plate.yz}
                                + Sheet_relief{rubbing.x, rubbing.yz} + Sheet_relief{cut.height + burn.flake_lift * flake.x, cut.slope + burn.flake_lift * flake.y * cut.heading};
    const float2 turned = place.face * (relief.slope + (place.stretch - 1.0F) * metal::dot(relief.slope, place.heading) * place.heading);
    return {
        place.height + place.face * relief.height,
        place.slope + turned,
        place.face == 0.0F ? -texel : metal::min3(cut.inside, hole, flake.z),
        point + crushed_sheet.drawn - pixel,
        metal::max(worn, cut.bare),
        cut.left * metal::mix(1.0F, 0.6F, worn),
        browned(sheet.age, point, least(edge_depths(float2(sheet.size), point)), strands, texel, branch(field, 12U)) + sheet.age.tide * rain.rim,
        fire.y,
        fire.x,
        metal::max(rain.held * sheet.rain.wet, soaked),
        place.face < 0.0F ? -1.0F : 1.0F
    };
}

#endif
