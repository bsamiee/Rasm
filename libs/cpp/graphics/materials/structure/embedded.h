#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.5F) material_backing {
    packed_float3 color COLOR("Color of what lies against the far face of a clear body, as water under ice or paint behind glass, linear Rec.709");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light through the body that lands on it, 0 leaving the body clear to see through");
    STAGE
} material_backing;

#ifdef __METAL_VERSION__

#include "constituents.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/properties.h"

struct Clear_matter {
    material_constituent medium;
    float thickness;
    float roughness;
    bool laid MEANING("It lies over an opaque body, as the glass of a solar module over its cells");

    static auto of(const metal_surface_properties surface) -> Clear_matter;
};

struct Gas_wall {
    float index MEANING("Refractive index of the matter around the gas");
    float steepness MEANING("Slope of the wall over that of a ball") = 1.0F;

    auto critical() const -> float { return metal::rsqrt(1.0F + steepness * steepness * metal::max(index * index - 1.0F, 0.0F)); }

    auto turned() const -> float;

    auto turned(const Dual<2> rim) const -> float;
};

struct Embedded_body {
    float4 light = float4(0.0F);
    float depth = 0.0F;

    auto behind(const float3 color, const float share, const float at) const -> Embedded_body {
        const float seen = (1.0F - light.a) * metal::saturate(share);
        return {metal::fma(float4(seen), float4(color, 1.0F), light), metal::fma(seen, at, depth)};
    }

    auto over(const Embedded_body next, const float seen) const -> Embedded_body {
        const float left = (1.0F - light.a) * seen;
        return {metal::fma(float4(left), next.light, light), metal::fma(left, next.depth, depth)};
    }

    auto seen_in(const Surface_state held, const uint kind) const -> Surface_state;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto air_gap_reflectance(const float slope, const float index) -> float {
    const float face = dielectric_fresnel(metal::rsqrt(1.0F + slope * slope), 1.0F / metal::max(index, 1.0F));
    return 2.0F * face / (1.0F + face);
}

inline auto Gas_wall::turned() const -> float { return 1.0F - critical() * critical() * (1.0F - air_gap_reflectance(0.0F, index)); }

inline auto Gas_wall::turned(const Dual<2> rim) const -> float {
    constexpr float outermost = 1.0F - 0x1p-10F;
    const float limit = critical();
    const float inside = metal::min3(rim.value, limit, outermost);
    const float passed = shape_coverage(rim - limit).value * (1.0F - air_gap_reflectance(steepness * inside * metal::rsqrt(1.0F - inside * inside), index));
    return shape_coverage(rim - 1.0F).value - passed;
}

[[gnu::always_inline]] inline auto Clear_matter::of(const metal_surface_properties surface) -> Clear_matter {
    const material_constituent body = material_constituent::of(surface);
    const auto cover = [&] {
        const float3 absorbed = -metal::log(metal::max(surface.coat.rgb, FLT_MIN)) / (2.0F * surface.coat_thickness);
        const auto glass = with<&material_constituent::ior>(body.attenuating(absorbed, float3(0.0F), 0.0F), surface.coat_ior);
        return Clear_matter{glass, surface.coat_thickness, surface.coat_roughness, true};
    };
    return surface.transmission.a * surface.thickness <= 0.0F && surface.coat.a * surface.coat_thickness > 0.0F ? cover() : Clear_matter{body, surface.thickness, surface.roughness, false};
}

[[gnu::always_inline]] static inline auto immersed(const metal_surface_properties host, const float3 color, const Clear_matter matter, const float depth) -> metal_surface_properties {
    constexpr float alike = 0x1p-12F;
    const bool own = metal::abs(host.coat_ior - matter.medium.ior) < alike;
    const auto bare = own ? with<&metal_surface_properties::coat>(host, float4(1.0F, 1.0F, 1.0F, 0.0F)) : host;
    return overlaid(beneath(bare, color), matter.medium.transmitted(2.0F * depth).rgb, matter.medium.ior, matter.roughness, depth);
}

[[gnu::always_inline]] inline auto Embedded_body::seen_in(const Surface_state held, const uint kind) const -> Surface_state {
    const auto submerged_body = [&] {
        const Clear_matter host = Clear_matter::of(held.surface);
        const float below = depth / light.a;
        const float share = light.a * host.medium.transmitted(2.0F * below).a;
        return held.replaced(immersed(held.surface, light.rgb / light.a, host, below), share, kind).with<&Surface_state::height>(select(held.height, held.coat - below, share > 0.5F));
    };
    return light.a > 0.0F ? submerged_body() : held;
}

[[gnu::always_inline]] inline auto material_backing::operator()(const Surface_state held) const -> Surface_state {
    const auto laid = [&] {
        const auto& body = held.surface;
        const float landed = body.transmission.a * share;
        const auto clear = with<&metal_surface_properties::transmission>(body, float4(body.transmission.rgb, safe_div(body.transmission.a - landed, 1.0F - landed)));
        return held.with<&Surface_state::surface>(clear)
            .replaced(immersed(body, float3(color), Clear_matter::of(body), body.thickness), landed, held.constituent)
            .with<&Surface_state::height>(select(held.height, held.coat - body.thickness, landed > 0.5F));
    };
    return share * held.surface.transmission.a * held.surface.thickness > 0.0F ? laid() : held;
}

#endif
