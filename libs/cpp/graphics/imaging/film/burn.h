#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#include "frame.h"

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_film_burn_cells = 128, imaging_film_burn_planes = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(age) imaging_film_burn_lamp {
    packed_float2 center PARAMETER(parameter_unit_micrometer, -1.0e+5F, 1.0e+5F, "Hottest place of the lamp from the middle of the frame");
    float beam PARAMETER(parameter_unit_micrometer, 0x1p-126F, __FLT_MAX__, "Deviation of the lamp's spot on the film") USUAL(500.0F, 1.0e+4F);
    float pace PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Speed of the burn against the clock") USUAL(0.25F, 8.0F);
    float heating PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Heat the lamp gives black film at its hottest place each second, 1 being the heat that opens the base") USUAL(0.05F, 1.0F);
    float cooling PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Share of its heat the film loses to the air each second") USUAL(0.05F, 0.5F);
    float spreading PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+4F, "Distance heat travels through the film in a second") USUAL(100.0F, 600.0F);
    float soaking PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Heat that staying warm for 2.7 times as long makes up for") USUAL(0.02F, 0.12F);
    float absorption PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the heat that follows the picture. At 1 clear film takes none, at 0 clear and black film take alike");
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of the heat from place to place, as film lies against the gate in some places and off it in others")
        USUAL(0.0F, 0.25F);
    float unevenness_size PARAMETER(parameter_unit_micrometer, 0x1p-126F, __FLT_MAX__, "Size of those places") USUAL(10.0F, 1.0e+5F);
} imaging_film_burn_lamp;

typedef struct SUBJECT(age) imaging_film_burn_dyes {
    packed_float3 failing PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Heat at which half of the cyan, magenta and yellow dye is gone");
    packed_float3 residue PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of each dye that no heat takes");
    float crusting PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Deviation of that heat from crust to crust") USUAL(0.0F, 0.5F);
    packed_float3 browning PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of browned gelatin in red, green and blue");
    packed_float2 cooking PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Heat at which gelatin starts to brown, in full at twice that, and heat at which it leaves as smoke and browns no more");
    float browning_rate PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Share of the raw gelatin that browns each second between the two") USUAL(0.1F, 3.0F);
    float streaks PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of the brown in streaks that run toward the hottest place") USUAL(0.0F, 0.6F);
} imaging_film_burn_dyes;

typedef struct SUBJECT(pattern) imaging_film_burn_blisters {
    float boiling PARAMETER(parameter_unit_one, 0.01F, 2.0F, "Heat at which the first blisters rise");
    float bursting PARAMETER(parameter_unit_one, 0.01F, 2.0F, "Heat at which the last wall between two blisters has broken");
    float size PARAMETER(parameter_unit_micrometer, 0x1p-126F, __FLT_MAX__, "Median diameter of the largest blisters") USUAL(30.0F, 400.0F);
    float size_spread PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Deviation of the logarithm of that diameter") USUAL(0.0F, 0.7F);
    float fineness PARAMETER(parameter_unit_one, 0.25F, 1.0F, "Size of each finer generation of blisters against the one before");
    float crowding PARAMETER(parameter_unit_one, 0.1F, 1.0F, "Diameter of a blister against the distance between them");
    float stretch PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Share by which blisters lengthen toward the hottest place as the film melts") USUAL(0.0F, 1.0F);
    float scattering PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of a steep blister wall, which throws light past the lens");
    float thickness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Density of the picture at which its emulsion is thick enough for round blisters. Clearer places crumble into a net") USUAL(0.0F, 1.5F);
    float crumbling PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of that net") USUAL(0.0F, 1.0F);
} imaging_film_burn_blisters;

typedef struct SUBJECT(age) imaging_film_burn_emulsion {
    float loosening PARAMETER(parameter_unit_one, 0.01F, 2.0F, "Heat at which the emulsion comes off the base inside a thin dark line, where blisters crowd and their walls thicken");
    float melting PARAMETER(parameter_unit_one, 0.01F, 2.0F, "Heat at which the emulsion melts and its blisters press against each other");
    float clearing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the melted emulsion that runs off and leaves clear base");
    float charring PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Share of the melted emulsion that chars each second it stays hot") USUAL(0.0F, 3.0F);
    float opacity PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Optical density of the charred emulsion");
    packed_float3 soot PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Color of what blocks the light, as density in red, green and blue for a density of 1");
    float thinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its density the emulsion loses where a blister stretches it");
    float ridge PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of the line around the loose emulsion");
    float scorch PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density the film takes just before it melts");
    float grain PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Density of the grain a softened emulsion shows");
} imaging_film_burn_emulsion;

typedef struct SUBJECT(age) imaging_film_burn_support {
    float softening PARAMETER(parameter_unit_one, 0.01F, 2.0F, "Heat at which the film softens and buckles. It leaves focus there, and has settled back by the heat of the first blisters");
    float swelling PARAMETER(parameter_unit_micrometer, 0.0F, 5000.0F, "Height the softened film swells out of focus") USUAL(0.0F, 500.0F);
    float defocus PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Blur for each um out of focus, the reciprocal of the f-number");
    float buckling PARAMETER(parameter_unit_micrometer, 0.0F, 5000.0F, "Distance the buckled film shifts the picture") USUAL(0.0F, 200.0F);
    float crease PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of the wrinkles that cross softened film");
    float crease_width PARAMETER(parameter_unit_micrometer, 1.0F, 1000.0F, "Width of a wrinkle");
    float shards PARAMETER(parameter_unit_micrometer, 0x1p-126F, __FLT_MAX__, "Size of the pieces the base tears in") USUAL(10.0F, 1.0e+5F);
    float facets PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hole's outline that follows those pieces and not the heat");
    float tearing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Heat past which film beside a hole tears away with it, which sets how far the hole snaps open");
    float retreat PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+5F, "Distance the edge of the hole draws back each second through that film") USUAL(100.0F, 5000.0F);
    float roll PARAMETER(parameter_unit_micrometer, 0.1F, 5000.0F, "Width of the rolled edge around the hole");
    float bead PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of that edge");
    float lip PARAMETER(parameter_unit_micrometer, 0.1F, 5000.0F, "Reach of the thin film that hangs inside the hole");
} imaging_film_burn_support;

typedef struct imaging_film_burn {
    imaging_film_burn_lamp lamp MEANING("Heat from the projector and its spread across the film");
    imaging_film_burn_dyes dyes MEANING("Loss of color and darkening as the dyes heat up");
    imaging_film_burn_blisters blisters MEANING("Growth and rupture of bubbles in the emulsion");
    imaging_film_burn_emulsion emulsion MEANING("Melting, charring and separation from the base");
    imaging_film_burn_support support MEANING("Buckling and tearing of the film base around the hole");
} imaging_film_burn;

typedef struct imaging_film_burn_pass {
    imaging_film_burn burn;
    imaging_film_frame frame;
    int32_t stopped MEANING("Number of the frame that stood still, which the burn travels with once the film runs on");
    uint32_t step MEANING("Number of the step of heat, which turns its samples against those of the step before");
    float duration MEANING("Seconds of the burn that the step takes");
    float crawled MEANING("Micrometers the strip has crept on under the lamp, above 0 toward the next frame");
    uint32_t creeps MEANING("1 where the dyes lie as the frame stood and are read where the film has crept to, 0 where they lie there already");
    uint32_t pictured MEANING("1 where a picture that never was film stands in place of the dyes");
} imaging_film_burn_pass;

static_assert(sizeof(imaging_film_burn_lamp) == 44U && sizeof(imaging_film_burn_dyes) == 56U && sizeof(imaging_film_burn_blisters) == 40U);
static_assert(sizeof(imaging_film_burn_emulsion) == 48U && sizeof(imaging_film_burn_support) == 52U && sizeof(imaging_film_burn) == 240U && alignof(imaging_film_burn) == 4U);
static_assert(sizeof(imaging_film_burn_pass) == 320U && alignof(imaging_film_burn_pass) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Um from a place to the farthest dye that shows there, through a buckle, a blister and film out of focus") static inline float imaging_film_burn_reach(const imaging_film_burn burn) {
    return 2.0F * burn.support.buckling + 0.2F * burn.blisters.size + 0.7F * burn.support.swelling * burn.support.defocus;
}
