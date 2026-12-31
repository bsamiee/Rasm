#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/textures.h"

#include "restoration.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { imaging_repair_most_donors = 2U, imaging_repair_most_radius = 4U };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ROLES]

typedef enum __attribute__((enum_extensibility(closed))) imaging_repair_role : uint32_t {
    imaging_repair_role_picture MEANING("Picture with holes, in linear light"),
    imaging_repair_role_holes MEANING("Share of each pixel to replace, in alpha"),
    imaging_repair_role_first MEANING("Picture the first donor comes from. Nothing is taken from where its alpha is 0, as from its own holes"),
    imaging_repair_role_second,
    imaging_repair_role_first_motion MEANING("Displacement from each pixel to its place in the first donor"),
    imaging_repair_role_second_motion,
    imaging_repair_role_allowed MEANING("Where patches may be taken from, above one half in red. Everywhere where nobody supplies it"),
    imaging_repair_role_places MEANING("Displacement to the patch found for each pixel, with 1 in the third lane where there is one"),
    imaging_repair_role_repaired MEANING("The finished picture"),
    imaging_repair_role_evidence
    MEANING("Shares of each pixel that are its own, recorded at another moment, copied from another place, and left to the light around it. The last lane marks what another repair still has to fill"),
    imaging_repair_role_noise
    MEANING("The noise of the picture in one row, as imaging_noise measures it, for any other picture or part with the same noise. Measured in the picture where nobody supplies "
            "it")
} imaging_repair_role;

// --- [DONORS]

typedef enum __attribute__((enum_extensibility(closed))) imaging_repair_stage : uint32_t {
    imaging_repair_stage_light MEANING("Noise of the electronics, as strong in shadow as in light"),
    imaging_repair_stage_photons MEANING("Grain of counted light, even in the square root"),
    imaging_repair_stage_density MEANING("Grain of film and texture of a surface, which are shares of the light")
} imaging_repair_stage;

typedef enum __attribute__((enum_extensibility(closed))) imaging_repair_evidence : uint32_t {
    imaging_repair_evidence_recorded MEANING("The same thing, recorded at another moment"),
    imaging_repair_evidence_copied MEANING("Something else that looks alike, a plausible filling")
} imaging_repair_evidence;

typedef struct imaging_repair_donor {
    shading_motion_field motion MEANING("How its displacement picture reads. Without one the offset alone counts");
    float seconds MEANING("Seconds along that motion, 1 where the displacement is stated whole");
    packed_float2 offset MEANING("Pixels right and down added to every displacement");
    imaging_repair_evidence evidence;
} imaging_repair_donor;

typedef struct SUBJECT(quality) imaging_repair {
    imaging_repair_stage stage MEANING("Where the grain of the picture arose. The difference to a donor is taken there, so grain from a darker place arrives as strong as it has to be");
    float black PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Light below which grain no longer shrinks with the light") USUAL(0.0001F, 0.01F);
    shading_texture_filter sampling MEANING("Nearest keeps grain whole. The others place a donor between pixels and soften its grain");
    uint32_t donors PARAMETER(parameter_unit_one, 0, imaging_repair_most_donors, "Donors in use, each pixel taking the one it trusts more. 0 spreads the light around the hole");
    imaging_repair_donor donor[imaging_repair_most_donors];
} imaging_repair;

static_assert(sizeof(imaging_repair_donor) == 48U && alignof(imaging_repair_donor) == 4U);
static_assert(sizeof(imaging_repair) == 112U && alignof(imaging_repair) == 4U);
static_assert(__builtin_offsetof(imaging_repair, donor) == 16U && __builtin_offsetof(imaging_repair_donor, seconds) == 32U);

// --- [PATCHES]

typedef struct SUBJECT(quality) imaging_patch_search {
    packed_float2 along MEANING("Unit direction of the courses a hole is filled from, right and down");
    float aside MEANING("Pixels a patch may lie beside its own course. As much as the reach to search everywhere");
    float reach MEANING("Pixels a patch may lie away");
    uint32_t radius PARAMETER(parameter_unit_one, 1, imaging_repair_most_radius, "Texels from the middle of a patch to its side") USUAL(2, 4);
    float faith PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Say of a texel already filled beside a recorded one where patches are compared") USUAL(0.05F, 0.4F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Mismatch above that of the best patch, as a share of it, at which another keeps 1 / e of its say") USUAL(0.2F, 1.0F);
    uint32_t seed MEANING("Another number tries other places and lays other grain");
} imaging_patch_search;

typedef struct imaging_patch_pass {
    imaging_patch_search search;
    shading_kernel_origin origin MEANING("Texel of the whole picture at the first texel of this level");
    uint32_t level MEANING("Halvings of the picture");
    uint32_t step MEANING("Texels to the neighbors whose places are tried. 0 starts a level, from the places of the coarser one where they are bound");
    uint32_t draw MEANING("Number of the pass, which draws other places each time");
} imaging_patch_pass;

static_assert(sizeof(imaging_patch_search) == 32U && alignof(imaging_patch_search) == 4U);
static_assert(sizeof(imaging_patch_pass) == 52U && alignof(imaging_patch_pass) == 4U);

// --- [GRAIN]

typedef struct SUBJECT(quality) imaging_repair_grain {
    float amount PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Strength of the grain laid where only the light around fills a hole, 1 as strong as that of the picture, 0 for none")
        USUAL(0.0F, 1.0F);
    uint32_t sizes PARAMETER(parameter_unit_one, 0, imaging_noise_most_sizes, "Sizes of grain measured, each twice as coarse as the one before, 0 for all") USUAL(3, 6);
    imaging_noise_measurement measurement;
} imaging_repair_grain;

typedef struct imaging_repair_grain_pass {
    float amount;
    uint32_t seed;
    shading_kernel_origin origin;
} imaging_repair_grain_pass;

static_assert(sizeof(imaging_repair_grain) == 16U && sizeof(imaging_repair_grain_pass) == 16U);

// --- [PICTURE]

typedef struct SUBJECT(quality) imaging_picture_repair {
    imaging_repair repair;
    imaging_patch_search search;
    uint32_t searches MEANING("1 finds patches in the picture and takes them as the first donor");
    float widest PARAMETER(parameter_unit_pixel,
        0.0F,
        16384.0F,
        "Pixels across the widest hole, which decides how coarse a search starts and how far the light around a hole counts. 0 where nobody tells, for all of the picture") USUAL(0.0F, 512.0F);
    uint32_t rounds PARAMETER(parameter_unit_one, 1, 8, "Rounds of search at each size") USUAL(2, 4);
    shading_kernel_origin origin MEANING("Pixel of the whole picture at the first pixel of this one, so that a part of it draws the places it tries as the whole does");
    imaging_repair_grain grain;
} imaging_picture_repair;

static_assert(sizeof(imaging_picture_repair) == 180U && alignof(imaging_picture_repair) == 4U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] size_t imaging_repair_plan(
    const imaging_picture_repair* _Nonnull repair, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
