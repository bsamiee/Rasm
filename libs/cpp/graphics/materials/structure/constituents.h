#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/diffuse.h"
#include "graphics/shading/surfaces/properties.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float opaque_extinction = 0x1p16F;
constexpr constant float clearest_extinction = 1.0e-3F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_constituent {
    packed_float3 color COLOR("Color of a piece too deep to see through, or of a metal, linear Rec.709");
    packed_float3 transmission COLOR("Color light keeps on its way through the transmission depth, its faces left out");
    float transmission_depth PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of that way, 0 where nobody measured one") USUAL(0.001F, 0.05F);
    packed_float3 free_path PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Mean distance light goes before it is absorbed or turned aside, per channel, 0 where nobody measured one")
        USUAL(0.0F, 0.005F);
    packed_float3 absorption PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light the body absorbs, per channel, 0 throughout where it follows from the other measurements")
        USUAL(0.0F, 200.0F);
    packed_float3 scattering PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light the body turns aside, per channel, 0 throughout where it follows from the other measurements")
        USUAL(0.0F, 5000.0F);
    float asymmetry PARAMETER(parameter_unit_one, -0.99F, 0.99F, "Mean cosine of that turn, 0 for a scattering given as reduced");
    float ior PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Index of refraction, 0 taken as the 1.5 of most minerals and binders") USUAL(1.3F, 1.8F);
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Reciprocal of the Abbe number") USUAL(0.0F, 0.04F);
    float metalness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the constituent that conducts");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its own face at the finest polish it takes");
    float hardness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mohs over 10, 0 keeping the hardness of the surface beneath") USUAL(0.15F, 0.75F);
#ifdef __METAL_VERSION__
    static auto of(const metal_surface_properties surface) -> material_constituent;

    auto stated() const -> bool { return ior > 0.0F || metal::any(float3(color) + float3(transmission) + float3(absorption) + float3(scattering) > 0.0F); }

    auto index() const -> float { return ior > 0.0F ? ior : float(metal_surface_properties_dielectric.ior); }

    auto solved() const -> material_constituent;
    auto attenuating(const float3 absorbed, const float3 scattered, const float forward) const -> material_constituent;
    auto extinction() const -> float3;
    auto transmitted(const float distance) const -> float4;
    auto filling(const metal_surface_properties host, const float thickness) const -> metal_surface_properties;
    auto surface(const metal_surface_properties host = dielectric_surface()) const -> metal_surface_properties;

    auto resistance(const Dual<2> beneath) const -> Dual<2> { return hardness > 0.0F ? Dual<2>(hardness) : beneath; }
#endif
} material_constituent;

static_assert(sizeof(material_constituent) == 88U && alignof(material_constituent) == 4U);

#ifdef __METAL_VERSION__

enum class Mixing : uint { areal, intimate };

struct Constituent_mixture {
    float3 returned = 0.0F;
    float3 traveled MEANING("Free path by the light that comes back from it") = 0.0F;
    float3 path = 0.0F;
    float3 absorbed = 0.0F;
    float3 turned = 0.0F;
    float forward = 0.0F;
    float3 bulk MEANING("Index, dispersion and metalness") = 0.0F;
    float variance MEANING("Fourth power of roughness") = 0.0F;
    float2 firm MEANING("Hardness, and the share that states one") = 0.0F;
    float share MEANING("Settled at a segregation of 0 the parts lie finer than light travels, at 1 as patches that each send their own light back") = 0.0F;

    auto joined(const material_constituent part, const float amount) const -> Constituent_mixture;
    auto settled(const float segregation) const -> material_constituent;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MEASUREMENTS]

[[gnu::always_inline]] inline auto material_constituent::solved() const -> material_constituent {
    constexpr float whitest = 1.0F - 0x1p-10F;
    constexpr float resolution = 1.0F + 0x1p-20F;
    const float3 returned(color);
    const float3 absorbed(absorption);
    const float3 scattered(scattering);
    const float3 path(free_path);
    const bool seen = metal::any(returned > 0.0F);
    const bool absorbing = metal::any(absorbed > 0.0F);
    const bool turning = metal::any(scattered > 0.0F);
    const bool walked = metal::any(path > 0.0F);
    const float3 body = metal::min(returned, whitest);
    const float3 albedo = shading::scattering_albedo(body, asymmetry);
    const float3 lost = transmission_depth > 0.0F ? shading::Scattering_body::through(body, float3(transmission), transmission_depth, asymmetry).extinction
                        : walked                  ? safe_div(float3(1.0F), path, float3(opaque_extinction))
                                                  : float3(seen ? opaque_extinction : 0.0F);
    const auto remaining = [&](const float3 known) { return metal::max(lost - resolution * metal::max(known, clearest_extinction), 0.0F); };
    const float3 taken = absorbing ? absorbed : !turning ? lost * (1.0F - albedo) : seen ? safe_div(scattered * (1.0F - albedo), albedo, float3(opaque_extinction)) : remaining(scattered);
    const float3 turned = turning ? scattered : !absorbing ? lost * albedo : seen ? absorbed * albedo / metal::max(1.0F - albedo, 1.0F - whitest) : remaining(absorbed);
    const float3 whole = taken + turned;
    const auto deep = [&] { return shading::Scattering_body{whole, safe_div(turned, whole), asymmetry}.color(); };
    return with<&material_constituent::color,
        &material_constituent::transmission_depth,
        &material_constituent::free_path,
        &material_constituent::absorption,
        &material_constituent::scattering,
        &material_constituent::ior>(*this, seen ? returned : deep(), 0.0F, walked ? path : 1.0F / metal::max(whole, clearest_extinction), taken, turned, index());
}

inline auto material_constituent::attenuating(const float3 absorbed, const float3 scattered, const float forward) const -> material_constituent {
    return with<&material_constituent::color,
        &material_constituent::transmission_depth,
        &material_constituent::free_path,
        &material_constituent::absorption,
        &material_constituent::scattering,
        &material_constituent::asymmetry>(*this, float3(0.0F), 0.0F, float3(0.0F), absorbed, scattered, forward);
}

inline auto material_constituent::extinction() const -> float3 {
    const material_constituent body = solved();
    return float3(body.absorption) + float3(body.scattering);
}

inline auto material_constituent::transmitted(const float distance) const -> float4 {
    const material_constituent body = solved();
    return metal::exp(-distance * float4(float3(body.absorption), (1.0F - asymmetry) * metal::dot(float3(body.scattering), float3(1.0F / 3.0F))));
}

[[gnu::always_inline]] inline auto material_constituent::of(const metal_surface_properties surface) -> material_constituent {
    const bool clear = surface.transmission.a > 0.0F;
    const float3 lost = clear ? safe_div(-metal::log(metal::max(surface.transmission.rgb, FLT_MIN)), float3(surface.transmission_depth)) : float3(0.0F);
    const float3 body = metal::mix(surface.base.rgb * surface.base.a, surface.subsurface.rgb, surface.subsurface.a);
    return {
        .color = clear ? float3(0.0F) : metal::mix(body, surface.conductor.rgb, surface.conductor.a),
        .free_path = clear ? float3(0.0F) : surface.subsurface_radius.rgb * surface.subsurface.a,
        .absorption = lost * (1.0F - surface.scattering.rgb),
        .scattering = lost * surface.scattering.rgb,
        .asymmetry = clear ? surface.scattering.a : surface.subsurface_radius.a,
        .ior = surface.ior,
        .dispersion = surface.dispersion,
        .metalness = surface.conductor.a,
        .roughness = surface.roughness
    };
}

// --- [MIXTURES]

[[gnu::always_inline]] inline auto Constituent_mixture::joined(const material_constituent part, const float amount) const -> Constituent_mixture {
    const material_constituent body = part.solved();
    const float3 seen = amount * float3(body.color);
    const float3 scattered = amount * float3(body.scattering);
    return {
        .returned = returned + seen,
        .traveled = traveled + seen * float3(body.free_path),
        .path = path + amount * float3(body.free_path),
        .absorbed = absorbed + amount * float3(body.absorption),
        .turned = turned + scattered,
        .forward = forward + body.asymmetry * metal::dot(scattered, float3(1.0F)),
        .bulk = bulk + amount * float3(body.ior, body.dispersion, body.metalness),
        .variance = variance + amount * roughness_variance(body.roughness),
        .firm = firm + (body.hardness > 0.0F ? amount : 0.0F) * float2(body.hardness, 1.0F),
        .share = share + amount
    };
}

[[gnu::always_inline]] inline auto Constituent_mixture::settled(const float segregation) const -> material_constituent {
    const bool even = segregation <= 0.0F;
    const float scale = safe_div(1.0F, share);
    const float3 taken = scale * absorbed;
    const float3 scattered = scale * turned;
    const float3 whole = taken + scattered;
    const float asymmetry = safe_div(forward, metal::dot(turned, float3(1.0F)));
    const float3 mean = scale * bulk;
    const auto between = [&](const float3 fine, const float3 apart) { return even ? fine : metal::mix(fine, apart, segregation); };
    return {
        .color = between(shading::Scattering_body{whole, safe_div(scattered, whole), asymmetry}.color(), scale * returned),
        .free_path = between(1.0F / metal::max(whole, clearest_extinction), safe_div(traveled, returned, scale * path)),
        .absorption = even ? taken : float3(0.0F),
        .scattering = even ? scattered : float3(0.0F),
        .asymmetry = asymmetry,
        .ior = mean.x,
        .dispersion = mean.y,
        .metalness = mean.z,
        .roughness = variance_roughness(scale * variance),
        .hardness = safe_div(firm.x, firm.y)
    };
}

template <Mixing Kind = Mixing::areal>
[[gnu::always_inline]] static inline auto mixed(const material_constituent first, const material_constituent second, const float share) -> material_constituent {
    const auto blended = [&] { return Constituent_mixture{}.joined(first, 1.0F - share).joined(second, share).settled(float(Kind == Mixing::areal)); };
    return share <= 0.0F ? first : share >= 1.0F ? second : blended();
}

template <typename Below>
[[gnu::always_inline]] static inline auto read_through(const material_constituent face, const float3 inward, const float thickness, const float pixel, const Below below) -> material_constituent {
    constexpr uint slices = 4U;
    constexpr float reached = 3.0F;

    struct Light {
        float3 returned;
        float3 absorbed;
        float3 turned;
    };

    const material_constituent front = face.solved();
    const float reach = metal::max(metal::min(thickness > 0.0F ? thickness : INFINITY, reached * metal::dot(float3(front.free_path), float3(1.0F / 3.0F))), FLT_EPSILON);
    const uint count = reach > pixel ? slices : 1U;
    const auto edge = [&](const uint slice) {
        const float share = float(slice) / float(count);
        return reach * share * share;
    };
    const Light light = fold(Steps<slices>(count), Light{}, [&](const uint index, const Light after) {
        const uint slice = count - 1U - index;
        const float2 span(edge(slice), edge(slice + 1U));
        const float middle = 0.5F * (span.x + span.y);
        const material_constituent matter = slice > 0U ? below(inward * middle, middle).solved() : front;
        const float3 absorbed = (span.y - span.x) * float3(matter.absorption);
        const float3 turned = (span.y - span.x) * float3(matter.scattering);
        const float3 returning = shading::two_stream_scattering * (1.0F - matter.asymmetry) * turned;
        const float3 ground = index > 0U ? after.returned : float3(matter.color);
        return Light{kubelka_munk_reflectance(returning * kubelka_munk_ratio(float3(matter.color)), returning, ground), after.absorbed + absorbed, after.turned + turned};
    });
    return with<&material_constituent::color, &material_constituent::absorption, &material_constituent::scattering>(
        front, count > 1U ? light.returned : float3(front.color), light.absorbed / reach, light.turned / reach);
}

// --- [SURFACES]

[[gnu::always_inline]] inline auto material_constituent::filling(const metal_surface_properties host, const float thickness) const -> metal_surface_properties {
    const material_constituent body = solved();
    const float3 scattered(body.scattering);
    const float3 lost = float3(body.absorption) + scattered;
    const float mean = metal::dot(lost, float3(1.0F / 3.0F));
    const float reach = safe_div(1.0F, mean);
    const float straight = thickness > 0.0F ? body.transmitted(thickness).a : float(metal::all(scattered <= 0.0F));
    return with<&metal_surface_properties::base,
        &metal_surface_properties::conductor,
        &metal_surface_properties::transmission,
        &metal_surface_properties::scattering,
        &metal_surface_properties::transmission_depth,
        &metal_surface_properties::subsurface,
        &metal_surface_properties::subsurface_radius,
        &metal_surface_properties::ior,
        &metal_surface_properties::dispersion,
        &metal_surface_properties::metamerism,
        &metal_surface_properties::thickness>(host,
        float4(float3(body.color), 1.0F),
        float4(float3(body.color), metalness),
        float4(metal::exp(-lost * reach), straight),
        float4(safe_div(scattered, lost), asymmetry),
        reach,
        float4(float3(body.color), 1.0F - metal::min(mean / opaque_extinction, 1.0F)),
        float4(float3(body.free_path), asymmetry),
        body.ior,
        dispersion,
        float4(0.0F),
        thickness);
}

[[gnu::always_inline]] inline auto material_constituent::surface(const metal_surface_properties host) const -> metal_surface_properties {
    return with<&metal_surface_properties::roughness>(filling(host, host.thickness), roughness);
}

[[gnu::always_inline]] static inline auto recolored(const metal_surface_properties surface, const float3 color, const float smoothing = 0.0F) -> metal_surface_properties {
    const float3 kept = metal::saturate(color);
    return with<&metal_surface_properties::base, &metal_surface_properties::subsurface, &metal_surface_properties::roughness>(
        surface, float4(kept, surface.base.a), float4(kept, surface.subsurface.a), metal::saturate(surface.roughness * (1.0F - smoothing)));
}

static inline auto tinted(const float3 color, const float3 tint) -> float3 {
    constexpr float palest = 0.98F;
    const float3 held = metal::min(color, palest);
    return kubelka_munk_reflectance(kubelka_munk_ratio(held) * metal::powr(tint, (held + 1.0F) / (held - 1.0F)), float3(1.0F));
}

[[gnu::always_inline]] static inline auto beneath(const metal_surface_properties host, const float3 color) -> metal_surface_properties {
    return with<&metal_surface_properties::base,
        &metal_surface_properties::conductor,
        &metal_surface_properties::transmission,
        &metal_surface_properties::subsurface,
        &metal_surface_properties::metamerism>(host, float4(color, 1.0F), float4(host.conductor.rgb, 0.0F), float4(host.transmission.rgb, 0.0F), float4(host.subsurface.rgb, 0.0F), float4(0.0F));
}

[[gnu::always_inline]] static inline auto overlaid(const metal_surface_properties bed, const float3 passed, const float index, const float roughness, const float depth) -> metal_surface_properties {
    const float4 seen(passed * metal::mix(float3(1.0F), bed.coat.rgb, bed.coat.a), 1.0F);
    return with<&metal_surface_properties::coat,
        &metal_surface_properties::coat_ior,
        &metal_surface_properties::coat_roughness,
        &metal_surface_properties::coat_anisotropy,
        &metal_surface_properties::coat_darkening,
        &metal_surface_properties::coat_thickness>(bed, seen, index, roughness, float2(0.0F), 1.0F, depth);
}

[[gnu::always_inline]] static inline auto metallic_beneath(const metal_surface_properties host, const float3 reflectance, const float roughness, const float depth) -> metal_surface_properties {
    const auto conducting = with<&metal_surface_properties::conductor, &metal_surface_properties::edge, &metal_surface_properties::roughness>(
        beneath(host, float3(1.0F)), float4(reflectance, 1.0F), float3(1.0F), roughness);
    return depth > 0.0F ? overlaid(conducting, material_constituent::of(host).transmitted(2.0F * depth * host.thickness).rgb, host.ior, host.roughness, 0.0F) : conducting;
}

#endif
