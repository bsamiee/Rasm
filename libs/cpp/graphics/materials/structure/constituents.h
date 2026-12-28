#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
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

constexpr constant float least_share = 1.0F / 256.0F;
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
    static constexpr constant float densest = 0x1p16F;
    static constexpr constant float clearest = 1.0e-3F;
    static constexpr constant float palest = 0.98F;

    static auto of(const shading_surface_properties& surface) -> material_constituent;

    static auto path(const float3 lost) -> float3 { return 1.0F / metal::max(lost, clearest); }

    static auto dyeing(const float3 color, const float3 tint) -> float3 {
        const float3 held = metal::min(color, palest);
        return metal::powr(metal::max(tint, 0x1p-10F), (held + 1.0F) / (held - 1.0F));
    }

    auto stated() const -> bool { return ior > 0.0F || metal::any(float3(color) + float3(transmission) + float3(absorption) + float3(scattering) > 0.0F); }

    auto index() const -> float { return ior > 0.0F ? ior : float(shading_surface_properties_dielectric.ior); }

    auto solved() const -> material_constituent;
    auto toned(const float3 tint) const -> material_constituent;
    auto pigmented(const shading_pigment_share_rows pigments) const -> material_constituent;

    auto attenuating(const float3 absorbed, const float3 scattered, const float forward) const -> material_constituent {
        return with<&material_constituent::color,
            &material_constituent::transmission_depth,
            &material_constituent::free_path,
            &material_constituent::absorption,
            &material_constituent::scattering,
            &material_constituent::asymmetry>(*this, float3(0.0F), 0.0F, float3(0.0F), absorbed, scattered, forward);
    }

    MEANING("Share of the light from inside a deep piece that its face keeps in, a fit to followed light. It enters bent toward straight down and goes deeper before it turns, which counts as "
            "kept") auto
    kept() const -> float {
        return 1.0F - metal::powr(index(), -2.66F);
    }

    MEANING("What matter alone sends back and lets through, of a piece measured with its faces") auto bare(const graphics::shading::Sheet seen) const -> graphics::shading::Sheet {
        return seen.faced(kept() / (kept() - 1.0F));
    }

    auto matter() const -> graphics::shading::Medium<> {
        return graphics::shading::extinguishing(1.0F / metal::max(float3(free_path), FLT_EPSILON), graphics::shading::scattering_albedo(bare({float3(color), float3(0.0F)}).reflected, asymmetry))
            .reduced(asymmetry);
    }

    MEANING("The even body whose matter sends back and lets through that light, its color seen through a face that keeps that share in") auto matching(
        const graphics::shading::Sheet& light, const float thickness, const float3 walked, const float share) const -> material_constituent {
        const auto body = graphics::shading::medium_of(light, metal::max(thickness, FLT_EPSILON), asymmetry);
        const bool3 crossed = light.transmitted > (thickness > 0.0F ? 0x1p-14F : INFINITY);
        const float3 deep = metal::select(light.reflected, body.reduced(asymmetry).color(), crossed);
        const auto even = graphics::shading::extinguishing(metal::select(1.0F / metal::max(walked, FLT_EPSILON), body.extinction(), crossed), graphics::shading::scattering_albedo(deep, asymmetry));
        return with<&material_constituent::color, &material_constituent::free_path, &material_constituent::absorption, &material_constituent::scattering>(
            *this, graphics::shading::Sheet{deep, float3(0.0F)}.faced(share).reflected, path(even.extinction()), even.absorption, even.scattering);
    }

    auto clearness(const float thickness) const -> float { return graphics::shading::Medium{float3(absorption), float3(scattering)}.clearness(asymmetry, thickness); }

    MEANING("Light a solved body lets straight on over that way: its color, then the share nothing turned aside") auto transmitted(const float distance) const -> float4 {
        return metal::exp(-distance * float4(float3(absorption), (1.0F - asymmetry) * graphics::shading::channel_mean(float3(scattering))));
    }

    auto filling(const shading_surface_properties host, const float thickness) const -> shading_surface_properties;

    [[gnu::always_inline]] auto surface(const shading_surface_properties host = dielectric_surface()) const -> shading_surface_properties {
        return with<&shading_surface_properties::roughness>(filling(host, host.thickness), roughness);
    }

    MEANING("Light the matter of a solved body and the ground under it send back together, without a face") auto over(const float3 ground, const float depth) const -> float3 {
        return laid_over(matter().sheet(depth), graphics::shading::Sheet{ground, float3(0.0F)}).reflected;
    }

    auto over(const shading_surface_properties bed, const float depth, const float polish) const -> shading_surface_properties;

    auto resistance(const Dual<2> beneath) const -> Dual<2> { return hardness > 0.0F ? Dual<2>(hardness) : beneath; }
#endif
} material_constituent;

static_assert(sizeof(material_constituent) == 100U && alignof(material_constituent) == 4U);

#ifdef __METAL_VERSION__

struct Constituent_mixture {
    static constexpr constant float faintest = 0x1p-10F;

    float thickness MEANING("Thickness of the piece, which settles what its patches let through, 0 where no light leaves its back") = 0.0F;
    graphics::shading::Sheet light MEANING("Light the matter of its patches sends back and lets through, or that their faces show where none leaves the back") = {float3(0.0F), float3(0.0F)};
    float3 traveled MEANING("Free path by the light sent back") = 0.0F;
    float3 absorbed = 0.0F;
    float3 turned = 0.0F;
    float forward = 0.0F;
    float3 bulk MEANING("Index, dispersion and metalness") = 0.0F;
    float variance MEANING("Fourth power of roughness") = 0.0F;
    float2 firm MEANING("Hardness, and the share that states one") = 0.0F;
    float share MEANING("Settled at a segregation of 0 the parts lie finer than light travels, at 1 as patches that each send their own light back") = 0.0F;

    [[gnu::always_inline]] auto joined(const material_constituent part, const float amount) const -> Constituent_mixture {
        return by_reference([&]() __attribute__((always_inline)) -> Constituent_mixture {
            const material_constituent body = part.solved();
            const float3 scattered = amount * float3(body.scattering);
            const auto own = thickness > 0.0F ? body.matter().sheet(thickness) : graphics::shading::Sheet{float3(body.color), float3(0.0F)};
            return {
                .thickness = thickness,
                .light = light + own * float3(amount),
                .traveled = traveled + amount * (own.reflected + faintest) * float3(body.free_path),
                .absorbed = absorbed + amount * float3(body.absorption),
                .turned = turned + scattered,
                .forward = forward + body.asymmetry * metal::dot(scattered, float3(1.0F)),
                .bulk = bulk + amount * float3(body.ior, body.dispersion, body.metalness),
                .variance = variance + amount * roughness_variance(body.roughness),
                .firm = firm + (body.hardness > 0.0F ? amount : 0.0F) * float2(body.hardness, 1.0F),
                .share = share + amount
            };
        });
    }

    auto settled(const float segregation) const -> material_constituent {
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
            const float left = scale * segregation;
            const Constituent_mixture apart{.thickness = thickness, .light = light * float3(left), .traveled = traveled * left};
            const Constituent_mixture whole = segregation < 1.0F ? apart.joined(stirred, 1.0F - segregation) : apart;
            return stirred.matching(thickness > 0.0F ? whole.light : stirred.bare(whole.light), thickness, whole.traveled / (whole.light.reflected + faintest), stirred.kept());
        };
        return segregation > 0.0F ? parted() : stirred;
    }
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

    [[gnu::always_inline]] auto stained(const float3 tint) const -> Constituent_stack { return with<&Constituent_stack::stain>(*this, stain * tint); }

    [[gnu::always_inline]] auto over(const material_constituent part, const Dual<2> area, const Constituent_face face = {}) const -> Constituent_stack {
        return by_reference([&]() __attribute__((always_inline)) -> Constituent_stack {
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
        });
    }

    [[gnu::always_inline]] auto laid(const Surface_state held, const uint kind) const -> Surface_state {
        return held
            .with<&Surface_state::surface,
                &Surface_state::color_ior,
                &Surface_state::soaked,
                &Surface_state::constituent,
                &Surface_state::hardness,
                &Surface_state::constituent_edge,
                &Surface_state::constituent_breadth>(constituent().surface(held.surface), 1.0F, graphics::shading::Soaked_face{}, kind, hardness + unstated * held.hardness, edge, breadth)
            .raised(rise);
    }
};

struct Clear_matter {
    material_constituent medium;
    float thickness;
    float roughness;
    bool laid MEANING("It lies over an opaque body, as the glass of a solar module over its cells");
    float share MEANING("Share of the face light goes in through to leave at the back, the rest an opaque body");

    static auto of(const shading_surface_properties& surface) -> Clear_matter {
        const material_constituent body = material_constituent::of(surface);
        const auto cover = [&] {
            const float3 absorbed = -metal::log(metal::max(surface.coat.rgb, FLT_MIN)) / (2.0F * surface.coat_thickness);
            const auto glass = with<&material_constituent::ior>(body.attenuating(absorbed, float3(0.0F), 0.0F), surface.coat_ior);
            return Clear_matter{glass, surface.coat_thickness, surface.coat_roughness, true, 0.0F};
        };
        const auto entered = [&] {
            return surface.transmission.a > 0.0F ? metal::min(safe_div(surface.transmission.a, body.clearness(surface.thickness), 1.0F), 1.0F) : surface.subsurface.a * (1.0F - surface.thin_wall);
        };
        return surface.transmission.a * surface.thickness <= 0.0F && surface.coat.a * surface.coat_thickness > 0.0F
                   ? cover()
                   : Clear_matter{body, surface.thickness, surface.roughness, false, surface.thickness > 0.0F ? entered() : 0.0F};
    }
};

struct Gas_wall {
    float index MEANING("Refractive index of the matter around the gas");
    float steepness MEANING("Slope of the wall over that of a ball") = 1.0F;

    MEANING("Share both faces of a gap turn back together, by the cosine light meets them at") auto mirrored(const float cosine) const -> float {
        const float face = dielectric_fresnel(cosine, 1.0F / metal::max(index, 1.0F));
        return 2.0F * face / (1.0F + face);
    }

    MEANING("Share of the light it turns aside between two distances from its middle over its radius. Light bent on its way through counts by how far that takes it off its way, as the scattering of "
            "a body does") auto
    turned(const float2 span = float2(0.0F, 1.0F)) const -> float {
        constexpr uint rings = 8U;
        const float2 area = span * span;
        const float sum = fold(Steps<rings>(), 0.0F, [&](const uint ring, const float held) {
            const float covered = metal::mix(area.x, area.y, (float(ring) + 0.5F) / float(rings));
            const float2 square(metal::max(1.0F - covered, 0.0F), steepness * steepness * covered);
            const float2 wall = metal::sqrt(square / (square.x + square.y));
            const float bent = metal::min(index * wall.y, 1.0F);
            const float strayed = bent * wall.x - wall.y * metal::sqrt(1.0F - bent * bent);
            return held + metal::min(2.0F * metal::mix(strayed * strayed, wall.x * wall.x, mirrored(wall.x)), 1.0F);
        });
        return sum / float(rings);
    }

    auto turned(const Dual<2> rim) const -> float {
        const float blur = 0.5F * metal::length(rim.slope);
        return rim.value - blur < 1.0F ? turned(metal::max(rim.value + float2(-blur, blur), 0.0F)) : 0.0F;
    }
};

struct Embedded_body {
    float4 light = float4(0.0F);
    float depth = 0.0F;
    float3 turned MEANING("How often gas and matter too fine to see turn light aside on its way through") = 0.0F;
    float3 absorbed MEANING("How often they absorb it") = 0.0F;
    float hung MEANING("Depth of each, times how often it stops light") = 0.0F;
    float hollow MEANING("Meters of the body gas stands in place of") = 0.0F;

    auto behind(const float3 color, const float share, const float at) const -> Embedded_body { return over({.light = float4(color, 1.0F), .depth = at}, metal::saturate(share)); }

    MEANING("Gas, or matter too fine to see, that stops that share of the light and sends its color on every way") auto clouded(
        const float3 color, const float share, const float at, const float gas = 0.0F) const -> Embedded_body {
        const float met = -metal::log(metal::max(1.0F - share, FLT_EPSILON));
        return with<&Embedded_body::turned, &Embedded_body::absorbed, &Embedded_body::hung, &Embedded_body::hollow>(
            *this, turned + met * color, absorbed + met * (1.0F - color), hung + met * at, hollow + gas);
    }

    auto over(const Embedded_body next, const float seen) const -> Embedded_body {
        const float left = (1.0F - light.a) * seen;
        return {
            metal::fma(float4(left), next.light, light),
            metal::fma(left, next.depth, depth),
            turned + seen * next.turned,
            absorbed + seen * next.absorbed,
            hung + seen * next.hung,
            hollow + seen * next.hollow
        };
    }

    auto seen_in(const Surface_state held, const uint kind) const -> Surface_state;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MEASUREMENTS]

static inline auto tinted(const float3 color, const float3 tint) -> float3 {
    return metal::select(metal::max(reflectance_scaled(metal::min(color, material_constituent::palest), material_constituent::dyeing(color, tint)), 0.0F), float3(0.0F), color <= 0.0F);
}

inline auto material_constituent::solved() const -> material_constituent {
    constexpr float whitest = 1.0F - 0x1p-10F;
    constexpr float resolution = 1.0F + 0x1p-20F;
    const float3 absorbed(absorption);
    const float3 scattered(scattering);
    const float3 walked(free_path);
    const float3 passed(transmission);
    const bool crossed = transmission_depth > 0.0F;
    const bool weighed = crossed && metal::any(float3(reflection) > 0.0F);
    const float3 within = bare({float3(color), float3(0.0F)}).reflected;
    const auto piece = [&] {
        return weighed ? graphics::shading::medium_of(bare({float3(reflection), passed}), transmission_depth, asymmetry)
                       : graphics::shading::medium_of(metal::min(within, whitest), passed, transmission_depth, asymmetry);
    };
    const auto slab = crossed ? piece() : graphics::shading::Medium<>{};
    const float3 returned = weighed ? slab.reduced(asymmetry).color() : within;
    const bool seen = metal::any(returned > 0.0F);
    const bool absorbing = metal::any(absorbed > 0.0F);
    const bool turning = metal::any(scattered > 0.0F);
    const bool measured = metal::any(walked > 0.0F);
    const float3 albedo = graphics::shading::scattering_albedo(metal::min(returned, whitest), asymmetry);
    const float3 lost = crossed ? slab.extinction() : measured ? safe_div(float3(1.0F), walked, float3(densest)) : float3(seen ? densest : 0.0F);
    const auto remaining = [&](const float3 known) { return metal::max(lost - resolution * metal::max(known, clearest), 0.0F); };
    const float3 taken = absorbing ? absorbed : !turning ? lost * (1.0F - albedo) : seen ? safe_div(scattered * (1.0F - albedo), albedo, float3(densest)) : remaining(scattered);
    const float3 turned = turning ? scattered : !absorbing ? lost * albedo : seen ? absorbed * albedo / metal::max(1.0F - albedo, 1.0F - whitest) : remaining(absorbed);
    const auto shown = [&] { return graphics::shading::Sheet{seen ? returned : graphics::shading::Medium{taken, turned}.reduced(asymmetry).color(), float3(0.0F)}.faced(kept()).reflected; };
    return with<&material_constituent::color,
        &material_constituent::transmission_depth,
        &material_constituent::free_path,
        &material_constituent::absorption,
        &material_constituent::scattering,
        &material_constituent::ior>(*this, seen && !weighed ? float3(color) : shown(), 0.0F, measured ? walked : path(taken + turned), taken, turned, index());
}

inline auto material_constituent::toned(const float3 tint) const -> material_constituent {
    const material_constituent body = solved();
    const float3 absorbed = float3(body.absorption) * dyeing(float3(body.color), tint);
    return with<&material_constituent::color, &material_constituent::free_path, &material_constituent::absorption>(
        body, tinted(float3(body.color), tint), path(absorbed + float3(body.scattering)), absorbed);
}

inline auto material_constituent::pigmented(const shading_pigment_share_rows pigments) const -> material_constituent {
    const Steps<field_rows_limit> kinds(pigments.count);
    const float solids = fold(kinds, 0.0F, [&](const uint index, const float held) { return held + pigments.first[index].share; });
    const auto stirred = [&] {
        const material_constituent clean = solved();
        const auto body = graphics::shading::Medium{float3(clean.absorption), float3(clean.scattering)}.reduced(clean.asymmetry);
        const float3 hidden = 1.0F - body.color();
        const float3 lost = 0.5F * body.attenuation() * hidden * hidden;
        const auto banded = [](const float3 rate) {
            return Band_spectrum::reflecting(graphics::shading::two_stream_scattering * rate).mapped([](const float4 band) { return metal::max(band, 0.0F); });
        };
        const Pigment plain{banded(lost), banded(body.scattering)};
        const Pigment whole =
            fold(kinds, plain * metal::max(1.0F - solids, 0.0F), [&](const uint index, const Pigment held) { return held + Pigment::from(pigments.first[index], clean.ior, solids); });
        const float3 reflected = whole.opaque().mapped([&](const float4 within) { return saunderson_external(within, clean.ior); }).color();
        const float3 turned = metal::max(whole.scattering.color(), 0.0F) / graphics::shading::two_stream_scattering;
        const float3 absorbed = metal::any(turned > 0.0F) ? float3(0.0F) : (1.0F - solids) * float3(clean.absorption);
        return with<&material_constituent::color, &material_constituent::free_path, &material_constituent::absorption, &material_constituent::scattering, &material_constituent::asymmetry>(
            clean, metal::saturate(reflected), float3(0.0F), absorbed, turned, 0.0F);
    };
    return solids > 0.0F ? stirred() : *this;
}

inline auto material_constituent::of(const shading_surface_properties& surface) -> material_constituent {
    const bool clear = surface.transmission.a > 0.0F;
    const float3 lost = clear ? safe_div(-metal::log(metal::max(surface.transmission.rgb, FLT_MIN)), float3(surface.transmission_depth)) : float3(0.0F);
    const float3 body = metal::mix(surface.base.rgb * surface.base.a, surface.subsurface.rgb, surface.subsurface.a);
    return material_constituent{
        .color = clear ? float3(0.0F) : metal::mix(body, surface.conductor.rgb, surface.conductor.a),
        .free_path = clear ? float3(0.0F) : surface.subsurface_radius.rgb * surface.subsurface.a,
        .absorption = lost * (1.0F - surface.scattering.rgb),
        .scattering = lost * surface.scattering.rgb,
        .asymmetry = clear ? surface.scattering.a : surface.subsurface_radius.a,
        .ior = surface.ior,
        .dispersion = surface.dispersion,
        .metalness = surface.conductor.a,
        .roughness = surface.roughness
    }
        .solved();
}

// --- [MIXTURES]

static inline auto mixed(const material_constituent& first, const material_constituent second, const float share) -> material_constituent {
    return share <= 0.0F ? first : share >= 1.0F ? second : Constituent_mixture{}.joined(first, 1.0F - share).joined(second, share).settled(0.0F);
}

template <typename Below>
static inline auto read_through(const material_constituent face, const float3 inward, const float thickness, const float pixel, const Below below) -> material_constituent {
    constexpr uint slices = 4U;
    constexpr float reached = 3.0F;

    const material_constituent front = face.solved();
    const float reach = thickness > 0.0F ? thickness : metal::max(reached * graphics::shading::channel_mean(float3(front.free_path)), FLT_EPSILON);
    const float clouded = 1.0F - front.transmitted(reach).a;
    const auto edge = [&](const float share) { return reach * share * metal::mix(1.0F, share, clouded); };
    const auto layered = [&] {
        const auto light = fold(Steps<slices>(), graphics::shading::Sheet{}, [&](const uint index, const graphics::shading::Sheet after) {
            const uint slice = slices - 1U - index;
            const float2 span(edge(float(slice) / float(slices)), edge(float(slice + 1U) / float(slices)));
            const float middle = 0.5F * (span.x + span.y);
            const float width = span.y - span.x;
            const material_constituent found = slice > 0U || thickness > 0.0F ? below(inward * middle, middle, width).solved() : front;
            const auto own = found.matter().sheet(index > 0U || thickness > 0.0F ? width : INFINITY);
            return index > 0U ? laid_over(own, after) : own;
        });
        return front.matching(light, thickness, float3(front.free_path), front.kept());
    };
    return reach > pixel ? layered() : front;
}

// --- [SURFACES]

[[gnu::always_inline]] static inline auto sheeted(const shading_surface_properties body) -> shading_surface_properties {
    return by_reference([&]() __attribute__((always_inline)) -> shading_surface_properties {
        const auto flesh = material_constituent{.color = body.subsurface.rgb, .free_path = body.subsurface_radius.rgb, .asymmetry = body.subsurface_radius.a, .ior = 1.0F}.matter();
        const graphics::shading::Sheet covered{body.base.rgb * (body.base.a * (1.0F - body.subsurface.a)), float3(0.0F)};
        const auto light = flesh.sheet(body.thickness > 0.0F ? body.thickness : INFINITY) * float3(body.subsurface.a) + covered;
        return graphics::shading::lit_through(with<&shading_surface_properties::thin_wall>(body, 1.0F), light);
    });
}

[[gnu::always_inline]] inline auto material_constituent::filling(const shading_surface_properties host, const float thickness) const -> shading_surface_properties {
    return by_reference([&]() __attribute__((always_inline)) -> shading_surface_properties {
        const material_constituent body = solved();
        const float3 scattered(body.scattering);
        const float3 lost = float3(body.absorption) + scattered;
        const float mean = graphics::shading::channel_mean(lost);
        const float reach = safe_div(1.0F, mean);
        const auto lit = [&] { return body.matching(body.matter().sheet(thickness).faced(body.kept()), thickness, float3(body.free_path), 0.0F); };
        const material_constituent flesh = thickness > 0.0F ? lit() : body;
        const auto filled = with<&shading_surface_properties::base,
            &shading_surface_properties::conductor,
            &shading_surface_properties::transmission,
            &shading_surface_properties::scattering,
            &shading_surface_properties::transmission_depth,
            &shading_surface_properties::subsurface,
            &shading_surface_properties::subsurface_radius,
            &shading_surface_properties::ior,
            &shading_surface_properties::dispersion,
            &shading_surface_properties::metamerism,
            &shading_surface_properties::thickness>(host,
            float4(float3(body.color), 1.0F),
            float4(float3(body.color), metalness),
            float4(metal::exp(-lost * reach), body.clearness(thickness)),
            float4(safe_div(scattered, lost), asymmetry),
            reach,
            float4(float3(flesh.color), 1.0F - metal::min(mean / densest, 1.0F)),
            float4(float3(flesh.free_path), asymmetry),
            body.ior,
            dispersion,
            float4(0.0F),
            thickness);
        return host.thin_wall > 0.0F ? sheeted(filled) : filled;
    });
}

[[gnu::always_inline]] static inline auto recolored(const shading_surface_properties surface, const float3 color, const float smoothing = 0.0F) -> shading_surface_properties {
    return by_reference([&]() __attribute__((always_inline)) -> shading_surface_properties {
        const float3 kept = metal::saturate(color);
        const float forward = surface.subsurface_radius.a;
        const float3 shortened = safe_div(graphics::shading::scattering_albedo(kept, forward), graphics::shading::scattering_albedo(surface.subsurface.rgb, forward), float3(1.0F));
        const auto body =
            with<&shading_surface_properties::base, &shading_surface_properties::subsurface, &shading_surface_properties::subsurface_radius, &shading_surface_properties::roughness>(surface,
                float4(kept, surface.base.a),
                float4(kept, surface.subsurface.a),
                float4(surface.subsurface_radius.rgb * shortened, forward),
                metal::saturate(surface.roughness * (1.0F - smoothing)));
        const auto cleared = [&]() __attribute__((always_inline)) {
            const float3 dyed = kubelka_munk_ratio(kept) / kubelka_munk_ratio(metal::min(surface.base.rgb, material_constituent::palest));
            const float3 loss = metal::mix(dyed, float3(1.0F), surface.scattering.rgb);
            return with<&shading_surface_properties::transmission, &shading_surface_properties::scattering>(
                body, float4(metal::powr(metal::max(surface.transmission.rgb, FLT_MIN), loss), surface.transmission.a), float4(safe_div(surface.scattering.rgb, loss), surface.scattering.a));
        };
        return surface.transmission.a > 0.0F ? cleared() : body;
    });
}

[[gnu::always_inline]] static inline auto recolored(const shading_surface_properties surface, const Band_spectrum reflected, const float smoothing = 0.0F) -> shading_surface_properties {
    return with<&shading_surface_properties::metamerism>(recolored(surface, reflected.color(), smoothing), reflected.metamerism());
}

MEANING("Light that layers inside a body send back in a color of their own, taken from what the body returns. The body may be darker than it") [[gnu::always_inline]] static inline auto flashing(
    const shading_surface_properties body, const float3 flash, const float roughness, const float2 lean) -> shading_surface_properties {
    return by_reference([&]() __attribute__((always_inline)) -> shading_surface_properties {
        const float3 left = (1.0F - flash) * graphics::shading::sheet_light(body).reflected;
        const float3 part = safe_div(flash, flash + left);
        const float share = metal::max3(part.x, part.y, part.z);
        const float3 whole = metal::max(metal::min(safe_div(left, float3(1.0F - share)), 1.0F), safe_div(flash, float3(share)));
        return with<&shading_surface_properties::haze,
            &shading_surface_properties::haze_roughness,
            &shading_surface_properties::haze_within,
            &shading_surface_properties::haze_lean,
            &shading_surface_properties::edge>(recolored(body, whole), float4(safe_div(flash, share * whole), share), roughness, 1.0F, lean, float3(1.0F));
    });
}

[[gnu::always_inline]] static inline auto beneath(const shading_surface_properties host, const float3 color) -> shading_surface_properties {
    return with<&shading_surface_properties::base,
        &shading_surface_properties::conductor,
        &shading_surface_properties::transmission,
        &shading_surface_properties::subsurface,
        &shading_surface_properties::metamerism>(host, float4(color, 1.0F), float4(host.conductor.rgb, 0.0F), float4(host.transmission.rgb, 0.0F), float4(host.subsurface.rgb, 0.0F), float4(0.0F));
}

[[gnu::always_inline]] static inline auto beneath(const shading_surface_properties host, const Band_spectrum reflected) -> shading_surface_properties {
    return with<&shading_surface_properties::metamerism>(beneath(host, reflected.color()), reflected.metamerism());
}

[[gnu::always_inline]] static inline auto overlaid(const shading_surface_properties bed, const float3 passed, const float index, const float roughness, const float depth)
    -> shading_surface_properties {
    const float4 seen(passed * metal::mix(float3(1.0F), bed.coat.rgb, bed.coat.a), 1.0F);
    const float flesh = (1.0F - bed.transmission.a) * bed.subsurface.a * (1.0F - bed.thin_wall) * float(bed.thickness > 0.0F);
    return with<&shading_surface_properties::coat,
        &shading_surface_properties::coat_ior,
        &shading_surface_properties::coat_roughness,
        &shading_surface_properties::coat_anisotropy,
        &shading_surface_properties::coat_darkening,
        &shading_surface_properties::coat_thickness>(bed, seen, index, roughness, float2(0.0F), 1.0F - flesh, depth);
}

MEANING("The same where the layer turns light aside: the share that crosses straight shows the bed, the rest a veil, both under one tint, as one record holds a single coat")
[[gnu::always_inline]] static inline auto
overlaid(const shading_surface_properties bed, const shading_surface_properties veil, const float3 passed, const float straight, const float index, const float roughness, const float depth)
    -> shading_surface_properties {
    const auto clear = overlaid(bed, passed, index, roughness, depth);
    const float3 tint = metal::mix(float3(1.0F), clear.coat.rgb, straight);
    const auto under = [&](const shading_surface_properties part, const float3 seen) __attribute__((always_inline)) {
        const float4 left(safe_div(seen, tint), 1.0F);
        return with<&shading_surface_properties::base, &shading_surface_properties::conductor, &shading_surface_properties::subsurface>(
            part, part.base * left, part.conductor * left, part.subsurface * left);
    };
    return phase_mixed(under(veil, float3(1.0F)), under(clear, clear.coat.rgb), straight);
}

MEANING("Lies over a face as a varnish, a film of water, a tape or a pane laid on it. A clear body, a cloudy one and a sheet still let light through") [[gnu::always_inline]] inline auto
material_constituent::over(const shading_surface_properties bed, const float depth, const float polish) const -> shading_surface_properties {
    return by_reference([&]() __attribute__((always_inline)) -> shading_surface_properties {
        const material_constituent body = solved();
        const float4 crossed = body.transmitted(2.0F * depth);
        const auto layer = body.matter().sheet(depth);
        const Clear_matter own = Clear_matter::of(bed);
        const auto veiled = [&](const shading_surface_properties ground) __attribute__((always_inline)) {
            constexpr float deeper = 0.27F;
            const graphics::shading::Sheet entered{layer.reflected / (1.0F + deeper * body.kept() * (1.0F - layer.reflected - layer.transmitted)), layer.transmitted};
            const float3 tint = metal::mix(float3(1.0F), ground.coat.rgb, ground.coat.a);
            const graphics::shading::Sheet under{shading_surface_color(ground) * tint, graphics::shading::sheet_light(ground).transmitted * tint};
            const auto glow = graphics::shading::lit_through(with<&shading_surface_properties::thickness>(dielectric_surface(float3(1.0F), 1.0F), ground.thickness), laid_over(entered, under));
            return overlaid(ground, overlaid(glow, float3(1.0F), body.ior, polish, depth), crossed.rgb, crossed.a, body.ior, polish, depth);
        };
        const auto joined = [&]() __attribute__((always_inline)) {
            const float whole = own.thickness + depth;
            const auto light = laid_over(layer, own.medium.matter().sheet(own.thickness));
            const auto through = own.medium.matching(light, whole, float3(own.medium.free_path), own.medium.kept()).filling(bed, whole);
            const auto solid = with<&shading_surface_properties::transmission>(bed, float4(bed.transmission.rgb, 0.0F));
            return phase_mixed(veiled(solid), overlaid(through, float3(1.0F), body.ior, polish, depth), own.share);
        };
        return crossed.a < 1.0F && own.share > 0.0F ? joined() : veiled(bed);
    });
}

template <typename Absorption>
[[gnu::always_inline]] static inline auto redyed(const Surface_state held, const Absorption absorption) -> Surface_state {
    return held.with<&Surface_state::surface>(graphics::shading::repigmented(held.surface, [&](const Pigment own) {
        const Band_spectrum ratio = own.absorption.mapped(own.scattering, [](const float4 absorbed, const float4 turned) { return safe_div(absorbed, turned); });
        return Pigment{absorption(ratio) * own.scattering, own.scattering};
    }));
}

// --- [EMBEDDED_BODIES]

[[gnu::always_inline]] static inline auto immersed(const Surface_state held, const shading_surface_properties body, const Clear_matter matter, const float depth, const Dual<2> share, const uint kind)
    -> Surface_state {
    const auto seen = depth > 0.0F ? matter.medium.over(body, depth, matter.roughness) : body;
    return held.replaced(seen, share, kind).with<&Surface_state::height>(select(held.height, held.coat - depth, share.value > 0.5F));
}

MEANING("A body light crosses with matter stirred into it, which turns light aside and absorbs it that often on one way through, and that share of its own left")
[[gnu::always_inline]] static inline auto
suspended(const shading_surface_properties body, const Clear_matter own, const float3 turned, const float3 absorbed, const float left = 1.0F) -> shading_surface_properties {
    const auto& matter = own.medium;
    const float rate = 1.0F / own.thickness;
    return matter.attenuating(left * float3(matter.absorption) + rate * absorbed, left * (1.0F - matter.asymmetry) * float3(matter.scattering) + rate * turned, 0.0F).filling(body, own.thickness);
}

[[gnu::always_inline]] inline auto Embedded_body::seen_in(const Surface_state held, const uint kind) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        constexpr float alike = 0x1p-12F;
        const Clear_matter host = Clear_matter::of(held.surface);
        const float stopped = graphics::shading::channel_mean(turned + absorbed);
        const bool crossed = host.share > 0.0F;
        const auto filled = [&]() __attribute__((always_inline)) {
            return held.with<&Surface_state::surface>(suspended(held.surface, host, turned, absorbed, metal::saturate(1.0F - hollow / host.thickness)));
        };
        const Embedded_body bodies = !crossed && stopped > 0.0F ? behind(safe_div(turned, turned + absorbed), 1.0F - metal::exp(-stopped), hung / stopped) : *this;
        const Surface_state body = crossed && stopped + hollow > 0.0F ? filled() : held;
        const auto submerged = [&]() __attribute__((always_inline)) {
            const Clear_matter around = Clear_matter::of(body.surface);
            const bool own = metal::abs(body.surface.coat_ior - around.medium.ior) < alike;
            const auto uncoated = own ? with<&shading_surface_properties::coat>(body.surface, float4(1.0F, 1.0F, 1.0F, 0.0F)) : body.surface;
            return immersed(body, beneath(uncoated, bodies.light.rgb / bodies.light.a), around, bodies.depth / bodies.light.a, bodies.light.a, kind);
        };
        return bodies.light.a > 0.0F ? submerged() : body;
    });
}

// --- [CLOUDING]

MEANING("Stirs matter into the body, by the light it scatters and absorbs over what an opaque body scattered, and on one way through a clear one") [[gnu::always_inline]] static inline auto turbid(
    const shading_surface_properties surface, const float scattering, const Band_spectrum absorption = 0.0F) -> shading_surface_properties {
    return by_reference([&]() __attribute__((always_inline)) -> shading_surface_properties {
        const auto opaque = [&]() __attribute__((always_inline)) {
            return graphics::shading::repigmented(surface, [&](const Pigment own) { return Pigment{own.absorption + absorption * own.scattering, own.scattering * (1.0F + scattering)}; });
        };
        const auto clear = [&]() __attribute__((always_inline)) {
            return surface.thickness > 0.0F ? suspended(surface, Clear_matter::of(surface), float3(scattering), absorption.color())
                                            : phase_mixed(surface, beneath(surface, Pigment{absorption, scattering}.opaque()), -expm1(-scattering));
        };
        return scattering <= 0.0F && absorption.total() <= 0.0F ? surface : surface.transmission.a > 0.0F ? clear() : opaque();
    });
}

#endif
