#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Noise_mask_domain_code : uint32_t {
    noise_mask_domain_code_uniform,
    noise_mask_domain_code_triangular,
    noise_mask_domain_code_normal,
    noise_mask_domain_code_disc,
    noise_mask_domain_code_hemisphere,
    noise_mask_domain_code_sphere
} Noise_mask_domain_code;

typedef enum __attribute__((enum_extensibility(closed))) Noise_mask_limit : uint32_t {
    noise_mask_limit_texels = 1U << 16U,
    noise_mask_limit_visits = 1U << 20U,
    noise_mask_limit_steps = 64U,
    noise_mask_limit_threads = 256U
} Noise_mask_limit;

typedef struct Noise_mask_parameters {
    Noise_mask_domain_code domain;
    uint32_t frames MEANING("Masks stacked down the texture");
    uint32_t seed;
    uint32_t first MEANING("Texels ranked before this command");
    uint32_t steps MEANING("Texels this command ranks");
    float spread MEANING("Deviation in texels of the space a texel keeps free in its frame");
    float persistence MEANING("Deviation in frames of the time it keeps free");
} Noise_mask_parameters;

typedef struct imaging_noise_mask {
    Noise_mask_domain_code domain MEANING("Spread of the values, or the shape their directions fill");
    uint32_t frames PARAMETER(parameter_unit_one, 1U, 256U, "Masks stacked down the picture, even from frame to frame as well") USUAL(1U, 64U);
    uint32_t seed SEED("Order of the texels");
    float spread PARAMETER(parameter_unit_one, 0.1F, 64.0F, "Deviation in texels of the space a value keeps free around it") USUAL(1.0F, 3.0F);
    float persistence PARAMETER(parameter_unit_one, 0.1F, 64.0F, "Deviation in frames of the time it keeps free") USUAL(1.0F, 3.0F);
} imaging_noise_mask;

static_assert(sizeof(Noise_mask_parameters) == 28U && alignof(Noise_mask_parameters) == 4U);
static_assert(sizeof(imaging_noise_mask) == 20U && alignof(imaging_noise_mask) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
typedef enum __attribute__((enum_extensibility(closed))) imaging_noise_mask_role : uint32_t {
    imaging_noise_mask_role_mask MEANING("Four independent masks in the channels, or directions, with the frames one below the other. It repeats at its edges and over its frames"),
    imaging_noise_mask_role_ranks MEANING("Order of the texels, which masks of any domain are made from")
} imaging_noise_mask_role;

[[gnu::nothrow]] MEANING("Makes noise whose neighbors differ as much as they can, so the eye finds no grain or pattern in it") size_t
    imaging_noise_mask_plan(const imaging_noise_mask* _Nonnull mask, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
