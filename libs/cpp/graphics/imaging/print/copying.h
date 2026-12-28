#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "scanning.h"
#include "variation.h"
#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Photocopier {
    float texel_size PARAMETER(parameter_unit_meter, 1.0e-7F, 0.1F, "Width of sheet one pixel shows");
    float blur PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Spread of the lens and the charge on the drum");
    float exposure PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkness of the original from which toner sticks. Low values print dark");
    float contrast PARAMETER(parameter_unit_one, 0.5F, 32.0F, "Steepness of toner against charge");
    float starvation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of charge a wide solid loses to its surroundings, which hollows it out");
    float starvation_reach PARAMETER(parameter_unit_meter, 1.0e-4F, 0.02F, "Distance over which an edge still draws toner") USUAL(1.0e-3F, 4.0e-3F);
    float grain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of charge between toner clumps");
    float grain_size PARAMETER(parameter_unit_meter, 1.0e-5F, 0.001F, "Size of a clump") USUAL(4.0e-5F, 1.5e-4F);
    float stray_spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between stray specks of toner, 0 for none");
    float stray_reach PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance from a dark edge within which toner scatters four times as thick") USUAL(0.0F, 1.0e-3F);
    float scar_spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between scars on the drum, 0 for none");
    float scar_size PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Median diameter of a scar");
    float drum_length PARAMETER(parameter_unit_meter, 0.01F, 1.0F, "Circumference of the drum, after which its scars repeat");
    float supply PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Toner left in the machine, which lowers every charge");
    Film_variation fading MEANING("Bands of an uneven supply");
    float enlargement PARAMETER(parameter_unit_one, 0.25F, 4.0F, "Scale of each copy") USUAL(0.99F, 1.01F);
    float skew PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Turn of the sheet in each copy") USUAL(-0.02F, 0.02F);
    float skew_spread PARAMETER(parameter_unit_radian, 0.0F, 0.1F, "Standard deviation of that turn from one copy to the next, as each is laid on the glass by hand") USUAL(0.0F, 0.01F);
    packed_float2 shift MEANING("Shift of the sheet in each copy, meters");
    float shift_spread PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Standard deviation of that shift from one copy to the next") USUAL(0.0F, 2.0e-3F);
    float open_lid PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkness copied past the edge of the original");
    float lid_reach PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance past the edge over which light from the sheet still brightens an open lid") USUAL(0.0F, 0.02F);
    Scan_debris glass MEANING("Dirt on the glass, which stays in its place through a run of copies");
    metal_seed_parameters seed MEANING("The seed names the machine with its scars and dirt. The draw is one copy, with its own toner, slip and skew");
} Photocopier;

typedef enum __attribute__((enum_extensibility(closed))) Imaging_copy_role : uint32_t {
    imaging_copy_role_original MEANING("Picture on the glass as reflectance with coverage in alpha, linear and premultiplied"),
    imaging_copy_role_charge MEANING("Darkness the drum holds before toner, of the last copy"),
    imaging_copy_role_picture MEANING("The last copy as reflectance, linear")
} Imaging_copy_role;

typedef struct Imaging_copy_run {
    Photocopier machine;
    uint32_t copies PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Copies made one from another. Each advances the draw by one") USUAL(1.0F, 8.0F);
    uint32_t columns MEANING("Pixels of the original, over the whole sheet on the glass");
    uint32_t rows;
} Imaging_copy_run;

static_assert(sizeof(Photocopier) == 152U && alignof(Photocopier) == 4U && sizeof(Imaging_copy_run) == 164U);

// --- [MACHINES]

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
    .stray_reach = 4.0e-4F,
    .scar_spacing = 0.13F,
    .scar_size = 5.0e-4F,
    .drum_length = 0.094F,
    .supply = 1.0F,
    .enlargement = 1.0F,
    .skew_spread = 1.0e-3F,
    .shift_spread = 3.0e-4F,
    .glass = {.color = {0.3F, 0.3F, 0.3F}, .spacing = 0.06F, .size = 1.6e-4F, .drift = 0.05F},
    .seed = {.seed = 1}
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
    .stray_reach = 6.0e-4F,
    .scar_spacing = 0.05F,
    .scar_size = 5.0e-4F,
    .drum_length = 0.094F,
    .supply = 0.94F,
    .fading = {.amount = 0.05F, .width = 0.03F, .length = 0.2F, .angle = 1.5707964F},
    .enlargement = 1.004F,
    .skew = 0.003F,
    .skew_spread = 4.0e-3F,
    .shift = {3.0e-4F, 5.0e-4F},
    .shift_spread = 8.0e-4F,
    .open_lid = 0.8F,
    .lid_reach = 6.0e-3F,
    .glass = {.color = {0.2F, 0.2F, 0.2F}, .spacing = 0.02F, .size = 2.2e-4F, .hair_spacing = 0.12F, .hair_length = 3.0e-3F, .hair_width = 7.0e-5F, .drift = 0.05F},
    .seed = {.seed = 1}
};

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that copy a picture, each copy made from the one before") size_t
    imaging_copy_plan(const Imaging_copy_run* _Nonnull run, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
