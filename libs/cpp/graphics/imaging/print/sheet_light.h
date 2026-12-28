#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/light/optics.h"
#include "graphics/shading/surfaces/lobes.h"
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
    auto highlight(float2 slope, float roughness, Mirror mirror) const -> float3;
    auto operator()(float3 color, float2 slope, float roughness) const -> float3;
#endif
} Sheet_light;

static_assert(sizeof(Sheet_light) == 28U && alignof(Sheet_light) == 4U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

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
inline auto Sheet_light::highlight(const float2 slope, const float roughness, const Mirror mirror) const -> float3 {
    const float3 lamp = direction();
    const metal::float3x3 frame = shading::basis(float3(-slope, 1.0F));
    const float3 view = float3(0.0F, 0.0F, 1.0F) * frame;
    const float3 incident = lamp * frame;
    const float seen = M_PI_F * (1.0F - ambient) * (1.0F - polarized) / lamp.z;
    return seen > 0.0F && incident.z > 0.0F ? seen * shading::Microfacets::rough(roughness).mirrored(view, incident, spread, mirror).value : float3(0.0F);
}

inline auto Sheet_light::operator()(const float3 color, const float2 slope, const float roughness) const -> float3 {
    constexpr float binder = 1.5F;
    return color * shade(slope) + highlight(slope, roughness, [](const float cosine) { return float3(dielectric_fresnel(cosine, binder)); });
}

#endif
