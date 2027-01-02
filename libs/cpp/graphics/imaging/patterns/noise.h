#pragma once

#include "graphics/shading/fields/noise.h"

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float imaging_noise_rate(const field_noise noise) {
    const float across = noise.wavelength.x > 0.0F ? __builtin_fabsf(noise.drift.x) / noise.wavelength.x : 0.0F;
    const float up = noise.wavelength.y > 0.0F ? __builtin_fabsf(noise.drift.y) / noise.wavelength.y : 0.0F;
    const float along = noise.wavelength.z > 0.0F ? __builtin_fabsf(noise.drift.z) / noise.wavelength.z : 0.0F;
    return __builtin_fmaxf(__builtin_fmaxf(noise.evolution, along), __builtin_fmaxf(across, up));
}

#else

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Select = void>
static inline auto noise_at(const field_noise& noise, const Surface_location& place, const float time) -> Dual<2> {
    const float seconds = noise.period > 0.0F ? coordinate_remainder(time, noise.period) : time;
    const auto returning = [&]() __attribute__((always_inline)) {
        const float turn = 2.0F * seconds / noise.period;
        const float drift = safe_div(metal::sinpi(turn), M_PI_F * turn, 1.0F);
        return with<&field_noise::drift>(noise, packed_float3(drift * float3(noise.drift)));
    };
    return (noise.period > 0.0F ? returning() : noise).template share<Select>(Field_site(place, seconds));
}

#endif
