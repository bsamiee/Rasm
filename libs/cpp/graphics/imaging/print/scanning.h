#pragma once

#include "graphics/imaging/print/spot_colors.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Scan_debris {
    packed_float3 color MEANING("Color of dust and hair, linear Rec.709");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between specks on the glass, 0 for none");
    float size PARAMETER(parameter_unit_meter, 1.0e-6F, 0.01F, "Median diameter of a speck");
    float hair_spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between hairs and fibers on the glass, 0 for none");
    float hair_length PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Length of a hair");
    float hair_width PARAMETER(parameter_unit_meter, 1.0e-6F, 0.001F, "Width of a hair");
    float drift PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the drifts dust gathers in, 0 for an even spread");
} Scan_debris;

typedef struct Scanned_sheet {
    packed_float3 lid MEANING("Color seen past the edge of the sheet, linear Rec.709");
    float texel_size PARAMETER(parameter_unit_meter, 1.0e-7F, 0.1F, "Width of sheet one pixel shows");
    packed_float2 size MEANING("Width and height of the sheet on the glass, meters");
    float skew PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Turn of the sheet on the glass");
    float spine PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Place of a book's spine from the center of the scan");
    float gutter PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height of the page above the glass at the spine, 0 for a loose sheet");
    float gutter_reach PARAMETER(parameter_unit_meter, 1.0e-3F, 0.2F, "Distance from the spine over which the page comes down");
    float lamp PARAMETER(parameter_unit_meter, 1.0e-3F, 0.1F, "Height above the glass at which the lamp's light has halved");
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the lid over the sheet's edge, which sets the width of the shadow there");
    float shadow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the sheet's edge takes from the lid beside it");
    float focus PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Blur of the lens as a share of the height above the glass");
    float drag PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Standard deviation of the sheet's slip along the lamp's travel");
    float sway PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Standard deviation of its slip to the side");
    float drag_length PARAMETER(parameter_unit_meter, 1.0e-3F, 1.0F, "Travel of the lamp between slips");
    float streaks PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of gain between sensor elements");
    float streak_width PARAMETER(parameter_unit_meter, 1.0e-5F, 0.1F, "Width of a streak");
    float banding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the lamp's light along its travel");
    float split PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Distance between the rows of the three colors, seen when the sheet slips");
    float black PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the scan records as black");
    float white PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Light the scan records as white");
    Film_variation wipes MEANING("Smears a cloth leaves on the glass");
    Scan_debris debris;
    uint32_t seed;
} Scanned_sheet;

typedef struct Photocopier {
    float texel_size PARAMETER(parameter_unit_meter, 1.0e-7F, 0.1F, "Width of sheet one pixel shows");
    float blur PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Spread of the lens and the charge on the drum");
    float exposure PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkness of the original from which toner sticks. Low values print dark");
    float contrast PARAMETER(parameter_unit_one, 0.5F, 32.0F, "Steepness of toner against charge");
    float starvation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of charge a wide solid loses to its surroundings, which hollows it out");
    float starvation_reach PARAMETER(parameter_unit_meter, 1.0e-4F, 0.02F, "Distance over which an edge still draws toner");
    float grain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of charge between toner clumps");
    float grain_size PARAMETER(parameter_unit_meter, 1.0e-5F, 0.001F, "Size of a clump");
    float stray_spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between stray specks of toner, 0 for none");
    float scar_spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between scars on the drum, 0 for none");
    float scar_size PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Median diameter of a scar");
    float drum_length PARAMETER(parameter_unit_meter, 0.01F, 1.0F, "Circumference of the drum, after which its scars repeat");
    float supply PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Toner left in the machine, which lowers every charge");
    Film_variation fading MEANING("Bands of an uneven supply");
    float enlargement PARAMETER(parameter_unit_one, 0.9F, 1.1F, "Scale of each copy");
    float skew PARAMETER(parameter_unit_radian, -0.1F, 0.1F, "Turn of the sheet in each copy");
    packed_float2 shift MEANING("Shift of the sheet in each copy, meters");
    float open_lid PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkness copied past the edge of the original");
    uint32_t seed MEANING("Draw of one generation");
} Photocopier;

static_assert(sizeof(Scan_debris) == 36U && alignof(Scan_debris) == 4U);
static_assert(sizeof(Scanned_sheet) == 148U && __builtin_offsetof(Scanned_sheet, debris) == 108U);
static_assert(sizeof(Photocopier) == 92U && alignof(Photocopier) == 4U);

// --- [SCANS]

PRESET Scanned_sheet scanned_sheet_flatbed = {
    .lid = {0.78F, 0.78F, 0.76F},
    .texel_size = 5.0e-5F,
    .size = {0.21F, 0.297F},
    .skew = 0.006F,
    .gutter_reach = 0.03F,
    .lamp = 0.012F,
    .lift = 2.5e-3F,
    .shadow = 0.7F,
    .drag_length = 0.05F,
    .streaks = 0.006F,
    .streak_width = 0.004F,
    .white = 1.0F,
    .wipes = {.amount = 0.004F, .width = 0.002F, .length = 0.06F, .angle = 0.4F},
    .debris = {.color = {0.22F, 0.2F, 0.18F}, .spacing = 0.026F, .size = 1.2e-4F, .hair_spacing = 0.13F, .hair_length = 2.5e-3F, .hair_width = 6.0e-5F, .drift = 0.04F},
    .seed = 1U
};
PRESET Scanned_sheet scanned_sheet_book = {
    .lid = {0.02F, 0.02F, 0.02F},
    .texel_size = 5.0e-5F,
    .size = {0.21F, 0.297F},
    .skew = -0.008F,
    .spine = -0.105F,
    .gutter = 0.02F,
    .gutter_reach = 0.042F,
    .lamp = 0.009F,
    .lift = 4.0e-3F,
    .shadow = 0.7F,
    .focus = 0.06F,
    .drag_length = 0.05F,
    .streaks = 0.01F,
    .streak_width = 0.004F,
    .white = 0.92F,
    .debris = {.color = {0.22F, 0.2F, 0.18F}, .spacing = 0.02F, .size = 1.4e-4F, .hair_spacing = 0.11F, .hair_length = 2.5e-3F, .hair_width = 6.0e-5F, .drift = 0.04F},
    .seed = 2U
};
PRESET Scanned_sheet scanned_sheet_dragged = {
    .lid = {0.03F, 0.03F, 0.03F},
    .texel_size = 5.0e-5F,
    .size = {0.21F, 0.297F},
    .skew = 0.03F,
    .gutter_reach = 0.03F,
    .lamp = 0.012F,
    .lift = 4.0e-3F,
    .shadow = 0.7F,
    .drag = 0.004F,
    .sway = 0.003F,
    .drag_length = 0.05F,
    .streaks = 0.06F,
    .streak_width = 0.006F,
    .banding = 0.05F,
    .split = 2.0e-4F,
    .black = 0.01F,
    .white = 0.95F,
    .wipes = {.amount = 0.008F, .width = 0.0025F, .length = 0.08F, .angle = 1.2F},
    .debris = {.color = {0.22F, 0.2F, 0.18F}, .spacing = 0.011F, .size = 1.6e-4F, .hair_spacing = 0.058F, .hair_length = 3.0e-3F, .hair_width = 6.0e-5F, .drift = 0.04F},
    .seed = 3U
};

PRESET Photocopier photocopier_office = {
    .texel_size = 5.0e-5F,
    .blur = 7.0e-5F,
    .exposure = 0.4F,
    .contrast = 5.0F,
    .starvation = 0.15F,
    .starvation_reach = 2.5e-3F,
    .grain = 0.03F,
    .grain_size = 7.0e-5F,
    .stray_spacing = 0.0026F,
    .scar_spacing = 0.13F,
    .scar_size = 5.0e-4F,
    .drum_length = 0.094F,
    .supply = 1.0F,
    .enlargement = 1.0F,
    .seed = 1U
};
PRESET Photocopier photocopier_worn = {
    .texel_size = 5.0e-5F,
    .blur = 1.1e-4F,
    .exposure = 0.42F,
    .contrast = 9.0F,
    .starvation = 0.45F,
    .starvation_reach = 2.0e-3F,
    .grain = 0.02F,
    .grain_size = 9.0e-5F,
    .stray_spacing = 0.0011F,
    .scar_spacing = 0.05F,
    .scar_size = 5.0e-4F,
    .drum_length = 0.094F,
    .supply = 0.94F,
    .fading = {.amount = 0.05F, .width = 0.03F, .length = 0.2F, .angle = 1.5707964F},
    .enlargement = 1.004F,
    .skew = 0.003F,
    .shift = {3.0e-4F, 5.0e-4F},
    .open_lid = 0.8F,
    .seed = 1U
};
