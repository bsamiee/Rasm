#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/stage.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float opaque_extinction = 0x1p16F;
constexpr constant float clearest_extinction = 1.0e-3F;
constexpr constant float least_share = 1.0F / 256.0F;
constexpr constant float palest_reflectance = 0.98F;
constexpr constant float slightest_light = 0x1p-10F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(color) material_constituent {
    packed_float3 color REFLECTANCE("Color of a piece too deep to see through, or of a metal, linear Rec.709");
    packed_float3 transmission COLOR("Color light keeps on its way through the transmission depth, its faces left out");
    packed_float3 reflection COLOR("Color a piece as thick as that depth sends back over black, its faces left out, 0 throughout where nobody measured it. It then takes the place of the color");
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
    auto toned(const float3 tint) const -> material_constituent;
    auto pigmented(const metal_colorant_rows pigments) const -> material_constituent;

    auto matter() const -> shading::Medium<> {
        return shading::extinguishing(1.0F / metal::max(float3(free_path), FLT_EPSILON), shading::scattering_albedo(float3(color), asymmetry)).reduced(asymmetry);
    }

    auto matching(const shading::Sheet light, const float thickness, const float3 path) const -> material_constituent;
    auto extinction() const -> float3;
    auto transmitted(const float distance) const -> float4;
    auto filling(const metal_surface_properties host, const float thickness) const -> metal_surface_properties;
    auto surface(const metal_surface_properties host = dielectric_surface()) const -> metal_surface_properties;
    auto hiding(const float depth) const -> float;
    auto over(const metal_surface_properties bed, const float depth, const float polish) const -> metal_surface_properties;

    auto resistance(const Dual<2> beneath) const -> Dual<2> { return hardness > 0.0F ? Dual<2>(hardness) : beneath; }
#endif
} material_constituent;

static_assert(sizeof(material_constituent) == 100U && alignof(material_constituent) == 4U);

#ifdef __METAL_VERSION__

struct Slab_light {
    shading::Sheet diffuse MEANING("Light the body turned at least once") = {float3(0.0F), float3(0.0F)};
    float3 traveled MEANING("Free path by the light sent back") = 0.0F;
    float turned = 0.0F;
    float3 collimated MEANING("Light that crosses unturned") = 0.0F;
    float3 veiled MEANING("Scattering by the light that crosses unturned") = 0.0F;
    float unturned = 0.0F;

    static auto of(const material_constituent solved, const float thickness) -> Slab_light;

    auto matched(const material_constituent body, const float thickness) const -> material_constituent;

    friend auto operator+(const Slab_light a, const Slab_light b) -> Slab_light {
        return {a.diffuse + b.diffuse, a.traveled + b.traveled, a.turned + b.turned, a.collimated + b.collimated, a.veiled + b.veiled, a.unturned + b.unturned};
    }

    friend auto operator*(const Slab_light a, const float share) -> Slab_light {
        return {a.diffuse * share, a.traveled * share, a.turned * share, a.collimated * share, a.veiled * share, a.unturned * share};
    }
};

struct Constituent_mixture {
    float thickness MEANING("Thickness of the piece, which settles what its patches let through, 0 where no light leaves its back") = 0.0F;
    Slab_light patches = {};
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

struct Constituent_face {
    Dual<2> rise MEANING("Meters it stands above the face it is laid on") = 0.0F;
    Dual<2> edge MEANING("Meters to its border, negative inside") = -FLT_MAX;
    float breadth MEANING("Meters its grain is wide") = INFINITY;
    float opacity MEANING("Share of what lies behind it hides") = 1.0F;
    Dual<2> hardness MEANING("Mohs over 10 with the variance a pixel hides, that of the substance where 0") = 0.0F;
};

struct Constituent_stack {
    Constituent_mixture light = {};
    Dual<2> exposed MEANING("Share of the face nothing covers yet") = 1.0F;
    Dual<2> rise = 0.0F;
    Dual<2> hardness = 0.0F;
    Dual<2> unstated MEANING("Share of the face whose substance states no hardness") = 0.0F;
    float3 stain MEANING("Tint of whatever is met next") = 1.0F;
    float foremost = 0.0F;
    Dual<2> edge = -FLT_MAX;
    float breadth = INFINITY;

    auto shown() const -> float { return 1.0F - light.share; }

    auto open() const -> bool { return shown() > least_share; }

    auto constituent() const -> material_constituent { return light.settled(1.0F); }

    auto stained(const float3 tint) const -> Constituent_stack { return with<&Constituent_stack::stain>(*this, stain * tint); }

    auto over(const material_constituent part, const Dual<2> area, const Constituent_face face = {}) const -> Constituent_stack;

    auto laid(const Surface_state held, const uint kind) const -> Surface_state;
};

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

    auto behind(const float3 color, const float share, const float at) const -> Embedded_body { return over({float4(color, 1.0F), at}, metal::saturate(share)); }

    auto over(const Embedded_body next, const float seen) const -> Embedded_body {
        const float left = (1.0F - light.a) * seen;
        return {metal::fma(float4(left), next.light, light), metal::fma(left, next.depth, depth)};
    }

    auto seen_in(const Surface_state held, const uint kind) const -> Surface_state;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MEASUREMENTS]

static inline auto dyeing(const float3 color, const float3 tint) -> float3 {
    const float3 held = metal::min(color, palest_reflectance);
    return metal::powr(metal::max(tint, slightest_light), (held + 1.0F) / (held - 1.0F));
}

static inline auto tinted(const float3 color, const float3 tint) -> float3 {
    return metal::select(metal::max(reflectance_scaled(metal::min(color, palest_reflectance), dyeing(color, tint)), 0.0F), float3(0.0F), color <= 0.0F);
}

[[gnu::always_inline]] inline auto material_constituent::solved() const -> material_constituent {
    constexpr float whitest = 1.0F - 0x1p-10F;
    constexpr float resolution = 1.0F + 0x1p-20F;
    const float3 absorbed(absorption);
    const float3 scattered(scattering);
    const float3 path(free_path);
    const float3 passed(transmission);
    const bool crossed = transmission_depth > 0.0F;
    const bool weighed = crossed && metal::any(float3(reflection) > 0.0F);
    const auto piece = [&] {
        return weighed ? shading::medium_of(shading::Sheet{float3(reflection), passed}, transmission_depth, asymmetry)
                       : shading::medium_of(metal::min(float3(color), whitest), passed, transmission_depth, asymmetry);
    };
    const auto slab = crossed ? piece() : shading::Medium<>{};
    const float3 returned = weighed ? slab.reduced(asymmetry).color() : float3(color);
    const bool seen = metal::any(returned > 0.0F);
    const bool absorbing = metal::any(absorbed > 0.0F);
    const bool turning = metal::any(scattered > 0.0F);
    const bool walked = metal::any(path > 0.0F);
    const float3 albedo = shading::scattering_albedo(metal::min(returned, whitest), asymmetry);
    const float3 lost = crossed ? slab.extinction() : walked ? safe_div(float3(1.0F), path, float3(opaque_extinction)) : float3(seen ? opaque_extinction : 0.0F);
    const auto remaining = [&](const float3 known) { return metal::max(lost - resolution * metal::max(known, clearest_extinction), 0.0F); };
    const float3 taken = absorbing ? absorbed : !turning ? lost * (1.0F - albedo) : seen ? safe_div(scattered * (1.0F - albedo), albedo, float3(opaque_extinction)) : remaining(scattered);
    const float3 turned = turning ? scattered : !absorbing ? lost * albedo : seen ? absorbed * albedo / metal::max(1.0F - albedo, 1.0F - whitest) : remaining(absorbed);
    const float3 whole = taken + turned;
    const auto deep = [&] { return shading::Medium{taken, turned}.reduced(asymmetry).color(); };
    return with<&material_constituent::color,
        &material_constituent::transmission_depth,
        &material_constituent::free_path,
        &material_constituent::absorption,
        &material_constituent::scattering,
        &material_constituent::ior>(*this, seen ? returned : deep(), 0.0F, walked ? path : 1.0F / metal::max(whole, clearest_extinction), taken, turned, index());
}

inline auto material_constituent::toned(const float3 tint) const -> material_constituent {
    const material_constituent body = solved();
    const float3 absorbed = float3(body.absorption) * dyeing(float3(body.color), tint);
    return with<&material_constituent::color, &material_constituent::free_path, &material_constituent::absorption>(
        body, tinted(float3(body.color), tint), 1.0F / metal::max(absorbed + float3(body.scattering), clearest_extinction), absorbed);
}

inline auto material_constituent::pigmented(const metal_colorant_rows pigments) const -> material_constituent {
    const Steps<field_rows_limit> kinds(pigments.count);
    const float solids = fold(kinds, 0.0F, [&](const uint index, const float held) { return held + pigments.first[index].share; });
    const auto stirred = [&] {
        const material_constituent clean = solved();
        const auto body = shading::Medium{float3(clean.absorption), float3(clean.scattering)}.reduced(clean.asymmetry);
        const float3 deep = body.color();
        const float3 hidden = 1.0F - saunderson_internal(deep, clean.ior);
        const float3 lost = 0.5F * body.attenuation() * metal::mix(float3(1.0F), deep, mean_dielectric_fresnel(1.0F / clean.ior)) * hidden * hidden;
        const auto banded = [](const float3 rate) { return Band_spectrum::reflecting(shading::two_stream_scattering * rate).mapped([](const float4 band) { return metal::max(band, 0.0F); }); };
        const Pigment plain{banded(lost), banded(body.scattering)};
        const Pigment whole =
            fold(kinds, plain * metal::max(1.0F - solids, 0.0F), [&](const uint index, const Pigment held) { return held + Pigment::from(pigments.first[index], clean.ior, solids); });
        const float3 color = whole.opaque().mapped([&](const float4 within) { return saunderson_external(within, clean.ior); }).color();
        const float3 turned = metal::max(whole.scattering.color(), 0.0F) / shading::two_stream_scattering;
        const float3 absorbed = metal::any(turned > 0.0F) ? float3(0.0F) : (1.0F - solids) * float3(clean.absorption);
        return with<&material_constituent::color, &material_constituent::free_path, &material_constituent::absorption, &material_constituent::scattering, &material_constituent::asymmetry>(
            clean, metal::saturate(color), float3(0.0F), absorbed, turned, 0.0F);
    };
    return solids > 0.0F ? stirred() : *this;
}

inline auto material_constituent::matching(const shading::Sheet light, const float thickness, const float3 path) const -> material_constituent {
    constexpr float faintest = 0x1p-14F;
    const auto body = shading::medium_of(light, metal::max(thickness, FLT_EPSILON), asymmetry);
    const bool3 crossed = light.transmitted > (thickness > 0.0F ? faintest : INFINITY);
    return with<&material_constituent::color, &material_constituent::free_path>(
        *this, metal::select(light.reflected, body.reduced(asymmetry).color(), crossed), metal::select(path, 1.0F / metal::max(body.extinction(), clearest_extinction), crossed));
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

[[gnu::always_inline]] inline auto Slab_light::of(const material_constituent solved, const float thickness) -> Slab_light {
    const float3 path(solved.free_path);
    const float3 scattered(solved.scattering);
    const auto crossed = [&] {
        const float unturned = metal::exp(-thickness * (1.0F - solved.asymmetry) * metal::dot(scattered, float3(1.0F / 3.0F)));
        const float turned = 1.0F - unturned + slightest_light;
        const auto light = solved.matter().sheet(thickness);
        return Slab_light{
            light * turned, turned * (light.reflected + slightest_light) * path, turned, unturned * metal::exp(-thickness * (float3(solved.absorption) + scattered)), unturned * scattered, unturned
        };
    };
    const float3 color(solved.color);
    return thickness > 0.0F ? crossed() : Slab_light{.diffuse = {color, float3(0.0F)}, .traveled = (color + slightest_light) * path, .turned = 1.0F};
}

[[gnu::always_inline]] inline auto Slab_light::matched(const material_constituent body, const float thickness) const -> material_constituent {
    const auto cloud = body.matching(diffuse * float3(safe_div(1.0F, turned)), thickness, safe_div(traveled, diffuse.reflected + slightest_light * turned));
    const float reduced = 1.0F - body.asymmetry;
    const auto crossed = [&]() -> metal::float2x3 {
        const float3 hue = safe_div(veiled, float3(metal::dot(veiled, float3(1.0F / 3.0F))), float3(1.0F));
        const float3 lost = -metal::log(metal::max(collimated, FLT_MIN));
        const float3 most = lost / (reduced + hue);
        const float scattered = metal::min(-metal::log(metal::max(unturned, FLT_MIN)) / reduced, metal::min3(most.x, most.y, most.z));
        return {metal::max((lost - scattered * (reduced + hue)) / thickness, clearest_extinction), metal::max(scattered * hue / thickness, clearest_extinction)};
    };
    const auto losses = thickness > 0.0F ? crossed() : metal::float2x3(0.0F);
    return with<&material_constituent::absorption, &material_constituent::scattering>(cloud, losses[0], losses[1]);
}

[[gnu::always_inline]] inline auto Constituent_mixture::joined(const material_constituent part, const float amount) const -> Constituent_mixture {
    const material_constituent body = part.solved();
    const float3 scattered = amount * float3(body.scattering);
    return {
        .thickness = thickness,
        .patches = patches + Slab_light::of(body, thickness) * amount,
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
    const float scale = safe_div(1.0F, share);
    const float3 mean = scale * bulk;
    const material_constituent stirred{
        .absorption = scale * absorbed,
        .scattering = scale * turned,
        .asymmetry = safe_div(forward, metal::dot(turned, float3(1.0F))),
        .ior = mean.x,
        .dispersion = mean.y,
        .metalness = mean.z,
        .roughness = variance_roughness(scale * variance),
        .hardness = safe_div(firm.x, firm.y)
    };
    const auto parted = [&] {
        const Slab_light apart = patches * (scale * segregation);
        return (segregation < 1.0F ? apart + Slab_light::of(stirred.solved(), thickness) * (1.0F - segregation) : apart).matched(stirred, thickness);
    };
    return segregation > 0.0F ? parted() : stirred;
}

[[gnu::always_inline]] static inline auto mixed(const material_constituent first, const material_constituent second, const float share) -> material_constituent {
    return share <= 0.0F ? first : share >= 1.0F ? second : Constituent_mixture{}.joined(first, 1.0F - share).joined(second, share).settled(0.0F);
}

template <typename Below>
[[gnu::always_inline]] static inline auto read_through(const material_constituent face, const float3 inward, const float thickness, const float pixel, const Below below) -> material_constituent {
    constexpr uint slices = 4U;
    constexpr float reached = 3.0F;

    struct Light {
        shading::Sheet seen;
        Constituent_mixture body;
    };

    const material_constituent front = face.solved();
    const float reach = thickness > 0.0F ? thickness : metal::max(reached * metal::dot(float3(front.free_path), float3(1.0F / 3.0F)), FLT_EPSILON);
    const uint count = reach > pixel ? slices : 1U;
    const float clouded = 1.0F - front.transmitted(reach).a;
    const auto edge = [&](const uint slice) {
        const float share = float(slice) / float(count);
        return reach * share * metal::mix(1.0F, share, clouded);
    };
    const auto layered = [&] {
        const Light light = fold(Steps<slices>(count), Light{}, [&](const uint index, const Light after) {
            const uint slice = count - 1U - index;
            const float2 span(edge(slice), edge(slice + 1U));
            const float middle = 0.5F * (span.x + span.y);
            const float width = span.y - span.x;
            const material_constituent found = slice > 0U || thickness > 0.0F ? below(inward * middle, middle, width).solved() : front;
            const auto own = index > 0U || thickness > 0.0F ? found.matter().sheet(width) : shading::Sheet{float3(found.color), float3(0.0F)};
            return Light{index > 0U ? laid_over(own, after.seen) : own, after.body.joined(found, width)};
        });
        const material_constituent mean = light.body.settled(0.0F);
        return with<&material_constituent::absorption, &material_constituent::scattering, &material_constituent::asymmetry>(front, mean.absorption, mean.scattering, mean.asymmetry)
            .matching(light.seen, thickness, float3(front.free_path));
    };
    return count > 1U ? layered() : front;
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
    const float forward = surface.subsurface_radius.a;
    const float3 shortened = safe_div(shading::scattering_albedo(kept, forward), shading::scattering_albedo(surface.subsurface.rgb, forward), float3(1.0F));
    const auto body = with<&metal_surface_properties::base, &metal_surface_properties::subsurface, &metal_surface_properties::subsurface_radius, &metal_surface_properties::roughness>(
        surface, float4(kept, surface.base.a), float4(kept, surface.subsurface.a), float4(surface.subsurface_radius.rgb * shortened, forward), metal::saturate(surface.roughness * (1.0F - smoothing)));
    const auto cleared = [&] {
        const float3 dyed = kubelka_munk_ratio(kept) / kubelka_munk_ratio(metal::min(surface.base.rgb, palest_reflectance));
        const float3 loss = metal::mix(dyed, float3(1.0F), surface.scattering.rgb);
        return with<&metal_surface_properties::transmission, &metal_surface_properties::scattering>(
            body, float4(metal::powr(metal::max(surface.transmission.rgb, FLT_MIN), loss), surface.transmission.a), float4(safe_div(surface.scattering.rgb, loss), surface.scattering.a));
    };
    return surface.transmission.a > 0.0F ? cleared() : body;
}

[[gnu::always_inline]] static inline auto recolored(const metal_surface_properties surface, const Band_spectrum reflected, const float smoothing = 0.0F) -> metal_surface_properties {
    return with<&metal_surface_properties::metamerism>(recolored(surface, reflected.color(), smoothing), reflected.metamerism());
}

[[gnu::always_inline]] static inline auto sheeted(const metal_surface_properties body) -> metal_surface_properties {
    const auto flesh = material_constituent{.color = body.subsurface.rgb, .free_path = body.subsurface_radius.rgb, .asymmetry = body.subsurface_radius.a}.matter();
    const shading::Sheet covered{body.base.rgb * (body.base.a * (1.0F - body.subsurface.a)), float3(0.0F)};
    const auto light = flesh.sheet(body.thickness > 0.0F ? body.thickness : INFINITY) * float3(body.subsurface.a) + covered;
    return shading::lit_through(with<&metal_surface_properties::thin_wall>(body, 1.0F), light);
}

[[gnu::always_inline]] static inline auto beneath(const metal_surface_properties host, const float3 color) -> metal_surface_properties {
    return with<&metal_surface_properties::base,
        &metal_surface_properties::conductor,
        &metal_surface_properties::transmission,
        &metal_surface_properties::subsurface,
        &metal_surface_properties::metamerism>(host, float4(color, 1.0F), float4(host.conductor.rgb, 0.0F), float4(host.transmission.rgb, 0.0F), float4(host.subsurface.rgb, 0.0F), float4(0.0F));
}

[[gnu::always_inline]] static inline auto beneath(const metal_surface_properties host, const Band_spectrum reflected) -> metal_surface_properties {
    return with<&metal_surface_properties::metamerism>(beneath(host, reflected.color()), reflected.metamerism());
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

MEANING("Share of the light of a deep piece that a layer of a solved substance already sends back") inline auto material_constituent::hiding(const float depth) const -> float {
    return metal::dot(safe_div(matter().sheet(depth).reflected, float3(color)), float3(1.0F / 3.0F));
}

MEANING("Lies over a face that lets no light through, as a varnish, a film of water or a pane laid on it") [[gnu::always_inline]] inline auto material_constituent::over(
    const metal_surface_properties bed, const float depth, const float polish) const -> metal_surface_properties {
    const material_constituent body = solved();
    const float index = refractive_index(body.ior, body.dispersion)({float4(photopic_wavelength), 0.0F}).x;
    const auto seen = [&](const metal_surface_properties below, const float3 passed) { return overlaid(below, passed, index, polish, depth); };
    return phase_mixed(seen(bed, body.transmitted(2.0F * depth).rgb), seen(dielectric_surface(float3(body.color), 1.0F), float3(1.0F)), body.hiding(depth));
}

template <typename Absorption>
static inline auto redyed(const Surface_state held, const Absorption absorption) -> Surface_state {
    return held.with<&Surface_state::surface>(shading::repigmented(held.surface, [&](const Pigment own) {
        const Band_spectrum ratio = own.absorption.mapped(own.scattering, [](const float4 absorbed, const float4 turned) { return safe_div(absorbed, turned); });
        return Pigment{absorption(ratio) * own.scattering, own.scattering};
    }));
}

// --- [STACKS]

[[gnu::always_inline]] inline auto Constituent_stack::over(const material_constituent part, const Dual<2> area, const Constituent_face face) const -> Constituent_stack {
    const Dual<2> covered = saturate(area);
    const Dual<2> visible = exposed * covered;
    const Dual<2> resistance = face.hardness.value > 0.0F ? face.hardness : Dual<2>(part.hardness);
    const bool nearest = visible.value > foremost;
    return {
        .light = light.joined(metal::any(stain != 1.0F) ? part.toned(stain) : part, shown() * covered.value * face.opacity),
        .exposed = exposed * (1.0F - covered),
        .rise = rise + visible * face.rise,
        .hardness = hardness + visible * resistance,
        .unstated = resistance.value > 0.0F ? unstated : unstated + visible,
        .stain = stain,
        .foremost = metal::max(foremost, visible.value),
        .edge = nearest ? face.edge : edge,
        .breadth = nearest ? face.breadth : breadth
    };
}

[[gnu::always_inline]] inline auto Constituent_stack::laid(const Surface_state held, const uint kind) const -> Surface_state {
    return held
        .with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::hardness, &Surface_state::constituent_edge, &Surface_state::constituent_breadth>(
            constituent().surface(held.surface), kind, hardness + unstated * held.hardness, edge, breadth)
        .raised(rise);
}

// --- [EMBEDDED_BODIES]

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

[[gnu::always_inline]] static inline auto immersed(const Surface_state held, const metal_surface_properties body, const Clear_matter matter, const float depth, const Dual<2> share, const uint kind)
    -> Surface_state {
    const auto seen = depth > 0.0F ? overlaid(body, matter.medium.transmitted(2.0F * depth).rgb, matter.medium.ior, matter.roughness, depth) : body;
    return held.replaced(seen, share, kind).with<&Surface_state::height>(select(held.height, held.coat - depth, share.value > 0.5F));
}

[[gnu::always_inline]] static inline auto immersed(const Surface_state held, const float3 color, const Clear_matter matter, const float depth, const Dual<2> share, const uint kind) -> Surface_state {
    constexpr float alike = 0x1p-12F;
    const bool own = metal::abs(held.surface.coat_ior - matter.medium.ior) < alike;
    const auto bare = own ? with<&metal_surface_properties::coat>(held.surface, float4(1.0F, 1.0F, 1.0F, 0.0F)) : held.surface;
    return immersed(held, beneath(bare, color), matter, depth, share, kind);
}

[[gnu::always_inline]] inline auto Embedded_body::seen_in(const Surface_state held, const uint kind) const -> Surface_state {
    const auto submerged_body = [&] {
        const Clear_matter host = Clear_matter::of(held.surface);
        const float below = depth / light.a;
        return immersed(held, light.rgb / light.a, host, below, light.a * host.medium.transmitted(2.0F * below).a, kind);
    };
    return light.a > 0.0F ? submerged_body() : held;
}

// --- [CLOUDING]

[[gnu::always_inline]] static inline auto turbid(const metal_surface_properties surface, const float3 absorption, const float scattering) -> metal_surface_properties {
    const auto clouded = [&] {
        const float whole = 1.0F + scattering;
        const float passed = surface.transmission.a * metal::exp(-scattering);
        const float clouding = safe_div(surface.transmission.a - passed, 1.0F - passed);
        const Pigment added{Band_spectrum::reflecting(absorption), scattering};
        const Band_spectrum cloud = added.opaque();
        const auto returned = [&](const float3 clean) { return mix((Pigment::from(Band_spectrum::reflecting(clean, surface.metamerism)) + added).opaque(), cloud, clouding); };
        const Band_spectrum face = returned(surface.base.rgb);
        return with<&metal_surface_properties::base,
            &metal_surface_properties::metamerism,
            &metal_surface_properties::subsurface,
            &metal_surface_properties::subsurface_radius,
            &metal_surface_properties::transmission>(surface,
            float4(face.color(), surface.base.a),
            face.metamerism(),
            float4(returned(surface.subsurface.rgb).color(), surface.subsurface.a * (1.0F - clouding)),
            float4(surface.subsurface_radius.xyz / whole, surface.subsurface_radius.w),
            float4(surface.transmission.rgb * metal::exp(-absorption), passed));
    };
    return scattering > 0.0F || metal::any(absorption > 0.0F) ? clouded() : surface;
}

#endif
