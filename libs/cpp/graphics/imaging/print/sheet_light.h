#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/lobes.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) Sheet_light {
    packed_float3 toward PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction to the lamp over the sheet, right, down and toward the viewer") LANES("right", "down", "near");
    float ambient PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that comes from all sides");
    float spread PARAMETER(parameter_unit_radian, 0.0F, 1.0F, "Angle the lamp takes in as the sheet sees it, which softens the shadows of folds and lips") USUAL(0.005F, 0.3F);
    float polarized PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the mirrored light a crossed filter takes away, 1 leaving no highlight");
    float behind PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Light behind the sheet over the light in front of it, as at a window or on a light table") USUAL(0.0F, 4.0F);

#ifdef __METAL_VERSION__
    auto direction() const -> float3;
    auto shade(float2 slope, float lit = 1.0F, float open = 1.0F) const -> float;
    template <typename Mirror>
    auto highlight(float2 slope, float roughness, Mirror mirror, float3 view = float3(0.0F, 0.0F, 1.0F)) const -> float3;
    template <typename Rise>
    auto reaching(Rise rise, float highest, float pixel) const -> float;
    auto operator()(float3 color, float2 slope, float roughness) const -> float3;
    auto operator()(float3 color, float2 slope, float4 specular, float4 transmission, float lit = 1.0F, float open = 1.0F, float3 view = float3(0.0F, 0.0F, 1.0F)) const -> float3;
#endif
} Sheet_light;

static_assert(sizeof(Sheet_light) == 28U && alignof(Sheet_light) == 4U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SURFACE]

MEANING("Thin sheet a renderer lights, from the planes of a finished one at a place: the light it turns back without its coverage, what it mirrors with its roughness, what it passes with the metal "
        "in its "
        "face, and what its inks give off, held in the first too, with the wavelength that excites them") [[gnu::always_inline]] static inline auto
printed_surface(const float3 color, const float4 specular, const float4 transmission, const float4 emission = float4(0.0F)) -> metal_surface_properties {
    const metal_surface_properties bare = dielectric_surface();
    const float plated = metal::saturate(transmission.a);
    const float open = 1.0F - plated;
    const float3 given = safe_div(emission.rgb, float3(open));
    const float glow = metal::max3(given.x, given.y, given.z);
    const auto face = with<&metal_surface_properties::roughness, &metal_surface_properties::conductor, &metal_surface_properties::fluorescence, &metal_surface_properties::fluorescence_band>(bare,
        specular.a,
        float4(safe_div(specular.rgb - open * surface_index_reflect(bare.ior), float3(plated), bare.conductor.rgb), plated),
        float4(safe_div(given, float3(glow), bare.fluorescence.rgb), metal::min(glow, 1.0F)),
        float2(emission.a > 0.0F ? emission.a : bare.fluorescence_band.x, bare.fluorescence_band.y));
    return shading::lit_through(face, shading::Sheet{metal::saturate(safe_div(color, float3(open)) - given), metal::saturate(transmission.rgb)});
}

// --- [LAMP]

inline auto Sheet_light::direction() const -> float3 {
    constexpr float lowest = 0.02F;
    const float3 lamp(toward);
    const float3 raised(lamp.xy, metal::max(lamp.z, lowest * metal::length(lamp)));
    return safe_div(raised, float3(metal::length(raised)), float3(0.0F, 0.0F, 1.0F));
}

inline auto Sheet_light::shade(const float2 slope, const float lit, const float open) const -> float {
    const float3 lamp = direction();
    const float level = metal::rsqrt(1.0F + metal::length_squared(slope));
    const float facing = metal::max(metal::dot(lamp, float3(-slope, 1.0F)) * level, 0.0F) / lamp.z;
    return ambient * open * (0.5F + 0.5F * level) + (1.0F - ambient) * lit * facing;
}

template <typename Mirror>
inline auto Sheet_light::highlight(const float2 slope, const float roughness, const Mirror mirror, const float3 view) const -> float3 {
    const float3 lamp = direction();
    const metal::float3x3 frame = shading::basis(float3(-slope, 1.0F));
    const float3 leaving = view * frame;
    const float3 incident = lamp * frame;
    const float seen = M_PI_F * (1.0F - ambient) * (1.0F - polarized) / lamp.z;
    return seen > 0.0F && incident.z > 0.0F && leaving.z > 0.0F ? seen * shading::Microfacets::rough(roughness).mirrored(leaving, incident, spread, mirror).value : float3(0.0F);
}

template <typename Rise>
inline auto Sheet_light::reaching(const Rise rise, const float highest, const float pixel) const -> float {
    constexpr uint most = 32U;
    constexpr float sharpest = 0.01F;
    const float3 lamp = direction();
    const float level = metal::length(lamp.xy);
    const auto shadowed = [&] {
        const float reach = highest * level / (lamp.z * pixel);
        const float2 toward = lamp.xy / level;
        const float steepest = fold(Steps<most>(metal::ceil(reach)), 0.0F, [&](const uint step, const float held) {
            const float share = (float(step) + 1.0F) / float(most);
            const float distance = metal::max(reach * share * share, float(step) + 1.0F);
            return metal::max(held, rise(toward * distance) / (distance * pixel));
        });
        const float elevation = metal::precise::atan2(lamp.z, level);
        const float width = metal::max(0.5F * spread, sharpest);
        return normal_survival((metal::atan(steepest) - elevation) / width) / normal_survival(-elevation / width);
    };
    return level > 0.0F && ambient < 1.0F && highest > 0.0F ? shadowed() : 1.0F;
}

inline auto Sheet_light::operator()(const float3 color, const float2 slope, const float roughness) const -> float3 {
    constexpr float binder = 1.5F;
    return color * shade(slope) + highlight(slope, roughness, [](const float cosine) { return float3(dielectric_fresnel(cosine, binder)); });
}

inline auto Sheet_light::operator()(const float3 color, const float2 slope, const float4 specular, const float4 transmission, const float lit, const float open, const float3 view) const -> float3 {
    const float3 mirrored = highlight(slope, specular.a, [&](const float cosine) { return fresnel_schlick(cosine, specular.rgb); }, view);
    return color * shade(slope, lit, open) + lit * mirrored + ambient * open * transmission.a * specular.rgb + behind * transmission.rgb;
}

#endif
