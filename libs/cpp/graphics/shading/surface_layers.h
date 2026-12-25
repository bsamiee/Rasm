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

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint wavelength_lanes = sizeof(float4) / sizeof(float);
constexpr constant float strongest_reflectance = 1.0F - 0x1p-12F;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LIGHT]

static inline auto wavelength_bundle(const float offset = 0.5F, const float averaging = 1.0F) -> metal_spectral_quadrature {
    return {.shortest = visible_light.shortest, .longest = visible_light.longest, .count = wavelength_lanes, .offset = offset, .averaging = averaging};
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

    friend auto operator*(const Energy a, const Sheet layer) -> Energy {
        return {a.mirrored * layer.reflected, a.spread * layer.reflected, a.passed * layer.transmitted, a.upward * layer.reflected, a.downward * layer.transmitted};
    }

    auto reflected() const -> float3 { return mirrored + upward; }

    auto transmitted() const -> float3 { return passed + downward; }

    auto mirrored_share() const -> float { return safe_div(rec709_luma(mirrored), rec709_luma(reflected())); }

    auto alpha() const -> float { return safe_div(rec709_luma(spread), rec709_luma(mirrored), 1.0F); }
};

struct Outgoing {
    float glossy;
    float upward;
    float downward;
    float3 entering;
    float3 emitted;

    friend auto operator+(const Outgoing a, const Outgoing b) -> Outgoing { return {a.glossy + b.glossy, a.upward + b.upward, a.downward + b.downward, a.entering + b.entering, a.emitted + b.emitted}; }

    friend auto operator*(const Outgoing a, const float3 share) -> Outgoing {
        const float level = rec709_luma(share);
        return {a.glossy * level, a.upward * level, a.downward * level, a.entering * share, a.emitted * share};
    }

    auto total() const -> float { return glossy + upward + downward + rec709_luma(entering); }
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

static inline auto slant(const float index, const float cosine = Visible_facets::at(0.0F).cosine) -> float { return 1.0F / metal::max(refraction_cosine(cosine, index), FLT_EPSILON); }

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

    template <typename... At>
    auto entered(const At... cosine) const -> float3 {
        return float3(1.0F - flakes.reflected(cosine...));
    }

    template <typename... At>
    auto trapped(const float alpha, const At... cosine) const -> float {
        return flakes.trapped(alpha, cosine...);
    }

    template <typename... At>
    auto tint(const At...) const -> float3 {
        return float3(1.0F);
    }

    auto returned() const -> float3 { return color; }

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

    template <typename... At>
    auto entered(const At... cosine) const -> float3 {
        return interface.entered(facets.visible(cosine...));
    }

    template <typename... At>
    auto trapped(const float alpha, const At... cosine) const -> float {
        return coat_trapped_energy(index(), alpha, facets.leaned(cosine)...);
    }

    template <typename... At>
    auto tint(const At... cosine) const -> float3 {
        return metal::powr(color, float3(0.5F * slant(index(), cosine...)));
    }

    auto returned() const -> float3 { return tint() * tint(); }

    auto own(const float3 turned) const -> Energy { return {.mirrored = turned, .spread = facets.alpha() * turned}; }

    auto evaluate(const float3 view, const float3 light, const float radius) const -> Scattered {
        const float3 seen = view * frame;
        const float3 lit = light * frame;
        const float3 half_vector = safe_normalize(seen + lit);
        const float2 lobe = facets.blurred(radius).reflected(seen, lit, half_vector);
        return {lobe.x * interface(metal::dot(seen, half_vector)), lobe.y};
    }

    auto sample(const float3 view, const float3 random) const -> float3 { return frame * facets.reflection(view * frame, random.yz); }
};

// --- [BASE]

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
    float3 buried;
    float transmitting;
    float walled;
    float3 depth;
    float index;
    float4 indices;

    auto clear() const -> float { return (1.0F - conducting) * transmitting; }

    auto through(const float cosine) const -> float3 { return metal::exp(-depth * metal::mix(1.0F, slant(index, cosine), walled)); }

    auto wall(const float cosine) const -> Sheet { return Sheet::clear(interface(cosine), through(cosine)); }

    auto blocked(const float cosine) const -> float3 {
        const float3 face = interface(cosine);
        return metal::mix(face, Sheet::clear(face, float3(1.0F)).reflected, walled);
    }

    auto wall_facets() const -> Hazy_facets { return facets.scaled(crossing_spread(index - 1.0F)); }

    auto reflectance(const float cosine) const -> float3 {
        const auto dielectric = [&] { return tint * mixed(transmitting * walled, [&] { return interface(cosine); }, [&] { return wall(cosine).reflected; }); };
        const auto metallic = [&] { return conductance * interface.film(cosine, interface.ambient, conductor_index, interface.light, conductor(cosine)); };
        return mixed(conducting, dielectric, metallic);
    }

    auto repeated() const -> float3 {
        const float3 mean = conductance * conductor.mean();
        const float lost = facets.visible().lost;
        return conducting * mean * mean * (1.0F - lost) / (1.0F - mean * lost);
    }

    auto strayed(const Visible_facets at, const float cosine) const -> Sheet {
        const auto solid = [&]() -> Sheet {
            const float lost = facets.strayed(index, cosine);
            const float returned = mean_dielectric_fresnel(index);
            return {float3(returned * safe_div(lost, facets.strayed(index))), float3((1.0F - returned) * lost)};
        };
        const auto crossed = [&]() -> Sheet {
            const Visible_facets crossing = wall_facets().visible(cosine);
            return {float3(0.0F), metal::saturate(1.0F - (1.0F - at.lost) * blocked(at.cosine) - (1.0F - crossing.lost) * (1.0F - blocked(crossing.cosine)))};
        };
        return mixed(walled, solid, crossed) * (clear() * through(cosine));
    }

    auto energy(const Visible_facets at, const float3 buried_seen) const -> Energy {
        const float met = 1.0F - at.lost;
        const float back = (1.0F - walled) * mean_dielectric_fresnel(index);
        const float3 mirrored = met * reflectance(at.cosine);
        const float3 entered = (1.0F - conducting) * interface.entered(at);
        const float3 passed = clear() > 0.0F ? clear() * (1.0F - met * blocked(at.cosine)) * through(at.cosine) : float3(0.0F);
        return {
            .mirrored = mirrored,
            .spread = facets.alpha() * mirrored,
            .passed = met * passed,
            .upward = entered * (opaque.albedo + interior.reflected + buried_seen) + at.lost * (repeated() + back * passed),
            .downward = entered * interior.transmitted + at.lost * (1.0F - back) * passed,
        };
    }
};

struct Base_lobes {
    Substance substance;
    metal::float3x3 frame;
    float3 view;
    float retroreflection;
    float3 body;
    float3 repeated;
    Sheet strayed;
    float mirrored_energy;
    Energy mean;
    Outgoing outgoing;

    auto normal() const -> float3 { return frame[2]; }

    auto average() const -> Energy { return mean; }

    auto mirrored_share(const float cosine) const -> float { return substance.energy(substance.facets.visible(cosine), substance.buried).mirrored_share(); }

    auto returning() const -> float3 { return float3(-view.xy, view.z); }

    auto diffused(const float3 light) const -> float3 {
        const float cosine = metal::abs(light.z);
        const Visible_facets at = substance.facets.visible(float3(light.xy, cosine));
        const auto upward = [&]() -> Sheet {
            const float3 opaque = metal::any(substance.opaque.albedo > 0.0F) ? substance.opaque(view, light) : float3(0.0F);
            const float3 solid = metal::any(strayed.reflected > 0.0F) ? strayed.reflected * substance.facets.strayed(substance.index, cosine) : float3(0.0F);
            return {opaque + substance.interior.reflected, repeated * at.lost + solid};
        };
        const auto [inside, shadowed] = light.z > 0.0F ? upward() : Sheet{substance.interior.transmitted, strayed.transmitted};
        const float3 entered = metal::any(body * inside > 0.0F) ? body * inside * substance.interface.entered(at) : float3(0.0F);
        return M_1_PI_F * cosine * (entered + shadowed);
    }

    auto mirrored(const float3 light, const float radius) const -> Scattered {
        const auto lobe = [&](const float3 seen) -> Scattered {
            const float3 half_vector = safe_normalize(seen + light);
            const float2 response = substance.facets.reflected(seen, light, half_vector, radius);
            return {response.x * substance.reflectance(metal::dot(seen, half_vector)), mirrored_energy * response.y};
        };
        return mixed(retroreflection, [&] { return lobe(view); }, [&] { return lobe(returning()); });
    }

    auto passed(const float3 light, const float radius) const -> Scattered {
        const float drawn = outgoing.glossy - mirrored_energy;
        const auto solid = [&]() -> Scattered {
            const auto between = [&](const float index) {
                const float3 joined = -safe_normalize(view + index * light);
                return metal::copysign(joined, joined * joined.z);
            };
            const auto lane = [&](const float index) { return substance.facets.refracted(view, light, between(index), index); };
            const auto single = [&] {
                const float2 response = lane(substance.index);
                return Scattered{float3(response.x), response.y};
            };
            const auto dispersed = [&] {
                const float4 indices = substance.indices;
                const metal::float2x4 lanes = metal::transpose(metal::float4x2(lane(indices.x), lane(indices.y), lane(indices.z), lane(indices.w)));
                return Scattered{substance.interface.light(lanes[0]), metal::dot(lanes[1], float4(1.0F / float(wavelength_lanes)))};
            };
            const Scattered bent = metal::any(substance.indices != substance.index) ? dispersed() : single();
            const float3 entering = 1.0F - substance.interface(metal::dot(view, between(substance.index)));
            return {entering * substance.through(view.z) * bent.value, bent.density};
        };
        const auto wall = [&]() -> Scattered {
            const float3 opposite(light.xy, -light.z);
            const float3 half_vector = safe_normalize(view + opposite);
            const float2 response = substance.wall_facets().reflected(view, opposite, half_vector, radius);
            return {response.x * substance.wall(metal::dot(view, half_vector)).transmitted, response.y};
        };
        const Scattered seen = mixed(substance.walled, solid, wall);
        return {substance.clear() * seen.value, drawn * seen.density};
    }

    auto evaluate(const float3 toward, const float radius = 0.0F) const -> Scattered {
        const float3 light = toward * frame;
        const Scattered none{float3(0.0F), 0.0F};
        const auto glossed = [&] { return light.z > 0.0F ? mirrored(light, radius) : substance.clear() > 0.0F ? passed(light, radius) : none; };
        return view.z > 0.0F && light.z != 0.0F ? glossed() + Scattered{diffused(light), 0.0F} : none;
    }

    auto sample(const float3 random) const -> float3 {
        const Choice above = chosen(random.x, safe_div(mirrored_energy, outgoing.glossy));
        const auto mirror = [&] {
            const Choice back = chosen(above.rest, retroreflection);
            return substance.facets.drawn(back.rest).reflection(back.first ? returning() : view, random.yz);
        };
        const auto crossing = [&] {
            const Choice wall = chosen(above.rest, substance.walled);
            const float lane = wall.rest * float(wavelength_lanes);
            const auto solid = [&] { return metal::refract(-view, substance.facets.drawn(metal::fract(lane)).visible_normal(view, random.yz), 1.0F / substance.indices[uint(lane)]); };
            return wall.first ? float3(1.0F, 1.0F, -1.0F) * substance.wall_facets().drawn(wall.rest).reflection(view, random.yz) : solid();
        };
        return frame * (above.first ? mirror() : crossing());
    }
};

struct Base {
    metal_surface_properties surface;
    metal::float3x3 frame;

    auto flesh() const -> Scattering_body {
        const float forward = surface.subsurface_radius.a;
        return {1.0F / metal::max(surface.subsurface_radius.rgb, FLT_EPSILON), scattering_albedo(surface.subsurface.rgb, forward), forward};
    }

    auto glass() const -> Scattering_body {
        const float3 extinction = surface.transmission_depth > 0.0F ? -metal::log(metal::max(surface.transmission.rgb, FLT_MIN)) / surface.transmission_depth : float3(0.0F);
        return {extinction, surface.scattering.rgb, surface.scattering.a};
    }

    auto fleshy() const -> float { return (1.0F - surface.transmission.a) * surface.subsurface.a; }

    auto entered(const Passage passage) const -> bool { return passage.walked && surface.thin_wall < 1.0F && fleshy() > 0.0F; }

    auto substance(const Passage passage) const -> Substance {
        const float thin = surface.thin_wall;
        const bool within = passage.within && surface.transmission.a > 0.0F;
        const bool bounded = surface.thickness > 0.0F && !passage.walked && !within;
        const float walled = bounded ? 1.0F : thin;

        const float ratio = surface.ior / passage.ior;
        const float amplitude = metal::copysign(metal::sqrt(metal::min(surface.specular.a * normal_reflectance(ratio), strongest_reflectance)), ratio - 1.0F);
        const float weighted = (1.0F + amplitude) / (1.0F - amplitude);
        const float beneath = passage.ior * (within ? weighted : metal::max(weighted, 1.0F / weighted));
        const bool filmed = surface.film_weight * surface.film_thickness > 0.0F;
        const bool disperses = surface.dispersion * surface.transmission.a * (1.0F - walled) > 0.0F;
        const Film film{surface.film_weight, {.thickness = surface.film_thickness, .index = surface.film_ior}};
        const Interface interface{within ? passage.ior : beneath, within ? beneath : passage.ior, film, passage.bundle(filmed || disperses)};
        const float4 indices = disperses ? refractive_index(surface.ior, surface.dispersion)(interface.light.at) / passage.ior : float4(ratio);
        const float index = within ? 1.0F / ratio : ratio;

        const Sheet empty{float3(0.0F), float3(0.0F)};
        const auto fleshed = [&] {
            const auto solid = [&] { return flesh().sheet(bounded ? surface.thickness : INFINITY); };
            const auto leaf = [&] { return Sheet{float3(0.5F), float3(0.5F)} + Sheet{float3(-0.5F), float3(0.5F)} * surface.subsurface_radius.a; };
            return mixed(thin, solid, [&] { return leaf() * surface.subsurface.rgb; }) * fleshy();
        };
        const Sheet body = fleshy() > 0.0F ? fleshed() : empty;

        const Scattering_body clear = glass();
        const float3 deflected = clear.albedo * clear.extinction * surface.thickness;
        const float clouded = bounded ? surface.transmission.a * (1.0F - thin) : 0.0F;
        const auto cloud = [&] { return clear.sheet(surface.thickness) * (clouded * (1.0F - metal::exp(-deflected * slant(index)))); };

        const float3 color_depth = -metal::log(metal::max(surface.transmission.rgb, FLT_MIN));
        const float3 solid_depth = surface.transmission_depth > 0.0F ? clear.extinction * (bounded ? surface.thickness : 0.0F) : color_depth;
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
            .opaque = {surface.base.rgb * (surface.base.a * (1.0F - surface.transmission.a - fleshy())), surface.diffuse_roughness},
            .interior = (entered(passage) ? empty : body) + (metal::any(clouded * deflected > 0.0F) ? cloud() : empty),
            .buried = entered(passage) ? body.reflected : float3(0.0F),
            .transmitting = surface.transmission.a,
            .walled = walled,
            .depth = metal::mix(solid_depth, color_depth, thin),
            .index = index,
            .indices = within ? 1.0F / indices : indices,
        };
    }

    auto operator()(const Passage passage) const -> Base_lobes {
        const Substance held = substance(passage);
        const float3 view = passage.view * frame;
        const Visible_facets at = held.facets.visible(view);
        const Visible_facets around = held.facets.visible();
        const Energy seen = held.energy(at, float3(0.0F));
        const float3 crossing = (1.0F - held.conducting) * held.interface.entered(at);
        return {
            .substance = held,
            .frame = frame,
            .view = view,
            .retroreflection = surface.retroreflection,
            .body = crossing / held.interface.entered(around),
            .repeated = held.repeated() * (at.lost / around.lost),
            .strayed = held.clear() > 0.0F ? held.strayed(at, view.z) : Sheet{float3(0.0F), float3(0.0F)},
            .mirrored_energy = rec709_luma(seen.mirrored),
            .mean = held.energy(around, held.buried),
            .outgoing = {rec709_luma(seen.mirrored) + rec709_luma(seen.passed),
                rec709_luma(seen.upward),
                rec709_luma(seen.downward),
                entered(passage) ? fleshy() * crossing : float3(0.0F),
                surface.emission.rgb * surface.emission.a},
        };
    }
};

// --- [STACKS]

struct Trap {
    float escaping;
    float alpha;
    float mean;

    template <typename Top, typename Below>
    auto held(const Top& top, const Below& below, const float cosine) const -> float {
        return metal::mix(1.0F - escaping, top.trapped(alpha, cosine), below.mirrored_share(refraction_cosine(cosine, top.index())));
    }
};

struct Covering {
    float3 through;
    Sheet repeated;
    float mirrored;
    Trap trap;
    Energy mean;

    template <typename Top, typename Below>
    static auto between(const Top& top, const Below& below, const float coverage, const float cosine) -> Covering {
        const Energy base = below.average();
        const float3 crossing = top.entered();
        const float open = rec709_luma(crossing);
        const float escaping = open / (top.index() * top.index());
        const float trapped = metal::mix(open * (1.0F - escaping), top.trapped(base.alpha()), base.mirrored_share());
        const Trap trap{escaping, base.alpha(), metal::clamp(trapped, FLT_EPSILON, open)};

        const float3 bounced = top.returned() * base.reflected();
        const float3 settled = bounced / (1.0F - (1.0F - escaping) * bounced);
        const Sheet settling{base.reflected() * metal::mix(float3(1.0F), escaping * settled, top.darkening), base.transmitted() * settled * top.darkening};

        const float3 inward = coverage * crossing * top.tint();
        const float held = trap.mean / open;
        const Sheet first{1.0F - coverage + inward * top.tint() * (1.0F - held), 1.0F - coverage + inward};
        const float3 through = coverage * top.entered(cosine) * top.tint(cosine);
        return {
            .through = through,
            .repeated = settling * (through * trap.held(top, below, cosine)),
            .mirrored = rec709_luma(top.own(coverage * (1.0F - top.entered(cosine))).mirrored),
            .trap = trap,
            .mean = top.own(coverage * (1.0F - crossing)) + base * first + Energy{.upward = held * inward * top.tint() * settling.reflected, .downward = held * inward * settling.transmitted},
        };
    }
};

template <typename Top, typename Below>
struct Over_lobes {
    Top top;
    metal::array<Below, Top::media> below;
    float3 view;
    float coverage;
    Covering covering;
    Outgoing outgoing;

    auto normal() const -> float3 { return coverage > 0.0F ? top.frame[2] : below[Top::media - 1U].normal(); }

    auto average() const -> Energy { return covering.mean; }

    auto mirrored_share(const float) const -> float { return covering.mean.mirrored_share(); }

    auto evaluate(const float3 light, const float radius = 0.0F) const -> Scattered {
        const float cosine = metal::dot(light, top.frame[2]);
        const float index = top.index();
        const bool above = coverage > 0.0F && cosine > 0.0F;
        const float3 inside = above ? refracted(light, top.frame[2], index) : light;
        const float measure = above ? cosine / (index * index * metal::dot(inside, top.frame[2])) : 1.0F;
        const float3 arriving = above ? top.entered(cosine) * top.tint(cosine) : float3(1.0F);
        const auto reflected = [&]() -> Scattered {
            const float held = covering.trap.held(top, below[0], cosine) / covering.trap.mean;
            const Scattered own = top.evaluate(view, light, radius);
            return {coverage * own.value + M_1_PI_F * cosine * held * arriving * covering.repeated.reflected, covering.mirrored * own.density};
        };
        const auto passed = [&](const uint medium, const Scattered sum) {
            const bool first = medium == 0U;
            const float3 share = first ? measure * (covering.through * arriving + shared(coverage)) : float3(1.0F - coverage);
            const float drawn = first ? measure * rec709_luma(covering.through + shared(coverage)) : 1.0F - coverage;
            const auto seen = [&] {
                const Scattered under = below[medium].evaluate(first ? inside : light, first && above ? radius / index : radius);
                return sum + Scattered{share * under.value, drawn * under.density};
            };
            return drawn > 0.0F ? seen() : sum;
        };
        return fold(Steps<uint(Top::media)>(), above ? reflected() : Scattered{M_1_PI_F * metal::abs(cosine) * covering.repeated.transmitted, 0.0F}, passed);
    }

    auto sample(const float3 random) const -> float3 {
        const Choice own = chosen(random.x, safe_div(covering.mirrored, outgoing.glossy));
        const Choice covered = chosen(own.rest, safe_div(rec709_luma(covering.through + shared(coverage)) * below[0].outgoing.glossy, outgoing.glossy - covering.mirrored));
        const auto leaving = [&] {
            const uint medium = covered.first ? 0U : Top::media - 1U;
            const float3 inside = below[medium].sample(float3(covered.rest, random.yz));
            const float slope = metal::dot(inside, top.frame[2]);
            const float rarity = 1.0F / top.index();
            const float3 bent = refraction_cosine(slope, rarity) > 0.0F ? refracted(inside, top.frame[2], rarity) : float3(0.0F);
            return medium == 0U && coverage > 0.0F && slope > 0.0F ? bent : inside;
        };
        return own.first ? top.sample(view, float3(own.rest, random.yz)) : leaving();
    }

    static auto shared(const float covered) -> float { return Top::media == 1U ? 1.0F - covered : 0.0F; }
};

template <typename Top, typename Below>
struct Over {
    Top top;
    Below below;

    auto operator()(const Passage passage) const {
        using Beneath = decltype(below(passage));
        using Lobes = Over_lobes<Top, Beneath>;
        const Top layer = top.immersed(passage);
        const float cosine = metal::dot(passage.view, layer.frame[2]);
        const float coverage = passage.within || cosine <= 0.0F ? 0.0F : layer.weight;
        const float shared = Lobes::shared(coverage);
        const auto seen = fold(Steps<uint(Top::media)>(), metal::array<Beneath, Top::media>{}, [&](const uint medium, metal::array<Beneath, Top::media> held) {
            const bool present = medium == 0U ? coverage + shared > 0.0F : coverage < 1.0F;
            held[medium] = present ? below(medium == 0U && coverage > 0.0F ? layer.beneath(passage) : passage) : held[medium];
            return held;
        });
        const auto exposed = seen[Top::media - 1U];
        const Covering covering = coverage > 0.0F ? Covering::between(layer, seen[0], coverage, cosine) : Covering{.mean = exposed.average()};
        const float3 own = coverage > 0.0F ? layer.own(coverage * (1.0F - layer.entered(cosine))).upward : float3(0.0F);
        const Outgoing added{covering.mirrored, rec709_luma(own + covering.repeated.reflected), rec709_luma(covering.repeated.transmitted), float3(0.0F), float3(0.0F)};
        return Lobes{layer, seen, passage.view, coverage, covering, added + seen[0].outgoing * (covering.through + shared) + exposed.outgoing * (1.0F - coverage - shared)};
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
};

template <typename Lobes>
struct Response {
    Lobes lobes;
    metal::float3x3 horizon;
    float total;

    auto emitted() const -> float3 { return lobes.outgoing.emitted; }

    auto operator()(const float4 light) const -> float3 { return lobes.evaluate(light.xyz, light.w).value; }

    auto evaluate(const float3 light, const float radius = 0.0F) const -> Scattered {
        const Scattered scattered = lobes.evaluate(light, radius);
        const float cosine = metal::dot(light, horizon[2]);
        const float spread = metal::max(cosine * lobes.outgoing.upward, -cosine * lobes.outgoing.downward);
        return {scattered.value, safe_div(metal::fma(M_1_PI_F, spread, scattered.density), total)};
    }

    auto drawn(const float3 random) const -> Drawn {
        const Choice glossy = chosen(random.x, safe_div(lobes.outgoing.glossy, total));
        const Choice upward = chosen(glossy.rest, safe_div(lobes.outgoing.upward, total - lobes.outgoing.glossy));
        const auto spread = [&]() -> Drawn {
            const float3 above = cone_sample(horizon, metal::sqrt(1.0F - random.y), random.z);
            const float buried = rec709_luma(lobes.outgoing.entering);
            return {upward.first ? above : metal::reflect(above, horizon[2]), !upward.first && upward.rest * (lobes.outgoing.downward + buried) < buried};
        };
        return glossy.first ? Drawn{lobes.sample(float3(glossy.rest, random.yz)), false} : spread();
    }

    auto weighed(const Drawn towards, const Scattered scattered) const -> Sampled {
        const float3 entering = lobes.outgoing.entering * safe_div(total, rec709_luma(lobes.outgoing.entering));
        const float3 value = scattered.density > FLT_MIN ? scattered.value / scattered.density : float3(0.0F);
        return {towards.direction, towards.enters ? entering : value, towards.enters ? 0.0F : scattered.density, towards.enters};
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
        return fold(Steps<Taps>(), float3(0.0F), traced) / float(Taps);
    }

    template <uint Taps = 4U, typename Emitter, typename Sequence>
    auto illuminated(const Emitter emitter, const float3 point, const Sequence sequence) const -> float3 {
        const auto balanced = [&](const uint tap, const float3 sum) {
            const float3 random = sequence.triple(tap);
            const auto placed = emitter.sample(point, random.yz);
            const Scattered seen = evaluate(placed.direction);
            const Sampled traced = sample(random);
            const auto found = emitter.found(point, traced.direction);
            return sum + seen.value * placed.radiance * safe_div(1.0F, placed.density + seen.density) + traced.throughput * found.radiance * safe_div(traced.density, traced.density + found.density);
        };
        return fold(Steps<Taps>(), float3(0.0F), balanced) / float(Taps);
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
    return {lobes, basis(lobes.normal()), lobes.outgoing.total()};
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
