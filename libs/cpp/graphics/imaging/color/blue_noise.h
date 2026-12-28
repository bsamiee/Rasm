#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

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

static_assert(sizeof(Noise_mask_parameters) == 28U && alignof(Noise_mask_parameters) == 4U);
