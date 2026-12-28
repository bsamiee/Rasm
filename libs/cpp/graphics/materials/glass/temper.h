#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/light/optics.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) material_temper {
    float wave PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Height of the wave the rollers left in the hot sheet, crest to trough") USUAL(0.0F, 0.00013F);
    float wavelength PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Travel of the sheet over one turn of a roller") USUAL(0.15F, 0.4F);
    float travel PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the sheet travelled through the furnace");
    packed_float2 jets PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between quench jets across the travel and along it, a zero second distance for air slots that run along")
        USUAL(0.0F, 0.08F);
    float retardation PARAMETER(parameter_unit_micrometer, 0.0F, 5.0F, "Distance light of one polarization falls behind the other between jets, 0 for annealed glass") USUAL(0.0F, 0.2F);
    float drift PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of the logarithm of that distance between places") USUAL(0.0F, 0.6F);
    float polarized PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the arriving light that is polarized, most from clear sky a quarter turn from the sun or through a filter") USUAL(0.0F, 1.0F);
    uint32_t seed MEANING("Draw of the quench");
    STAGE
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 2> {
        return {{{float2(wave > 0.0F ? wavelength : 0.0F, 0.0F), float2(0.0F), travel}, grid_steps(retardation > 0.0F ? float2(jets) : float2(0.0F), travel + M_PI_2_F)}};
    }

    auto rolled(const Surface_location at, const Pattern_period period) const -> Dual<2>;
    auto tint(const Surface_location at, const Pattern_period period) const -> float3;
#endif
} material_temper;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_temper::rolled(const Surface_location at, const Pattern_period period) const -> Dual<2> {
    const auto waved = [&] {
        const Dual<2> phase = plane_axis(at, metal::transpose(repeating(spacings()[0], period).stated)[0]) * (math_tau / wavelength);
        const float cosine = metal::cos(phase.value);
        return phase.mapped(cosine, -metal::sin(phase.value), -cosine) * (0.5F * wave * frequency_clamp(at.footprint() / wavelength));
    };
    return wave * wavelength > 0.0F ? waved() : Dual<2>();
}

inline auto material_temper::tint(const Surface_location at, const Pattern_period period) const -> float3 {
    constexpr float grouped = 4.0F;
    const float2 place = repeating(spacings()[1], period).stated * at.point.xy;
    const float pixel = at.footprint();
    const auto between = [&](const float way, const float pitch) {
        const float sine = metal::sinpi(way / pitch);
        return pitch > 0.0F ? metal::mix(0.5F, sine * sine, frequency_clamp(pixel / pitch)) : 0.0F;
    };
    const float cooled = (1.0F - between(place.x, jets.x)) * (1.0F - between(place.y, jets.y));
    const float delay = retardation * (1.0F - cooled) * uneven(at.point, grouped * metal::max(jets.x, jets.y), brownian, drift, pixel, seed);
    const float3 crossed = metal::sinpi(delay / rgb_wavelengths);
    return 1.0F - polarized * crossed * crossed;
}

[[gnu::always_inline]] inline auto material_temper::operator()(const Surface_state held) const -> Surface_state {
    const auto strained = [&] {
        const auto& surface = held.surface;
        const float3 seen = tint(held.stock, held.period);
        const float3 cleared = surface.transmission.rgb * metal::powr(seen, float3(safe_div(surface.transmission_depth, surface.thickness)));
        return with<&metal_surface_properties::transmission, &metal_surface_properties::specular>(
            surface, float4(cleared, surface.transmission.a), float4(surface.specular.rgb * seen, surface.specular.a));
    };
    const Surface_state waved = held.raised(rolled(held.stock, held.period));
    return retardation * polarized > 0.0F ? waved.with<&Surface_state::surface>(strained()) : waved;
}

#endif
