#pragma once

#ifdef __METAL_VERSION__
#include "color.h"
#include "diffuse.h"
#include "geometry.h"
#include "microfacet.h"
#include "microflake.h"
#include "optics.h"
#include "surface_properties.h"

namespace shading {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LIGHT]

static inline auto wavelength_bundle(const float offset = 0.5F, const float averaging = 1.0F) -> metal_spectral_quadrature {
    return {.shortest = visible_light.shortest, .longest = visible_light.longest, .count = 4U, .offset = offset, .averaging = averaging};
}

struct Passage {
    float3 view;
    float ior = 1.0F;
    float variance = 0.0F;
    bool within = false;
    bool walked = false;
    metal_spectral_quadrature spectrum = wavelength_bundle();

    auto bundle(const bool spectral) const -> Seen_bundle { return spectral ? seen_bundle(spectrum(0U)) : Seen_bundle{}; }
};

struct Energy {
    float3 mirrored;
    float3 spread;
    float3 passed;
    float3 upward;
    float3 downward;

    friend auto operator+(const Energy a, const Energy b) -> Energy { return {a.mirrored + b.mirrored, a.spread + b.spread, a.passed + b.passed, a.upward + b.upward, a.downward + b.downward}; }

    friend auto operator*(const Energy a, const float3 share) -> Energy { return {a.mirrored * share, a.spread * share, a.passed * share, a.upward * share, a.downward * share}; }

    auto reflected() const -> float3 { return mirrored + upward; }

    auto transmitted() const -> float3 { return passed + downward; }

    auto mirrored_share() const -> float { return safe_div(rec709_luma(mirrored), rec709_luma(reflected())); }

    auto alpha() const -> float { return safe_div(rec709_luma(spread), rec709_luma(mirrored), 1.0F); }
};

struct Outgoing {
    float4 shares;
    float3 emitted;
    float3 entering;

    friend auto operator+(const Outgoing a, const Outgoing b) -> Outgoing { return {a.shares + b.shares, a.emitted + b.emitted, a.entering + b.entering}; }

    friend auto operator*(const Outgoing a, const float3 share) -> Outgoing { return {a.shares * rec709_luma(share), a.emitted * share, a.entering * share}; }
};

struct Interface {
    float beneath;
    float ambient = 1.0F;
    Film film = {};
    Seen_bundle light = {};

    auto index() const -> float { return beneath / ambient; }

    auto operator()(const float cosine) const -> float3 { return film(cosine, ambient, Phasor(beneath), light, float3(dielectric_fresnel(cosine, beneath, ambient))); }

    auto entered(const Visible_facets at) const -> float3 { return 1.0F - (1.0F - at.lost) * (*this)(at.cosine); }
};

static inline auto slant(const float cosine, const float index) -> float { return 1.0F / metal::max(refraction_cosine(cosine, index), FLT_EPSILON); }

static inline auto mean_slant(const float index) -> float { return slant(Visible_facets::mean(0.0F).cosine, index); }

// --- [LAYERS]

struct Fuzz {
    enum : uint { media = 1U };

    float weight;
    float3 color;
    Microflakes flakes;
    metal::float3x3 frame;
    float darkening = 1.0F;

    static auto of(const metal_surface_properties surface, const metal::float3x3 frame) -> Fuzz { return {surface.fuzz.a, surface.fuzz.rgb, Microflakes::upright(surface.fuzz_roughness), frame}; }

    auto immersed(const Passage) const -> Fuzz { return *this; }

    auto beneath(const Passage outer) const -> Passage { return outer; }

    auto index() const -> float { return 1.0F; }

    auto entered(const float cosine) const -> float3 { return float3(1.0F - flakes.reflected(cosine)); }

    auto entered() const -> float3 { return float3(1.0F - flakes.mean_reflected()); }

    auto tint(const float) const -> float3 { return float3(1.0F); }

    auto returned() const -> float3 { return color; }

    auto trapped(const float cosine, const float alpha) const -> float { return flakes.trapped(cosine, alpha); }

    auto trapped(const float alpha) const -> float { return flakes.mean_trapped(alpha); }

    auto own(const float3 turned) const -> Energy { return {.upward = color * turned}; }

    auto evaluate(const float3 view, const float3 light, const float) const -> Scattered { return {color * flakes(view * frame, light * frame), 0.0F}; }

    auto sample(const float3, const float3) const -> float3 { return frame[2]; }
};

struct Coat {
    enum : uint { media = 2U };

    float weight;
    float3 color;
    Microfacets facets;
    Interface interface;
    metal::float3x3 frame;
    float darkening = 1.0F;

    static auto of(const metal_surface_properties surface, const metal::float3x3 frame) -> Coat {
        return {surface.coat.a, surface.coat.rgb, Microfacets::rough(surface.coat_roughness, surface.coat_anisotropy), {surface.coat_ior}, frame, surface.coat_darkening};
    }

    auto immersed(const Passage outer) const -> Coat {
        const Interface face{metal::max(interface.beneath, outer.ior), outer.ior, interface.film, outer.bundle(interface.film.weight * interface.film.layer.thickness > 0.0F)};
        return {weight, metal::max(color, FLT_MIN), facets.widened(outer.variance), face, frame, darkening};
    }

    auto beneath(const Passage outer) const -> Passage {
        return {
            .view = refracted(outer.view, frame[2], index()),
            .ior = interface.beneath,
            .variance = outer.variance + crossing_spread(1.0F - 1.0F / index()) * facets.mean_variance(),
            .within = outer.within,
            .walked = outer.walked,
            .spectrum = outer.spectrum,
        };
    }

    auto index() const -> float { return interface.index(); }

    auto entered(const float cosine) const -> float3 { return interface.entered(facets.visible(cosine)); }

    auto entered() const -> float3 { return interface.entered(facets.visible()); }

    auto tint(const float cosine) const -> float3 { return metal::powr(color, float3(0.5F * slant(cosine, index()))); }

    auto returned() const -> float3 { return metal::powr(color, float3(mean_slant(index()))); }

    auto trapped(const float cosine, const float alpha) const -> float { return trapped_energy(cosine, facets.alpha(), alpha, index()); }

    auto trapped(const float alpha) const -> float { return trapped_energy(alpha, index()); }

    auto own(const float3 turned) const -> Energy { return {.mirrored = turned, .spread = facets.alpha() * turned}; }

    auto evaluate(const float3 view, const float3 light, const float radius) const -> Scattered {
        const float3 seen = view * frame;
        const float3 lit = light * frame;
        const float3 half_vector = safe_normalize(seen + lit);
        const float2 lobe = facets.widened(0.25F * radius * radius).reflected(seen, lit, half_vector);
        return {lobe.x * interface(metal::dot(seen, half_vector)), lobe.y};
    }

    auto sample(const float3 view, const float3 random) const -> float3 { return frame * facets.reflection(view * frame, random.yz); }
};

// --- [BASE]

static inline auto flesh_body(const metal_surface_properties surface) -> Scattering_body {
    const float forward = surface.subsurface_radius.a;
    return {1.0F / metal::max(surface.subsurface_radius.rgb, FLT_EPSILON), scattering_albedo(surface.subsurface.rgb, forward), forward};
}

static inline auto clear_body(const metal_surface_properties surface) -> Scattering_body {
    const float3 optical_depth = -metal::log(metal::max(surface.transmission.rgb, FLT_MIN));
    return {surface.transmission_depth > 0.0F ? optical_depth / surface.transmission_depth : float3(0.0F), surface.scattering.rgb, surface.scattering.a};
}

struct Substance {
    Hazy_facets facets;
    Interface interface;
    Conductor conductor;
    Phasor conductor_index;
    float conducting;
    float conductance;
    float3 tint;
    Rough_diffuse opaque;
    Sheet interior;
    Sheet buried;
    float open;
    float transmitting;
    float walled;
    float index;
    float4 indices;
    float3 solid_tint;
    float3 wall_depth;

    auto wall(const float cosine, const float3 depth) const -> Sheet { return Sheet::clear(interface(cosine), metal::exp(-depth * slant(cosine, index))); }

    auto reflectance(const float cosine) const -> float3 {
        const auto dielectric = [&] {
            return tint * mixed(transmitting * walled, [&] { return interface(cosine); }, [&] { return wall(cosine, wall_depth).reflected; });
        };
        const auto metallic = [&] { return conductance * interface.film(cosine, interface.ambient, conductor_index, interface.light, conductor(cosine)); };
        return mixed(conducting, dielectric, metallic);
    }

    auto repeated() const -> float3 {
        const float3 mean = conductance * conductor.mean();
        const float lost = facets.visible().lost;
        return mean * mean * (1.0F - lost) / (1.0F - mean * lost);
    }

    auto turned_back() const -> float { return (1.0F - walled) * mean_dielectric_fresnel(index); }

    auto energy(const Visible_facets at, const Sheet inside) const -> Energy {
        const float met = 1.0F - at.lost;
        const float dielectric = 1.0F - conducting;
        const auto crossed = [&] {
            const float3 blocked = mixed(walled, [&] { return interface(at.cosine); }, [&] { return wall(at.cosine, float3(0.0F)).reflected; });
            return dielectric * transmitting * (1.0F - met * blocked) * metal::mix(solid_tint, metal::exp(-wall_depth), walled);
        };
        const float3 mirrored = met * reflectance(at.cosine);
        const float3 entered = dielectric * interface.entered(at);
        const float3 passed = transmitting > 0.0F ? crossed() : float3(0.0F);
        const float back = transmitting > 0.0F ? turned_back() : 0.0F;
        return {
            .mirrored = mirrored,
            .spread = facets.alpha() * mirrored,
            .passed = met * passed,
            .upward = entered * (opaque.albedo + inside.reflected) + at.lost * (conducting * repeated() + back * passed),
            .downward = entered * inside.transmitted + at.lost * (1.0F - back) * passed,
        };
    }
};

struct Base_lobes {
    Substance substance;
    metal::float3x3 frame;
    float3 view;
    float retroreflection;
    float3 body;
    float3 metal_repeated;
    float3 strayed_upward;
    float3 strayed_downward;
    float2 glossy;
    Energy mean;
    Outgoing outgoing;

    auto normal() const -> float3 { return frame[2]; }

    auto mirrored_share(const float cosine) const -> float { return substance.energy(substance.facets.visible(cosine), substance.interior + substance.buried).mirrored_share(); }

    auto wall_facets() const -> Hazy_facets { return substance.facets.scaled(crossing_spread(substance.index - 1.0F)); }

    auto diffused(const float3 light) const -> float3 {
        const float cosine = metal::abs(light.z);
        const Visible_facets at = substance.facets.visible(float3(light.xy, cosine));
        const bool above = light.z > 0.0F;
        const auto through_body = [&] {
            const float3 opaque = above && metal::any(substance.opaque.albedo > 0.0F) ? substance.opaque(view, light) : float3(0.0F);
            return body * substance.interface.entered(at) * (opaque + (above ? substance.interior.reflected : substance.interior.transmitted));
        };
        const float3 returned = above ? metal_repeated * at.lost + (metal::any(strayed_upward > 0.0F) ? strayed_upward * substance.facets.strayed(substance.index, cosine) : float3(0.0F)) : strayed_downward;
        return M_1_PI_F * cosine * (returned + (metal::any(body > 0.0F) ? through_body() : float3(0.0F)));
    }

    auto mirrored(const float3 light, const float radius) const -> Scattered {
        const auto lobe = [&](const float3 seen) -> Scattered {
            const float3 half_vector = safe_normalize(seen + light);
            const float2 response = substance.facets.reflected(seen, light, half_vector, radius);
            return {response.x * substance.reflectance(metal::dot(seen, half_vector)), glossy.x * response.y};
        };
        return mixed(retroreflection, [&] { return lobe(view); }, [&] { return lobe(float3(-view.xy, view.z)); });
    }

    auto passed(const float3 light, const float radius) const -> Scattered {
        const float share = (1.0F - substance.conducting) * substance.transmitting;
        const auto solid = [&]() -> Scattered {
            const auto between = [&](const float index) {
                const float3 joined = -safe_normalize(view + index * light);
                return metal::copysign(joined, joined * joined.z);
            };
            const auto lane = [&](const float index) { return substance.facets.refracted(view, light, between(index), index); };
            const auto dispersed = [&]() -> Scattered {
                const metal::float2x4 lanes = metal::transpose(metal::float4x2(lane(substance.indices.x), lane(substance.indices.y), lane(substance.indices.z), lane(substance.indices.w)));
                return {substance.interface.light(lanes[0]), metal::dot(lanes[1], float4(0.25F))};
            };
            const auto single = [&]() -> Scattered {
                const float2 response = lane(substance.index);
                return {float3(response.x), response.y};
            };
            const Scattered bent = metal::any(substance.indices != substance.index) ? dispersed() : single();
            const float3 entering = 1.0F - substance.interface(metal::dot(view, between(substance.index)));
            return {share * substance.solid_tint * entering * bent.value, glossy.y * bent.density};
        };
        const auto wall = [&]() -> Scattered {
            const float3 opposite(light.xy, -light.z);
            const float3 half_vector = safe_normalize(view + opposite);
            const float2 response = wall_facets().reflected(view, opposite, half_vector, radius);
            return {share * response.x * substance.wall(metal::dot(view, half_vector), substance.wall_depth).transmitted, glossy.y * response.y};
        };
        return mixed(substance.walled, solid, wall);
    }

    auto evaluate(const float3 toward, const float radius = 0.0F) const -> Scattered {
        const float3 light = toward * frame;
        const Scattered none{float3(0.0F), 0.0F};
        const auto glossed = [&] { return light.z > 0.0F ? mirrored(light, radius) : glossy.y > 0.0F ? passed(light, radius) : none; };
        return view.z > 0.0F && light.z != 0.0F ? glossed() + Scattered{diffused(light), 0.0F} : none;
    }

    auto sample(const float3 random) const -> float3 {
        const Choice above = chosen(random.x, safe_div(glossy.x, glossy.x + glossy.y));
        const auto mirror = [&] {
            const Choice back = chosen(above.rest, retroreflection);
            return substance.facets.drawn(back.rest).reflection(back.first ? float3(-view.xy, view.z) : view, random.yz);
        };
        const auto through = [&] {
            const Choice wall = chosen(above.rest, substance.walled);
            const float lane = 4.0F * wall.rest;
            const auto bent = [&] { return metal::refract(-view, substance.facets.drawn(metal::fract(lane)).visible_normal(view, random.yz), 1.0F / substance.indices[uint(lane)]); };
            return wall.first ? wall_facets().drawn(wall.rest).reflection(view, random.yz) * float3(1.0F, 1.0F, -1.0F) : bent();
        };
        return frame * (above.first ? mirror() : through());
    }
};

struct Base {
    metal_surface_properties surface;
    metal::float3x3 frame;

    auto substance(const Passage passage) const -> Substance {
        const float thin = surface.thin_wall;
        const float opacity = 1.0F - surface.transmission.a;
        const float fleshy = opacity * surface.subsurface.a;
        const bool within = passage.within && surface.transmission.a > 0.0F;
        const bool bounded = surface.thickness > 0.0F && !passage.walked && !within;
        const bool open = passage.walked && thin < 1.0F && fleshy > 0.0F;
        const float walled = bounded ? 1.0F : thin;

        const float ratio = surface.ior / passage.ior;
        const float index = within ? 1.0F / ratio : ratio;
        const float amplitude = metal::copysign(metal::sqrt(metal::min(surface.specular.a * normal_reflectance(ratio), 1.0F - 0x1p-12F)), ratio - 1.0F);
        const float weighted = (1.0F + amplitude) / (1.0F - amplitude);
        const float beneath = passage.ior * (within ? weighted : metal::max(weighted, 1.0F / weighted));
        const bool filmed = surface.film_weight * surface.film_thickness > 0.0F;
        const bool disperses = surface.dispersion * surface.transmission.a * (1.0F - walled) > 0.0F;
        const Film film{surface.film_weight, {.thickness = surface.film_thickness, .index = surface.film_ior}};
        const Interface interface{within ? passage.ior : beneath, within ? beneath : passage.ior, film, passage.bundle(filmed || disperses)};
        const float4 relative = disperses ? refractive_index(surface.ior, surface.dispersion)(interface.light.at) / passage.ior : float4(ratio);

        const Sheet empty{float3(0.0F), float3(0.0F)};
        const auto flesh = [&] {
            const Scattering_body body = flesh_body(surface);
            const auto solid = [&] { return body.sheet(bounded ? surface.thickness : INFINITY); };
            const auto leaf = [&] { return Sheet{0.5F * (1.0F - body.asymmetry) * surface.subsurface.rgb, 0.5F * (1.0F + body.asymmetry) * surface.subsurface.rgb}; };
            return mixed(thin, solid, leaf) * float3(fleshy);
        };
        const Scattering_body clear = clear_body(surface);
        const float3 scattered_depth = clear.albedo * clear.extinction * (bounded ? surface.transmission.a * (1.0F - thin) * surface.thickness : 0.0F);
        const auto cloud = [&] { return clear.sheet(surface.thickness) * (surface.transmission.a * (1.0F - thin) * (1.0F - metal::exp(-clear.albedo * clear.extinction * (surface.thickness * mean_slant(index))))); };
        const Sheet solid = fleshy > 0.0F ? flesh() : empty;

        const bool deep = surface.transmission_depth > 0.0F;
        const float3 color = metal::max(surface.transmission.rgb, FLT_MIN);
        const float3 color_depth = -metal::log(color);
        const Conductor conductor{surface.conductor.rgb, float3(surface.edge)};
        return {
            .facets = {Microfacets::rough(surface.roughness, surface.anisotropy, passage.variance),
                Microfacets::rough(metal::mix(surface.roughness, 1.0F, surface.haze_spread), surface.anisotropy, passage.variance),
                surface.haze},
            .interface = interface,
            .conductor = conductor,
            .conductor_index = filmed && surface.conductor.a > 0.0F ? conductor.refractive_index(interface.light.at) : Phasor(1.0F),
            .conducting = surface.conductor.a,
            .conductance = surface.conductor_weight,
            .tint = surface.specular.rgb,
            .opaque = {surface.base.rgb * (surface.base.a * (opacity - fleshy)), surface.diffuse_roughness},
            .interior = (open ? empty : solid) + (metal::any(scattered_depth > 0.0F) ? cloud() : empty),
            .buried = open ? solid : empty,
            .open = open ? fleshy : 0.0F,
            .transmitting = surface.transmission.a,
            .walled = walled,
            .index = index,
            .indices = within ? 1.0F / relative : relative,
            .solid_tint = deep ? float3(1.0F) : color,
            .wall_depth = deep ? metal::mix(clear.extinction * surface.thickness, color_depth, thin) : color_depth,
        };
    }

    auto operator()(const Passage passage) const -> Base_lobes {
        const Substance held = substance(passage);
        const float3 view = passage.view * frame;
        const Visible_facets at = held.facets.visible(view);
        const Visible_facets around = held.facets.visible();
        const Energy seen = held.energy(at, held.interior);
        const float2 glossy(rec709_luma(seen.mirrored), rec709_luma(seen.passed));
        const float dielectric = 1.0F - held.conducting;
        const float3 entered = dielectric * held.interface.entered(at);
        const float3 entering = entered * held.open;

        const float returned = dielectric * held.transmitting * held.turned_back();
        const float passing = dielectric * held.transmitting * (1.0F - held.walled) - returned;
        const float strayed = passing > 0.0F ? held.facets.strayed(held.index, view.z) : 0.0F;
        const auto wall_strayed = [&] {
            const Visible_facets crossing = held.facets.scaled(crossing_spread(held.index - 1.0F)).visible(view.z);
            const auto blocked = [&](const float cosine) { return held.wall(cosine, float3(0.0F)).reflected; };
            const float3 lost = metal::saturate(1.0F - (1.0F - at.lost) * blocked(at.cosine) - (1.0F - crossing.lost) * (1.0F - blocked(crossing.cosine)));
            return dielectric * held.transmitting * held.walled * lost * metal::exp(-held.wall_depth * slant(view.z, held.index));
        };
        return {
            .substance = held,
            .frame = frame,
            .view = view,
            .retroreflection = surface.retroreflection,
            .body = entered / held.interface.entered(around),
            .metal_repeated = held.conducting * held.repeated() * (at.lost / around.lost),
            .strayed_upward = strayed > 0.0F ? held.solid_tint * (returned * strayed / held.facets.strayed(held.index)) : float3(0.0F),
            .strayed_downward = held.solid_tint * (passing * strayed) + (held.transmitting * held.walled > 0.0F ? wall_strayed() : float3(0.0F)),
            .glossy = glossy,
            .mean = held.energy(around, held.interior + held.buried),
            .outgoing = {float4(glossy.x + glossy.y, rec709_luma(seen.upward), rec709_luma(seen.downward), rec709_luma(entering)), surface.emission.rgb * surface.emission.a, entering},
        };
    }
};

// --- [STACKS]

struct Covering {
    float3 through;
    float3 upward;
    float3 downward;
    float escaping;
    float trapped;
    float alpha;
    float mirrored;

    template <typename Top, typename Below>
    static auto held(const Top& top, const Below& below, const float escaping, const float alpha, const float cosine) -> float {
        return metal::mix(1.0F - escaping, top.trapped(cosine, alpha), below.mirrored_share(refraction_cosine(cosine, top.index())));
    }
};

template <typename Top, typename Below>
struct Over_lobes {
    Top top;
    metal::array<Below, Top::media> below;
    float3 view;
    float coverage;
    float shared;
    Covering covering;
    Energy mean;
    Outgoing outgoing;

    auto normal() const -> float3 { return coverage > 0.0F ? top.frame[2] : below[Top::media - 1U].normal(); }

    auto mirrored_share(const float) const -> float { return mean.mirrored_share(); }

    auto evaluate(const float3 light, const float radius = 0.0F) const -> Scattered {
        const float cosine = metal::dot(light, top.frame[2]);
        const float index = top.index();
        const bool above = coverage > 0.0F && cosine > 0.0F;
        const float3 inside = above ? refracted(light, top.frame[2], index) : light;
        const float measure = above ? cosine / (index * index * metal::dot(inside, top.frame[2])) : 1.0F;
        const float3 arriving = covering.through * (above ? top.entered(cosine) * top.tint(cosine) : float3(1.0F));
        const auto covered = [&]() -> Scattered {
            const float3 repeated = above ? covering.upward * (Covering::held(top, below[0], covering.escaping, covering.alpha, cosine) / covering.trapped) : covering.downward;
            const Scattered own = above ? top.evaluate(view, light, radius) : Scattered{float3(0.0F), 0.0F};
            return {own.value + M_1_PI_F * metal::abs(cosine) * repeated, covering.mirrored * own.density};
        };
        const auto passed = [&](const uint medium, const Scattered sum) {
            const bool bent = medium == 0U && above;
            const float3 share = medium == 0U ? measure * (coverage * arriving + shared) : float3(1.0F - coverage);
            const float drawn = medium == 0U ? measure * (coverage * rec709_luma(covering.through) + shared) : 1.0F - coverage;
            const auto seen = [&] {
                const Scattered under = below[medium].evaluate(bent ? inside : light, bent ? radius / index : radius);
                return sum + Scattered{share * under.value, drawn * under.density};
            };
            return drawn > 0.0F ? seen() : sum;
        };
        return fold(0U, uint(Top::media), 1U, coverage > 0.0F ? covered() * coverage : Scattered{float3(0.0F), 0.0F}, passed);
    }

    auto sample(const float3 random) const -> float3 {
        const float mirrored = coverage * covering.mirrored;
        const float covered = rec709_luma(coverage * covering.through + shared) * below[0].outgoing.shares.x;
        const Choice own = chosen(random.x, safe_div(mirrored, outgoing.shares.x));
        const Choice under = chosen(own.rest, safe_div(covered, outgoing.shares.x - mirrored));
        const auto leaving = [&] {
            const uint medium = under.first ? 0U : Top::media - 1U;
            const float3 inside = below[medium].sample(float3(under.rest, random.yz));
            const float slope = metal::dot(inside, top.frame[2]);
            const float rarity = 1.0F / top.index();
            const bool bends = medium == 0U && coverage > 0.0F && slope > 0.0F;
            return bends ? (refraction_cosine(slope, rarity) > 0.0F ? refracted(inside, top.frame[2], rarity) : float3(0.0F)) : inside;
        };
        return own.first ? top.sample(view, float3(own.rest, random.yz)) : leaving();
    }
};

template <typename Top, typename Below>
struct Over {
    Top top;
    Below below;

    auto operator()(const Passage passage) const {
        using Beneath = decltype(below(passage));
        const Top layer = top.immersed(passage);
        const float cosine = metal::dot(passage.view, layer.frame[2]);
        const float coverage = passage.within || cosine <= 0.0F ? 0.0F : layer.weight;
        const float shared = Top::media == 1U ? 1.0F - coverage : 0.0F;
        const auto seen = fold(0U, uint(Top::media), 1U, metal::array<Beneath, Top::media>{}, [&](const uint medium, metal::array<Beneath, Top::media> held) {
            const bool present = medium == 0U ? coverage + shared > 0.0F : coverage < 1.0F;
            held[medium] = present ? below(medium == 0U && coverage > 0.0F ? layer.beneath(passage) : passage) : held[medium];
            return held;
        });

        const Energy base = coverage > 0.0F ? seen[0].mean : seen[Top::media - 1U].mean;
        const float3 crossing = layer.entered();
        const Energy own = layer.own(1.0F - layer.entered(cosine));
        const auto covered = [&]() -> Covering {
            const float alpha = base.alpha();
            const float escaping = rec709_luma(crossing) / (layer.index() * layer.index());
            const float3 through = layer.entered(cosine) * layer.tint(cosine);
            const float3 bounced = layer.returned() * base.reflected();
            const float3 settled = 1.0F / (1.0F - (1.0F - escaping) * bounced);
            const float3 kept = through * Covering::held(layer, seen[0], escaping, alpha, cosine);
            return {
                .through = through,
                .upward = kept * base.reflected() * metal::mix(float3(1.0F), bounced * escaping * settled, layer.darkening),
                .downward = kept * bounced * base.transmitted() * settled * layer.darkening,
                .escaping = escaping,
                .trapped = metal::max(metal::mix(rec709_luma(crossing) * (1.0F - escaping), layer.trapped(alpha), base.mirrored_share()), FLT_EPSILON),
                .alpha = alpha,
                .mirrored = rec709_luma(own.mirrored),
            };
        };
        const Covering covering = coverage > 0.0F ? covered() : Covering{};
        const float4 shares(covering.mirrored, rec709_luma(own.upward + covering.upward), rec709_luma(covering.downward), 0.0F);
        const Outgoing beneath = seen[0].outgoing * (coverage * covering.through + shared) + seen[Top::media - 1U].outgoing * float3(1.0F - coverage - shared);
        return Over_lobes<Top, Beneath>{
            .top = layer,
            .below = seen,
            .view = passage.view,
            .coverage = coverage,
            .shared = shared,
            .covering = covering,
            .mean = coverage > 0.0F ? layer.own(1.0F - crossing) * float3(coverage) + base * metal::mix(float3(1.0F), crossing * layer.returned(), coverage) : base,
            .outgoing = coverage > 0.0F ? beneath + Outgoing{coverage * shares, float3(0.0F), float3(0.0F)} : beneath,
        };
    }
};

template <typename Top, typename Below>
Over(Top, Below) -> Over<Top, Below>;

// --- [RESPONSE]

struct Drawn {
    float3 direction;
    bool enters;
};

struct Sampled {
    float3 direction;
    float3 throughput;
    float density;
    bool enters;

    template <typename Found>
    auto lit(const Found light) const -> float3 {
        return density > 0.0F && light.density > 0.0F ? throughput * light.radiance * (density / (density + light.density)) : float3(0.0F);
    }
};

template <typename Lobes>
struct Response {
    Lobes lobes;
    metal::float3x3 horizon;
    float4 shares;
    float total;

    auto emitted() const -> float3 { return lobes.outgoing.emitted; }

    auto evaluate(const float3 light, const float radius = 0.0F) const -> Scattered {
        const Scattered scattered = lobes.evaluate(light, radius);
        const float cosine = metal::dot(light, horizon[2]);
        return {scattered.value, metal::fma(M_1_PI_F, metal::max(cosine * shares.y, -cosine * shares.z), scattered.density) / total};
    }

    auto operator()(const float4 light) const -> float3 { return lobes.evaluate(light.xyz, light.w).value; }

    template <typename Placed>
    auto lit(const Placed light) const -> float3 {
        const auto shone = [&] {
            const Scattered seen = evaluate(light.direction);
            return light.radiance * seen.value / (light.density + seen.density);
        };
        return light.density > 0.0F ? shone() : float3(0.0F);
    }

    auto drawn(const float3 random) const -> Drawn {
        const float target = random.x * total;
        const float upward = shares.x + shares.y;
        const auto spread = [&]() -> Drawn {
            const float3 above = cone_sample(horizon, metal::sqrt(1.0F - random.y), random.z);
            return {target < upward ? above : metal::reflect(above, horizon[2]), shares.w > 0.0F && target >= upward + shares.z};
        };
        return target < shares.x ? Drawn{lobes.sample(float3(target / shares.x, random.yz)), false} : spread();
    }

    auto weighed(const Drawn towards, const Scattered scattered) const -> Sampled {
        const float3 value = scattered.density > FLT_MIN ? scattered.value / scattered.density : float3(0.0F);
        return {towards.direction, towards.enters ? lobes.outgoing.entering * (total / shares.w) : value, towards.enters ? 0.0F : scattered.density, towards.enters};
    }

    auto sample(const float3 random) const -> Sampled {
        const Drawn towards = drawn(random);
        return weighed(towards, evaluate(towards.direction));
    }

    template <uint Taps = 16U, typename Radiance, typename Sequence>
    auto gathered(const Radiance incoming, const Sequence sequence) const -> float3 {
        const auto traced = [&](const uint tap, const float3 sum) {
            const Sampled found = sample(sequence.triple(tap));
            return found.density > 0.0F ? sum + found.throughput * incoming(found.direction, 1.0F / (float(Taps) * found.density)) : sum;
        };
        return fold(0U, Taps, 1U, float3(0.0F), traced) / float(Taps);
    }

    template <uint Taps = 4U, typename Emitter, typename Sequence>
    auto illuminated(const Emitter emitter, const float3 point, const Sequence sequence) const -> float3 {
        const auto balanced = [&](const uint tap, const float3 sum) {
            const float3 random = sequence.triple(tap);
            const Sampled found = sample(random);
            return sum + lit(emitter.sample(point, random.yz)) + found.lit(emitter.found(point, found.direction));
        };
        return fold(0U, Taps, 1U, float3(0.0F), balanced) / float(Taps);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto layered(const metal_surface_properties surface, const metal::float3x3 frame, const metal::float3x3 coat_frame) {
    const float3 fuzz_normal = unit(metal::mix(frame[2], coat_frame[2], surface.coat.a));
    return Over{Fuzz::of(surface, basis(fuzz_normal, frame[0])), Over{Coat::of(surface, coat_frame), Base{surface, frame}}};
}

static inline auto layered(const metal_surface_properties surface, const metal::float3x3 frame) { return layered(surface, frame, frame); }

template <typename Lobes>
static inline auto responding(const Lobes lobes) -> Response<Lobes> {
    const float4 shares = metal::any(lobes.outgoing.shares > 0.0F) ? lobes.outgoing.shares : float4(0.0F, 1.0F, 0.0F, 0.0F);
    return {lobes, basis(lobes.normal()), shares, metal::dot(shares, float4(1.0F))};
}

template <typename Layers>
static inline auto viewed(const Layers layers, const Passage passage) {
    return responding(layers(passage));
}

template <typename Layers>
static inline auto viewed(const Layers layers, const float3 view) {
    return viewed(layers, Passage{.view = view});
}

template <typename Index, typename Extinction>
static inline auto conducting(const metal_surface_properties surface, const Index index, const Extinction extinction) -> metal_surface_properties {
    const Conductor measured = Conductor::measured(index, extinction);
    auto result = surface;
    result.conductor = float4(measured.reflectance, 1.0F);
    result.edge = packed_float3(measured.edge);
    return result;
}

}

#endif
