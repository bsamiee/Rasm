#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/relief/sky_view.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/lobes.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) imaging_sheet_light {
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
    auto operator()(float3 color, float2 slope, float4 specular, float4 transmission = float4(0.0F), float lit = 1.0F, float open = 1.0F, float3 view = float3(0.0F, 0.0F, 1.0F)) const -> float3;
#endif
} imaging_sheet_light;

static_assert(sizeof(imaging_sheet_light) == 28U && alignof(imaging_sheet_light) == 4U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SURFACE]

MEANING("Thin sheet a renderer lights, from what the planes of a finished one hold at a place. The first holds the light of its inks too") [[gnu::always_inline]] static inline auto printed_surface(
    const float3 color, const float4 specular, const float4 transmission, const float4 emission = float4(0.0F)) -> shading_surface_properties {
    const shading_surface_properties bare = dielectric_surface();
    const float plated = metal::saturate(transmission.a);
    const float open = 1.0F - plated;
    const float3 given = safe_div(emission.rgb, float3(open));
    const float glow = metal::max3(given.x, given.y, given.z);
    const auto fluorescent = [&]() __attribute__((always_inline)) {
        const float3 tint = metal::saturate(given / glow);
        const float center = emission.a > 0.0F ? emission.a : bare.fluorescence_band.x;
        const auto needed = [&](const float width) {
            const shading_fluorescence body{tint, 1.0F, center, width * metal::rsqrt(half_height_variance)};
            const float3 day = shading_lamp{}.fluoresced(body, float3(1.0F));
            return safe_div(glow, metal::max3(day.x, day.y, day.z));
        };
        const float usual = bare.fluorescence_band.y;
        const float share = needed(usual);
        const float width = metal::min(usual * metal::max(share, 1.0F), 1.0F);
        return with<&shading_surface_properties::fluorescence, &shading_surface_properties::fluorescence_band>(
            bare, float4(tint, share > 1.0F ? metal::saturate(needed(width)) : share), float2(center, width));
    };
    constexpr float rounding = 0x1p-12F;
    const float3 mirrored = specular.rgb - open * shading_surface_index_reflect(bare.ior);
    const float3 metal_color = (plated * mirrored + rounding * rounding * float3(bare.conductor.rgb)) / (plated * plated + rounding * rounding);
    const auto face = with<&shading_surface_properties::roughness, &shading_surface_properties::conductor>(glow > 0.0F ? fluorescent() : bare, specular.a, float4(metal_color, plated));
    return graphics::shading::lit_through(face, graphics::shading::Sheet{metal::saturate(safe_div(color, float3(open)) - given), metal::saturate(transmission.rgb)});
}

// --- [LAMP]

inline auto imaging_sheet_light::direction() const -> float3 {
    constexpr float lowest = 0.02F;
    const float3 lamp(toward);
    const float3 raised(lamp.xy, metal::max(lamp.z, lowest * metal::length(lamp)));
    return safe_div(raised, float3(metal::length(raised)), float3(0.0F, 0.0F, 1.0F));
}

inline auto imaging_sheet_light::shade(const float2 slope, const float lit, const float open) const -> float {
    const float3 lamp = direction();
    const float level = metal::rsqrt(1.0F + metal::length_squared(slope));
    const float facing = metal::max(metal::dot(lamp, float3(-slope, 1.0F)) * level, 0.0F) / lamp.z;
    return ambient * open * (0.5F + 0.5F * level) + (1.0F - ambient) * lit * facing;
}

template <typename Mirror>
inline auto imaging_sheet_light::highlight(const float2 slope, const float roughness, const Mirror mirror, const float3 view) const -> float3 {
    const float3 lamp = direction();
    const metal::float3x3 frame = graphics::shading::basis(float3(-slope, 1.0F));
    const float3 leaving = view * frame;
    const float3 incident = lamp * frame;
    const float seen = M_PI_F * (1.0F - ambient) * (1.0F - polarized) / lamp.z;
    return seen > 0.0F && incident.z > 0.0F && leaving.z > 0.0F ? seen * graphics::shading::Microfacets::rough(roughness).mirrored(leaving, incident, spread, mirror).value : float3(0.0F);
}

template <typename Rise>
inline auto imaging_sheet_light::reaching(const Rise rise, const float highest, const float pixel) const -> float {
    constexpr uint most = 32U;
    constexpr float sharpest = 0.01F;
    const float3 lamp = direction();
    const float level = metal::length(lamp.xy);
    const auto shadowed = [&] {
        const float reach = highest * level / (lamp.z * pixel);
        const float2 ray = lamp.xy / level;
        const auto way = [&](const float step) {
            const float even = step + 1.0F;
            const float widening = reach * even / float(most * most);
            return float2(even * metal::max(widening, 1.0F), metal::log2(metal::max(2.0F * widening, 1.0F)));
        };
        const float steepest = steepest_rise(Steps<most>(metal::ceil(reach)), 0.0F, way, [&](const float distance, const float) { return rise(ray * distance) / (distance * pixel); });
        const float elevation = metal::precise::atan2(lamp.z, level);
        const float width = metal::max(0.5F * spread, sharpest);
        return normal_survival((metal::atan(steepest) - elevation) / width) / normal_survival(-elevation / width);
    };
    return level > 0.0F && ambient < 1.0F && highest > 0.0F ? shadowed() : 1.0F;
}

inline auto imaging_sheet_light::operator()(const float3 color, const float2 slope, const float4 specular, const float4 transmission, const float lit, const float open, const float3 view) const
    -> float3 {
    const float3 mirrored = highlight(slope, specular.a, [&](const float cosine) { return fresnel_schlick(cosine, specular.rgb); }, view);
    return color * shade(slope, lit, open) + lit * mirrored + ambient * open * transmission.a * specular.rgb + behind * transmission.rgb;
}

#endif
