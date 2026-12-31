#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/light/media.h"
#include "graphics/shading/textures.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_halo_most_sizes = 64, effect_halo_most_terms = 20000, effect_halo_most_bounces = 16, effect_halo_most_populations = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) effect_halo_droplets {
    float diameter PARAMETER(parameter_unit_meter, 0.5e-6F, 2.5e-3F, "Mean width of a drop. 10 µm gives a glory and a corona, 50 µm a fog bow, 1 mm both rainbows") USUAL(8.0e-6F, 1.0e-3F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of the widths over their mean. A narrow one keeps the rings of a corona") USUAL(0.05F, 0.4F);
    uint32_t sizes PARAMETER(parameter_unit_one, 1, effect_halo_most_sizes, "Widths averaged") USUAL(8, 32);
    packed_float3 index PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Index of the liquid at the wavelengths drawn. 1.3323, 1.3344 and 1.3384 for water at 611, 549 and 464 nm");
} effect_halo_droplets;

typedef struct SUBJECT(light) effect_halo_population {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light these crystals scatter, over the sum of all shares");
    float aspect PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Length of a prism along its axis over its width. 0.1 for a plate, 3 for a column") USUAL(0.05F, 5.0F);
    float axis PARAMETER(parameter_unit_radian, 0.0F, 1.5707963F, "Angle between that axis and the vertical. 0 for falling plates, a quarter turn for level columns");
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Deviation of that angle. Past a quarter turn the crystals tumble any way") USUAL(0.005F, 0.5F);
    float roll PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Deviation of the turn about the axis from two level faces. Past a quarter turn they spin freely") USUAL(0.01F, 3.1415927F);
} effect_halo_population;

typedef struct SUBJECT(light) effect_halo_crystals {
    effect_halo_population populations[effect_halo_most_populations];
    uint32_t count PARAMETER(parameter_unit_one, 1, effect_halo_most_populations, "Populations that fall together");
    float elevation PARAMETER(parameter_unit_radian, -1.5707963F, 1.5707963F, "Height of the sun");
    float source PARAMETER(parameter_unit_radian, 0.0F, 0.1F, "Half the angle the sun covers, over which the pattern softens");
    packed_float3 index PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Index of the crystal at the wavelengths drawn. 1.3090, 1.3110 and 1.3150 for ice at 611, 549 and 464 nm");
    uint32_t seed;
} effect_halo_crystals;

static_assert(sizeof(effect_halo_droplets) == 24U && sizeof(effect_halo_population) == 20U);
static_assert(sizeof(effect_halo_crystals) == 108U && alignof(effect_halo_crystals) == 4U && __builtin_offsetof(effect_halo_crystals, count) == 80U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Halo_map {
    float2 extent;

    static auto place(const float3 toward, const float3 sun) -> float2 {
        const float azimuth = metal::acos(metal::clamp(metal::dot(safe_normalize(toward.xz), safe_normalize(sun.xz)), -1.0F, 1.0F));
        return float2(azimuth * M_1_PI_F, 0.5F + 0.5F * toward.y);
    }

    auto reach(const float2 at, const float radius) const -> float2 {
        const float level = metal::sqrt(metal::max(1.0F - (2.0F * at.y - 1.0F) * (2.0F * at.y - 1.0F), 1e-4F));
        return radius * extent * float2(M_1_PI_F / level, 0.5F * level);
    }

    auto solid_angle() const -> float { return 2.0F * math_tau / (extent.x * extent.y); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto crystal_phase(const metal::texture2d<float> scattered, const float3 toward, const float3 sun) -> float3 {
    return scattered.sample(unit_linear, Halo_map::place(toward, sun), metal::level(0.0F)).rgb;
}

#endif
