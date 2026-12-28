#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/surfaces/diffuse.h"
#include "graphics/shading/surfaces/properties.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float cellulose_density = 1500.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Sheet_body {
    float3 absorption;
    float3 scattering;

    static auto of(const shading::Sheet light) -> Sheet_body {
        constexpr float darkest = 0x1p-13F;
        constexpr float faintest = 0x1p-16F;
        constexpr float straight = 0x1p-10F;
        const float3 returned = metal::max(light.reflected, darkest);
        const float3 passed = metal::max(light.transmitted, faintest);
        const float3 loss = metal::max((1.0F - returned - passed) * (1.0F - returned + passed) / (2.0F * returned), 0.0F);
        const float3 rate = metal::sqrt(loss * (loss + 2.0F));
        const float3 ratio = returned / passed;
        const float3 turned = metal::select(safe_div(metal::asinh(rate * ratio), rate, ratio), ratio, rate * ratio < straight);
        return {loss * turned, turned};
    }

    auto light() const -> shading::Sheet {
        const float3 depth = metal::sqrt(absorption * (absorption + 2.0F * scattering));
        const float3 passed = metal::exp(-depth);
        const float3 crossing = passed * passed;
        const float3 decay = metal::max(safe_div(depth * (1.0F + crossing), shading::removed_share(2.0F * depth)), 1.0F);
        const float3 share = 1.0F / (absorption + scattering + decay);
        return {scattering * share, 2.0F * decay * passed / (1.0F + crossing) * share};
    }

    friend auto operator+(const Sheet_body a, const Sheet_body b) -> Sheet_body { return {a.absorption + b.absorption, a.scattering + b.scattering}; }

    friend auto operator*(const Sheet_body a, const float amount) -> Sheet_body { return {a.absorption * amount, a.scattering * amount}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto sheet_body(const float3 color, const float scattering) -> Sheet_body { return {absorption_ratio(color) * scattering, float3(scattering)}; }

static inline auto laid_over(const shading::Sheet above, const shading::Sheet below) -> shading::Sheet {
    const float3 passed = safe_div(above.transmitted, 1.0F - above.reflected * below.reflected);
    return {above.reflected + above.transmitted * passed * below.reflected, passed * below.transmitted};
}

static inline auto sheet_light(const metal_surface_properties surface) -> shading::Sheet {
    const float3 beneath = surface.subsurface.rgb * surface.subsurface.a;
    return {surface.base.rgb * (surface.base.a * (1.0F - surface.subsurface.a)) + beneath * (1.0F - surface.thin_wall), beneath * surface.thin_wall};
}

static inline auto lit_through(const metal_surface_properties surface, const shading::Sheet light) -> metal_surface_properties {
    const float returned = metal::max3(light.reflected.x, light.reflected.y, light.reflected.z);
    const float passed = metal::max3(light.transmitted.x, light.transmitted.y, light.transmitted.z);
    const float kept = metal::min(passed + returned, 1.0F);
    return with<&metal_surface_properties::base, &metal_surface_properties::subsurface>(
        surface, float4(safe_div(light.reflected, float3(returned)) * kept, 1.0F), float4(safe_div(light.transmitted, float3(passed)) * kept, safe_div(passed, passed + returned)));
}

#endif
