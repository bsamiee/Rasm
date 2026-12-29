#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "properties.h"

namespace graphics::shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Stacked_light {
    Band_spectrum reflected MEANING("Light a stack of layers turns back toward its last one") = 0.0F;
    Band_spectrum transmitted MEANING("Light that crosses all of them, from either side") = 1.0F;

    auto under(const Pigment layer) const -> Stacked_light {
        const Band_spectrum passed = layer.absorption.mapped(layer.scattering, [](const float4 absorbed, const float4 scattered) { return kubelka_munk_transmittance(absorbed, scattered); });
        return {layer.over(reflected), transmitted * passed / (Band_spectrum(1.0F) - layer.over(0.0F) * reflected)};
    }

    auto sheet() const -> Sheet {
        const float3 returned = metal::max(reflected.color(), 0.0F);
        const float3 passed = metal::max(transmitted.color(), 0.0F);
        const float3 energy = metal::max(returned + passed, 1.0F);
        return {returned / energy, passed / energy};
    }
};

struct Soaked_face {
    float3 tint MEANING("Color once liquid fills the pores, over that of one body wetted alike, as a wash, a crust or scum turns clear over what it hides dry") = 1.0F;
    float view MEANING("Further share of the metal or the clear body beneath, or of the light that crosses a thin wall, that comes into view then") = 0.0F;
    float roughness MEANING("Roughness of that metal or clear body") = 0.0F;
    half3 bend MEANING("Departure from a linear tint per filled share and unfilled share of the pores") = 0.0H;
    float3 mirror MEANING("Color of that metal by the light its films absorb on both ways, 0 where it is a clear body") = 0.0F;

    auto at(const float filled) const -> float3 { return metal::mix(float3(1.0F), tint, filled) + float3(bend) * (filled * (1.0F - filled)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAYERS]

static inline auto laid_over(const Sheet above, const Sheet below) -> Sheet {
    const float3 entering = safe_div(above.transmitted, 1.0F - above.reflected * below.reflected);
    return {above.reflected + above.transmitted * entering * below.reflected, entering * below.transmitted};
}

static inline auto layer_light(const Pigment layer) -> Sheet { return Stacked_light{}.under(layer).sheet(); }

static inline auto layer_of(const Sheet& light, const float4 metamerism = 0.0F) -> Pigment {
    constexpr float darkest = 0x1p-13F;
    const Band_spectrum reflected = Band_spectrum::reflecting(light.reflected, metamerism);
    const Band_spectrum transmitted = Band_spectrum::reflecting(light.transmitted, metamerism);
    const auto shorter = two_flux_layer(metal::max(reflected.shorter, darkest), transmitted.shorter);
    const auto longer = two_flux_layer(metal::max(reflected.longer, darkest), transmitted.longer);
    return {{shorter.absorbed, longer.absorbed}, {shorter.turned, longer.turned}};
}

// --- [SURFACES]

static inline auto sheet_light(const float4 base, const float4 subsurface, const float wall, const float forward) -> Sheet {
    const float3 beneath = subsurface.rgb * subsurface.a;
    const float3 passed = wall * Sheet::leaf(forward).transmitted;
    return {base.rgb * (base.a * (1.0F - subsurface.a)) + beneath * (1.0F - passed), beneath * passed};
}

static inline auto sheet_light(const shading_surface_properties& surface) -> Sheet { return sheet_light(surface.base, surface.subsurface, surface.thin_wall, surface.subsurface_radius.a); }

[[gnu::always_inline]] static inline auto lit_through(const shading_surface_properties& surface, const Sheet light) -> shading_surface_properties {
    return by_reference([&]() __attribute__((always_inline)) {
        const float returned = metal::max3(light.reflected.x, light.reflected.y, light.reflected.z);
        const float passed = metal::max3(light.transmitted.x, light.transmitted.y, light.transmitted.z);
        const auto sheet = [&]() __attribute__((always_inline)) {
            const float kept = metal::min(returned + passed, 1.0F);
            return with<&shading_surface_properties::base, &shading_surface_properties::subsurface, &shading_surface_properties::subsurface_radius, &shading_surface_properties::thin_wall>(surface,
                float4(safe_div(light.reflected, float3(returned)) * kept, 1.0F),
                float4(light.transmitted / passed * kept, passed / (returned + passed)),
                float4(surface.subsurface_radius.xyz, 1.0F),
                1.0F);
        };
        const auto body = [&]() __attribute__((always_inline)) {
            return with<&shading_surface_properties::base, &shading_surface_properties::subsurface>(
                surface, float4(light.reflected, 1.0F), float4(light.reflected, surface.subsurface.a * (1.0F - surface.thin_wall)));
        };
        return passed > 0.0F ? sheet() : body();
    });
}

[[gnu::always_inline]] static inline auto lit_through(const shading_surface_properties& surface, const Stacked_light light) -> shading_surface_properties {
    return with<&shading_surface_properties::metamerism>(lit_through(surface, light.sheet()), light.reflected.metamerism());
}

MEANING("A clear body seen through a layer that passes that share of each band, which it then absorbs over its thickness and scatters no more than before") [[gnu::always_inline]] static inline auto
stained_through(const shading_surface_properties& body, const float3 passed) -> shading_surface_properties {
    return by_reference([&]() __attribute__((always_inline)) {
        const float deep = body.transmission_depth * body.thickness > 0.0F ? body.transmission_depth / body.thickness : 1.0F;
        const float3 lost = -metal::log(metal::max(body.transmission.rgb, FLT_MIN));
        const float3 whole = lost - deep * metal::log(metal::max(passed, FLT_MIN));
        return with<&shading_surface_properties::transmission, &shading_surface_properties::scattering>(
            body, float4(metal::exp(-whole), body.transmission.a), float4(body.scattering.rgb * safe_div(lost, whole, float3(1.0F)), body.scattering.a));
    });
}

MEANING("Light loose or crushed matter scatters, most of it onward as its grains are far wider than a wave, by the color of a deep bed and the grains that lie one behind another") static inline auto
grain_light(const float3 color, const float depth) -> Sheet {
    constexpr float onward = 0.55F;
    return medium_of(float3(1.0F), scattering_albedo(color, onward)).cloud(onward, depth);
}

MEANING("Grains that lie behind the one in view where grains strewn at random hide that share of a face") static inline auto grains_behind(const float hidden) -> float {
    return safe_div(-log1p(-metal::min(hidden, 1.0F - FLT_EPSILON)), hidden, 1.0F) - 1.0F;
}

MEANING("Matter lying on that body, seen by the light of both sides. Over a clear one it spreads what comes from behind every way and hides what it turns back and absorbs, unless it states its own "
        "way for light") [[gnu::always_inline]] static inline auto
lying_on(const shading_surface_properties& body, const shading_surface_properties& matter, const Sheet light) -> shading_surface_properties {
    const float clear = body.transmission.a * (1.0F - body.conductor.a);
    const auto crossed = [&]() __attribute__((always_inline)) {
        const float3 passed = light.transmitted * clear;
        const float most = metal::max3(passed.x, passed.y, passed.z);
        const float3 returned = metal::mix(matter.base.rgb * matter.base.a, light.reflected, clear);
        const shading_surface_properties stained = stained_through(body, safe_div(passed, float3(most), float3(1.0F)));
        return with<&shading_surface_properties::base,
            &shading_surface_properties::roughness,
            &shading_surface_properties::ior,
            &shading_surface_properties::transmission,
            &shading_surface_properties::scattering,
            &shading_surface_properties::transmission_depth,
            &shading_surface_properties::dispersion,
            &shading_surface_properties::thickness,
            &shading_surface_properties::thin_wall>(matter,
            float4(returned / (1.0F - most), 1.0F),
            metal::mix(matter.roughness, 1.0F, clear),
            metal::mix(matter.ior, body.ior, clear),
            float4(stained.transmission.rgb, most),
            stained.scattering,
            body.transmission_depth,
            body.dispersion,
            body.thickness,
            body.thin_wall);
    };
    return clear > 0.0F && matter.transmission.a <= 0.0F ? by_reference(crossed) : matter;
}

template <typename Change>
[[gnu::always_inline]] static inline auto repigmented(const shading_surface_properties& surface, const Change& change) -> shading_surface_properties {
    return by_reference([&]() __attribute__((always_inline)) {
        const auto pigment_of = [](const float3 color, const float4 metamerism) { return Pigment::from(Band_spectrum::reflecting(color, metamerism)); };
        const auto changed = [&](const float3 color, const float4 metamerism) { return change(pigment_of(color, metamerism)); };
        const Sheet light = sheet_light(surface);
        const bool transmits = metal::any(light.transmitted > 0.0F);
        const Pigment own = transmits ? layer_of(light, surface.metamerism) : pigment_of(surface.base.rgb, surface.metamerism);
        const Pigment dyed = change(own);
        const float quenched = metal::min(safe_div(own.absorption.shorter.x, dyed.absorption.shorter.x, 1.0F), 1.0F);
        const auto sheet = [&]() __attribute__((always_inline)) { return lit_through(surface, Stacked_light{}.under(dyed)); };
        const auto body = [&]() __attribute__((always_inline)) {
            const Band_spectrum face = dyed.opaque();
            const Pigment beneath = changed(surface.subsurface.rgb, surface.metamerism);
            const float crossed = safe_div(Band_spectrum(1.0F).total(), beneath.scattering.total(), 1.0F);
            return with<&shading_surface_properties::base, &shading_surface_properties::subsurface, &shading_surface_properties::subsurface_radius, &shading_surface_properties::metamerism>(surface,
                float4(metal::saturate(face.color()), surface.base.a),
                float4(metal::saturate(beneath.opaque().color()), surface.subsurface.a),
                float4(surface.subsurface_radius.xyz * crossed, surface.subsurface_radius.w),
                face.metamerism());
        };
        const auto clouded = [&](const shading_surface_properties& held) __attribute__((always_inline)) {
            const auto banded = [](const float3 rate) { return Band_spectrum::reflecting(rate).mapped([](const float4 band) { return metal::max(band, 0.0F); }); };
            const float3 lost = -metal::log(metal::max(surface.transmission.rgb, FLT_MIN)) / surface.transmission_depth;
            const float3 initial = lost * surface.scattering.rgb;
            const Band_spectrum absorbed = banded(lost - initial);
            const Band_spectrum turned = banded(initial).mapped(absorbed, [](const float4 back, const float4 kept) { return metal::max(back, kept * 0x1p-20F); });
            const Pigment matter = change(Pigment{absorbed, turned});
            const float3 scattered = matter.scattering.color();
            const float3 whole = matter.absorption.color() + scattered;
            const auto clearness = [&](const float3 turning) { return Medium{float3(0.0F), turning}.clearness(surface.scattering.a, surface.thickness); };
            const float reach = safe_div(1.0F, channel_mean(whole));
            return with<&shading_surface_properties::transmission, &shading_surface_properties::scattering, &shading_surface_properties::transmission_depth>(held,
                float4(metal::exp(-whole * reach), metal::min(surface.transmission.a * safe_div(clearness(scattered), clearness(initial), 1.0F), 1.0F)),
                float4(safe_div(scattered, whole), surface.scattering.a),
                reach);
        };
        const auto lit = transmits ? sheet() : body();
        const bool deep = surface.transmission.a * surface.transmission_depth > 0.0F && metal::any(surface.scattering.rgb > 0.0F);
        return with<&shading_surface_properties::fuzz, &shading_surface_properties::fluorescence>(deep ? clouded(lit) : lit,
            surface.fuzz.a > 0.0F ? float4(metal::saturate(changed(surface.fuzz.rgb, 0.0F).opaque().color()), surface.fuzz.a) : surface.fuzz,
            surface.fluorescence * float4(float3(1.0F), quenched));
    });
}

// --- [MOISTURE]

static inline auto drinking_share(const float porosity) -> float {
    constexpr float crossed = 0.253F;
    return -expm1(-porosity / crossed);
}

static inline auto imbibed_scattering(const float index, const float filled, const float liquid) -> float {
    constexpr float clearest = 1.0F / 256.0F;
    return metal::max(metal::mix(1.0F, scattering_ratio(index, 1.0F, liquid), filled), clearest);
}

[[gnu::always_inline]] static inline auto imbibed(const shading_surface_properties& surface, const float filled, const float liquid) -> shading_surface_properties {
    const float remaining = imbibed_scattering(surface.ior, filled, liquid);
    return filled > 0.0F ? with<&shading_surface_properties::diffuse_roughness>(
                               repigmented(surface, [&](const Pigment dry) { return Pigment{dry.absorption, dry.scattering * remaining}; }), surface.diffuse_roughness * (1.0F - filled))
                         : surface;
}

MEANING("Share of its pores a liquid closes over, the widest last") static inline auto closed_pores(const float moisture) -> float {
    constexpr float closing = 11.0F;
    return metal::powr(metal::saturate(moisture), closing);
}

MEANING("Share of the light its pores turn aside that a liquid takes away. Between grains it lines every pore first. Closed cells, by their share of the pores, fill one by one") static inline auto
filled_pores(const float moisture, const float celled = 0.0F) -> float {
    constexpr float lining = 0.23F;
    constexpr float lined = 0.68F;
    const float held = metal::saturate(moisture);
    return metal::mix(metal::mix(closed_pores(held), expm1(-held / lining) / expm1(-1.0F / lining), lined), held, celled);
}

MEANING("A face whose pores hold that share of a liquid, with what its films hid dry coming into view") [[gnu::always_inline]] static inline auto wetted(
    const shading_surface_properties& surface, const float porosity, const float moisture, const float liquid, const Soaked_face own = {}, const float celled = 0.0F) -> shading_surface_properties {
    return moisture > 0.0F ? by_reference([&]() __attribute__((always_inline)) {
        const float open = metal::mix(drinking_share(porosity), float(porosity > 0.0F), surface.thin_wall);
        const float closed = closed_pores(moisture);
        const float filled = filled_pores(moisture, celled);
        const float film = open * closed * (1.0F - surface.coat.a);
        const Mixture coats = Mixture::of(0.5F, {surface.coat.a, film});
        const auto body = imbibed(surface, open * filled, liquid);
        const auto soaked = with<&shading_surface_properties::base,
            &shading_surface_properties::coat,
            &shading_surface_properties::coat_ior,
            &shading_surface_properties::coat_roughness,
            &shading_surface_properties::coat_darkening>(body,
            float4(metal::saturate(body.base.rgb * own.at(filled)), body.base.a),
            float4(coats.mean(surface.coat.rgb, float3(1.0F)), surface.coat.a + film),
            coats.mean(surface.coat_ior, liquid),
            variance_roughness(coats.weights.x * roughness_variance(surface.coat_roughness)),
            coats.weights.x * surface.coat_darkening);
        const auto bared = [&]() __attribute__((always_inline)) {
            const auto face = with<&shading_surface_properties::roughness, &shading_surface_properties::coat, &shading_surface_properties::coat_ior, &shading_surface_properties::coat_roughness>(
                soaked, own.roughness, float4(float3(1.0F), open * closed), liquid, 0.0F);
            const bool metallic = metal::any(own.mirror > 0.0F);
            const auto beneath = metallic ? with<&shading_surface_properties::conductor, &shading_surface_properties::conductor_weight>(face, float4(own.mirror, 1.0F), 1.0F)
                                          : with<&shading_surface_properties::transmission>(face, float4(face.transmission.rgb, 1.0F));
            return phase_mixed(soaked, beneath, metal::saturate(safe_div(own.view * filled, 1.0F - (metallic ? soaked.conductor.a : soaked.transmission.a))));
        };
        const auto lit = [&]() __attribute__((always_inline)) {
            const Sheet light = sheet_light(soaked);
            return lit_through(soaked, Sheet{light.reflected, light.transmitted * metal::max(1.0F + safe_div(own.view * filled, channel_mean(light.transmitted)), 0.0F)});
        };
        return own.view == 0.0F ? soaked : surface.thin_wall > 0.0F ? lit() : bared();
    })
                           : surface;
}

}

#endif
