#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/effects/water/surface.h"
#include "ocean.h"

#ifndef __METAL_VERSION__
#include <numbers>

extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

typedef enum simulation_ocean_constant : uint32_t { simulation_ocean_constant_side, simulation_ocean_constant_moving } simulation_ocean_constant;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct simulation_ocean_system {
    packed_float2 heading MEANING("Unit way its waves run");
    float peak MEANING("Angular frequency of its highest waves, in rad/s");
    float level MEANING("Steepness a wind sea saturates at, or the variance of a swell in m2");
    float gathering MEANING("Height of a wind sea's peak over that of a full-grown one, 0 for a swell");
    float deviation MEANING("Deviation of a swell's frequencies, in rad/s");
    float narrowing MEANING("Narrowness of a wind sea, or how fast a swell falls off with angle, in 1/rad");
    float opposing;
} simulation_ocean_system;

typedef struct simulation_ocean_spectra {
    simulation_ocean_system systems MEANING("The wind sea, then the swells")[1 + simulation_ocean_most_swells];
    simulation_ocean_gain gains[simulation_ocean_most_gains];
    float sizes[effect_water_most_bands];
    float depth;
    float tension MEANING("Surface tension over density, in m3/s2");
    float repeat MEANING("Frequency every wave takes a whole multiple of, in rad/s. 0 for none");
    uint32_t count;
    uint32_t gain_count;
    uint32_t seed;
} simulation_ocean_spectra;

typedef struct simulation_ocean_moment {
    float sizes[effect_water_most_bands];
    packed_float2 time MEANING("Time, and the part of it the first value rounds away");
    float choppiness;
} simulation_ocean_moment;

typedef struct simulation_foam_step {
    effect_water_window window;
    effect_water_window before;
    effect_water_bands bands;
    simulation_foam foam;
    simulation_domain domain;
    float interval;
    uint32_t turn;
    packed_float2 drifted MEANING("Meters the foam has gone since the frame before");
    uint32_t aged MEANING("Steps by which it has aged");
} simulation_foam_step;

static_assert(sizeof(simulation_ocean_system) == 32U && sizeof(simulation_ocean_spectra) == 272U && sizeof(simulation_ocean_moment) == 36U && sizeof(simulation_foam_step) == 348U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float simulation_ocean_density(const simulation_ocean_system system, const float wave, const simulation_ocean_pulse pulse) {
    const float ratio = system.peak / pulse.omega;
    const float squared = ratio * ratio;
    const float offset = (pulse.omega - system.peak) / (system.gathering > 0.0F ? system.peak * (pulse.omega < system.peak ? 0.07F : 0.09F) : system.deviation);
    const float bell = __builtin_expf(-0.5F * offset * offset);
    const float grown = system.gathering > 0.0F ? __builtin_expf(-1.25F * squared * squared + bell * __builtin_logf(system.gathering)) : 0.0F;
    const float raised = 0.5F * system.level / (wave * wave * wave * wave) * grown;
    const float arrived = system.level * bell / (system.deviation * 2.5066283F) * pulse.group / wave;
    return system.gathering > 0.0F ? raised : arrived;
}

static inline float simulation_ocean_narrowing(const simulation_ocean_system system, const float omega) {
    const float level = __builtin_logf(omega / system.peak);
    const float rising = 2.61F * __builtin_expf(1.3F * level);
    const float falling = 2.28F * __builtin_expf(-1.3F * level);
#ifdef __METAL_VERSION__
    constexpr float ln10 = M_LN10_F;
#else
    constexpr float ln10 = std::numbers::ln10_v<float>;
#endif
    const float fanned = __builtin_expf(ln10 * (0.8393F * __builtin_expf(-1.134F * level) - 0.4F));
    const float measured = level < -0.051293F ? rising : level < 0.4700036F ? falling : fanned;
    const float kept = system.gathering > 0.0F ? system.narrowing * measured : system.narrowing;
    return kept > 0.001F ? kept : 0.001F;
}

static inline float simulation_ocean_directed(const float narrowing, const float opposing, const float angle) {
#ifdef __METAL_VERSION__
    constexpr float pi = M_PI_F;
#else
    constexpr float pi = std::numbers::pi_v<float>;
#endif
    const float half_turn = __builtin_expf(-pi * narrowing);
    const float whole_turn = half_turn * half_turn;
    const float ahead = (1.0F - half_turn) * (1.0F + whole_turn) / ((1.0F + half_turn) * (1.0F - whole_turn));
    const float aside = __builtin_fabsf(angle);
    const float faded = __builtin_expf(-2.0F * narrowing * aside);
    const float bell = 4.0F * faded / ((1.0F + faded) * (1.0F + faded));
    const float even = 0.5F * narrowing * (1.0F + whole_turn) / (1.0F - whole_turn);
    return even * bell * (aside > 0.5F * pi ? opposing : 1.0F) / (ahead + opposing * (1.0F - ahead));
}

static inline float simulation_ocean_gain_between(const simulation_ocean_gain below, const simulation_ocean_gain above, const float wavelength) {
    const float climbed = above.wavelength > below.wavelength ? __builtin_logf(wavelength / below.wavelength) / __builtin_logf(above.wavelength / below.wavelength) : 0.0F;
    const float share = climbed > 0.0F ? (climbed < 1.0F ? climbed : 1.0F) : 0.0F;
    return below.factor + share * (above.factor - below.factor);
}

static inline float simulation_ocean_resolved(const float size, const float side, const float wave) {
#ifdef __METAL_VERSION__
    constexpr float pi = M_PI_F;
#else
    constexpr float pi = std::numbers::pi_v<float>;
#endif
    const float reach = wave * size / (pi * side);
    const float climbed = reach > 0.64F ? (reach < 1.0F ? (reach - 0.64F) / 0.36F : 1.0F) : 0.0F;
    return 1.0F - climbed * climbed * (3.0F - 2.0F * climbed);
}

static inline float simulation_ocean_shared(const float size, const float longer, const float side, const float wave) {
    const float share = simulation_ocean_resolved(size, side, wave) - (longer > 0.0F ? simulation_ocean_resolved(longer, side, wave) : 0.0F);
    return share > 0.0F ? share : 0.0F;
}

#ifndef __METAL_VERSION__
}
#endif
