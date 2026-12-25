#pragma once

#ifdef __METAL_VERSION__

#include "../shading/filter.h"
#include "../shading/random/sequences.h"
#include "../shading/spectra.h"
#include "../shading/surface_layers.h"
#include "illumination.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Layers>
static inline auto lit_finish(const Illumination illumination, const Layers layers) -> float3 {
    constexpr uint directions = 16U;
    const auto response = shading::viewed(layers, {float3(0.0F, 0.0F, 1.0F)});
    const auto room = [&](const float3 toward, const float solid_angle) {
        return shading::studio_radiance(illumination.held.studio, float3(toward.x, toward.z, -toward.y), metal::sqrt(M_1_PI_F * solid_angle));
    };
    const float3 surrounded = response.template gathered<directions>(room, sample_sequence(uint2(0U), 0U, 0U, directions));
    return fold(Steps<shader_most_lamps>(illumination.held.lamps), surrounded, [&](const uint slot, const float3 light) { return light + illumination.lamps[slot].color.rgb * response(illumination.lamps[slot].direction); });
}

static inline auto diffracted(const metal_grating grating, const float2 hues, const uint orders, const metal::float3x3 frame, const float3 path, const float turn, const float spread) -> float3 {
    const float2 seen = metal::mix(float2(visible_light.shortest), float2(visible_light.longest), metal::saturate(hues));
    const metal_spectral_quadrature range{.shortest = seen.x, .longest = metal::max(seen.y, metal::nextafter(seen.x, INFINITY)), .count = visible_light.count, .offset = visible_light.offset, .averaging = visible_light.averaging};
    const float3 local = path * frame;
    const float sine = metal::length(local.xy);
    const float2 facing = sine * bearing(turn);
    const Diffraction light{grating, range, facing.x, spread, local.z, orders};
    const float share = gaussian_weight(facing.y * facing.y, spread) / (math_tau * metal::max(sine, spread));
    const float3 spectrum = transform(rec709_gamut.from_xyz) * observed(light, illuminant_d65).received;
    return metal::max(spectrum, 0.0F) * (share / observed(visible_light, illuminant_d65).received.y);
}

#endif
