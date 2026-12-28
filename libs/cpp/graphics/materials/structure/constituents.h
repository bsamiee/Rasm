#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/surfaces/diffuse.h"
#include "graphics/shading/surfaces/properties.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float transport_share = 0.75F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_constituent {
    packed_float3 color COLOR("Color light leaves with, linear Rec.709");
    packed_float3 free_path PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Mean free path per channel");
    float scattering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light that scatters inside");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness the constituent takes under the finish of its host");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index of its surface");
    float metalness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the constituent that conducts");
    float relief PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Height it stands above its host, negative where it is lost");
    float hardness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mohs over 10, 0.3 for marble, which 0 is taken as") USUAL(0.15F, 0.75F);
#ifdef __METAL_VERSION__
    auto stated() const -> bool { return ior > 0.0F; }

    auto surface(const metal_surface_properties host = dielectric_surface()) const -> metal_surface_properties;
#endif
} material_constituent;

typedef struct material_medium {
    packed_float3 absorption PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light the body absorbs per channel, linear Rec.709") USUAL(0.0F, 200.0F);
    packed_float3 scattering PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light the body turns aside per channel") USUAL(0.0F, 5000.0F);
    float asymmetry PARAMETER(parameter_unit_one, -0.99F, 0.99F, "Mean cosine of that turn, 0 for a scattering given as reduced");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction") USUAL(1.3F, 1.8F);
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Reciprocal of the Abbe number") USUAL(0.0F, 0.04F);
#ifdef __METAL_VERSION__
    static auto of(const metal_surface_properties surface) -> material_medium;
    static auto reflecting(const float3 color, const float share, const float thickness, const material_medium host) -> material_medium;

    auto extinction() const -> float3 { return float3(absorption) + float3(scattering); }

    auto depth() const -> float { return safe_div(1.0F, metal::dot(extinction(), float3(1.0F / 3.0F))); }

    auto transmitted(const float distance) const -> float4;
    auto filling(const metal_surface_properties surface, const float thickness) const -> metal_surface_properties;
#endif
} material_medium;

#ifdef __METAL_VERSION__

enum class Mixing : uint { areal, intimate };

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONSTITUENTS]

inline auto material_constituent::surface(const metal_surface_properties host) const -> metal_surface_properties {
    return with<&metal_surface_properties::base,
        &metal_surface_properties::conductor,
        &metal_surface_properties::subsurface,
        &metal_surface_properties::subsurface_radius,
        &metal_surface_properties::roughness,
        &metal_surface_properties::ior>(host, float4(color, 1.0F), float4(color, metalness), float4(color, scattering), float4(free_path, 0.0F), roughness, ior);
}

template <Mixing Kind = Mixing::areal>
static inline auto mixed(const material_constituent first, const material_constituent second, const float share) -> material_constituent {
    const auto between = [&](const auto a, const auto b) { return metal::mix(a, b, share); };
    const auto fourth = [](const float value) { return value * value * (value * value); };
    const auto optical_depth = [](const float3 color) { return metal::log(metal::max(color, FLT_MIN)); };
    return {
        .color = Kind == Mixing::intimate ? metal::exp(between(optical_depth(first.color), optical_depth(second.color))) : between(float3(first.color), float3(second.color)),
        .free_path = between(float3(first.free_path), float3(second.free_path)),
        .scattering = between(first.scattering, second.scattering),
        .roughness = metal::sqrt(metal::sqrt(between(fourth(first.roughness), fourth(second.roughness)))),
        .ior = between(first.ior, second.ior),
        .metalness = between(first.metalness, second.metalness),
        .relief = between(first.relief, second.relief),
        .hardness = between(first.hardness, second.hardness)
    };
}

// --- [MEDIA]

static inline auto partitioned(const float3 first, const float3 second) -> metal::float2x3 {
    const float3 minor = safe_div(metal::min(first, second), first + second);
    const bool3 later = second > first;
    return metal::float2x3(metal::select(1.0F - minor, minor, later), metal::select(minor, 1.0F - minor, later));
}

inline auto material_medium::of(const metal_surface_properties surface) -> material_medium {
    const float3 lost = safe_div(-metal::log(metal::max(surface.transmission.rgb, FLT_MIN)), float3(surface.transmission_depth));
    return {lost * (1.0F - surface.scattering.rgb), lost * surface.scattering.rgb, surface.scattering.a, surface.ior, surface.dispersion};
}

inline auto material_medium::reflecting(const float3 color, const float share, const float thickness, const material_medium host) -> material_medium {
    constexpr float densest = 1.0F - 0x1p-10F;
    const float returned = metal::min(share, densest);
    const float3 turned(returned / ((1.0F - returned) * transport_share * thickness));
    return {float3(host.absorption) + 0.5F * transport_share * turned * kubelka_munk_ratio(color), turned, 0.0F, host.ior, host.dispersion};
}

inline auto material_medium::transmitted(const float distance) const -> float4 {
    const float turned = (1.0F - asymmetry) * metal::dot(float3(scattering), float3(1.0F / 3.0F));
    return metal::exp(-distance * float4(float3(absorption), turned));
}

inline auto material_medium::filling(const metal_surface_properties surface, const float thickness) const -> metal_surface_properties {
    const float3 taken(absorption);
    const float3 turned(scattering);
    const float3 lost = extinction();
    const float3 albedo = partitioned(taken, turned)[1];
    const float reach = depth();
    const auto transport = partitioned(taken, (1.0F - asymmetry) * turned);
    const float3 similarity = metal::sqrt(transport[0]);
    const float3 diffused = transport[1] * (1.0F - shading::van_de_hulst_coefficients.x * similarity) / ((1.0F + similarity) * (1.0F + shading::van_de_hulst_coefficients.y * similarity));
    return with<&metal_surface_properties::transmission,
        &metal_surface_properties::scattering,
        &metal_surface_properties::transmission_depth,
        &metal_surface_properties::subsurface,
        &metal_surface_properties::subsurface_radius,
        &metal_surface_properties::ior,
        &metal_surface_properties::dispersion,
        &metal_surface_properties::thickness>(surface,
        float4(metal::exp(-lost * reach), transmitted(thickness).a),
        float4(albedo, asymmetry),
        reach,
        float4(diffused, 1.0F),
        float4(safe_div(float3(1.0F), lost), asymmetry),
        ior,
        dispersion,
        thickness);
}

static inline auto mixed(const material_medium first, const material_medium second, const float share) -> material_medium {
    const float2 turned(metal::dot(float3(first.scattering), float3(1.0F - share)), metal::dot(float3(second.scattering), float3(share)));
    return {
        metal::mix(float3(first.absorption), float3(second.absorption), share),
        metal::mix(float3(first.scattering), float3(second.scattering), share),
        safe_div(metal::dot(turned, float2(first.asymmetry, second.asymmetry)), turned.x + turned.y),
        metal::mix(first.ior, second.ior, share),
        metal::mix(first.dispersion, second.dispersion, share)
    };
}

// --- [DEPTH]

struct Depth_reading {
    material_constituent body MEANING("Constituent at the face, in the color light leaves with after its way through what lies beneath");
    material_medium medium MEANING("Mean of what light passes on its way through the whole thickness");
};

template <typename Below>
static inline auto read_through(const material_constituent face, const float3 inward, const float thickness, const float pixel, const Below below) -> Depth_reading {
    constexpr uint slices = 4U;
    constexpr float reached = 3.0F;

    struct Light {
        float3 returned;
        float3 absorbed;
        float3 turned;
    };

    const float reach = metal::max(metal::min(thickness > 0.0F ? thickness : INFINITY, reached * metal::dot(float3(face.free_path), float3(1.0F / 3.0F))), FLT_EPSILON);
    const uint count = reach > pixel ? slices : 1U;
    const auto edge = [&](const uint slice) {
        const float share = float(slice) / float(count);
        return reach * share * share;
    };
    const Light light = fold(Steps<slices>(count), Light{}, [&](const uint index, const Light after) {
        const uint slice = count - 1U - index;
        const float2 span(edge(slice), edge(slice + 1U));
        const float middle = 0.5F * (span.x + span.y);
        const material_constituent matter = slice > 0U ? below(inward * middle, middle) : face;
        const float3 passage = (span.y - span.x) / metal::max(float3(matter.free_path), FLT_EPSILON);
        const float3 albedo = shading::scattering_albedo(float3(matter.color), 0.0F);
        const float3 turned = passage * albedo;
        const float3 returning = transport_share * turned;
        const float3 ground = index > 0U ? after.returned : float3(matter.color);
        return Light{kubelka_munk_reflectance(returning * kubelka_munk_ratio(float3(matter.color)), returning, ground), after.absorbed + passage * (1.0F - albedo), after.turned + turned};
    });
    return {
        with<&material_constituent::color>(face, packed_float3(count > 1U ? light.returned : float3(face.color))),
        {packed_float3(light.absorbed / reach), packed_float3(light.turned / reach), 0.0F, face.ior, 0.0F}
    };
}

// --- [SURFACES]

static inline auto recolored(const metal_surface_properties surface, const float3 color, const float smoothing = 0.0F) -> metal_surface_properties {
    const float3 kept = metal::saturate(color);
    return with<&metal_surface_properties::base, &metal_surface_properties::subsurface, &metal_surface_properties::roughness>(
        surface, float4(kept, surface.base.a), float4(kept, surface.subsurface.a), metal::saturate(surface.roughness * (1.0F - smoothing)));
}

static inline auto tinted(const float3 color, const float3 tint) -> float3 {
    constexpr float palest = 0.98F;
    const float3 held = metal::min(color, palest);
    return kubelka_munk_reflectance(kubelka_munk_ratio(held) * metal::powr(tint, (held + 1.0F) / (held - 1.0F)), float3(1.0F));
}

static inline auto beneath(const metal_surface_properties host, const float3 color) -> metal_surface_properties {
    return with<&metal_surface_properties::base, &metal_surface_properties::conductor, &metal_surface_properties::transmission, &metal_surface_properties::subsurface>(
        host, float4(color, 1.0F), float4(host.conductor.rgb, 0.0F), float4(host.transmission.rgb, 0.0F), float4(host.subsurface.rgb, 0.0F));
}

static inline auto overlaid(const metal_surface_properties bed, const float3 passed, const float index, const float roughness, const float depth) -> metal_surface_properties {
    const float4 seen(passed * metal::mix(float3(1.0F), bed.coat.rgb, bed.coat.a), 1.0F);
    return with<&metal_surface_properties::coat,
        &metal_surface_properties::coat_ior,
        &metal_surface_properties::coat_roughness,
        &metal_surface_properties::coat_anisotropy,
        &metal_surface_properties::coat_darkening,
        &metal_surface_properties::coat_thickness>(bed, seen, index, roughness, float2(0.0F), 1.0F, depth);
}

static inline auto metallic_beneath(const metal_surface_properties host, const float3 reflectance, const float roughness, const float depth) -> metal_surface_properties {
    const auto conducting = with<&metal_surface_properties::conductor, &metal_surface_properties::edge, &metal_surface_properties::roughness>(
        beneath(host, float3(1.0F)), float4(reflectance, 1.0F), float3(1.0F), roughness);
    return depth > 0.0F ? overlaid(conducting, material_medium::of(host).transmitted(2.0F * depth * host.thickness).rgb, host.ior, host.roughness, 0.0F) : conducting;
}

// --- [FORMER_NAMES]

static inline auto stated(const material_constituent part) -> bool { return part.stated(); }

static inline auto stated(const material_constituent part, const material_constituent otherwise) -> material_constituent { return part.stated() ? part : otherwise; }

static inline auto surfaced(const material_constituent made, const metal_surface_properties host = dielectric_surface()) -> metal_surface_properties { return made.surface(host); }

static inline auto mingled(const material_constituent first, const material_constituent second, const float share) -> material_constituent { return mixed<Mixing::intimate>(first, second, share); }

static inline auto retoned(const metal_surface_properties surface, const float tone, const float smoothing = 0.0F) -> metal_surface_properties {
    return recolored(surface, surface.base.rgb * tone, smoothing);
}

static inline auto matte(const metal_surface_properties surface, const float roughness) -> metal_surface_properties { return with<&metal_surface_properties::roughness>(surface, roughness); }

static inline auto medium_in(const metal_surface_properties surface) -> material_medium { return material_medium::of(surface); }

static inline auto absorbed(const material_medium medium, const float distance) -> float4 { return medium.transmitted(distance); }

static inline auto filled(const metal_surface_properties surface, const material_medium medium, const float thickness) -> metal_surface_properties { return medium.filling(surface, thickness); }

#endif
