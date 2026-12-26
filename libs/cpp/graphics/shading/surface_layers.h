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
constexpr constant float least_bend = 0x1p-14F;
constexpr constant float unbounded_depth = 1.0e+6F;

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
    Glints glints = {};
    metal_spectral_quadrature spectrum = wavelength_bundle();
};

struct Energy {
    float3 mirrored;
    float3 spread;
    float3 passed;
    float3 upward;
    float3 downward;
    float3 entering;
    float3 emitted;

    friend auto operator+(const Energy a, const Energy b) -> Energy {
        return {a.mirrored + b.mirrored, a.spread + b.spread, a.passed + b.passed, a.upward + b.upward, a.downward + b.downward, a.entering + b.entering, a.emitted + b.emitted};
    }

    friend auto operator*(const Energy a, const Sheet layer) -> Energy {
        const auto [up, down] = layer;
        return {a.mirrored * up, a.spread * up, a.passed * down, a.upward * up, a.downward * down, a.entering * down, a.emitted * up};
    }

    auto glossy() const -> float3 { return mirrored + passed; }

    auto reflected() const -> float3 { return mirrored + upward; }

    auto transmitted() const -> float3 { return passed + downward; }

    auto total() const -> float { return rec709_luma(reflected() + transmitted() + entering); }

    auto mirrored_share() const -> float { return safe_div(rec709_luma(mirrored), rec709_luma(reflected())); }

    auto alpha() const -> float { return safe_div(rec709_luma(spread), rec709_luma(mirrored), 1.0F); }
};

static inline auto slant(const float index, const float cosine = Visible_facets::at(0.0F).cosine) -> float { return 1.0F / metal::max(refraction_cosine(cosine, index), FLT_EPSILON); }

template <typename Ratio>
static inline auto bending(const Ratio ratio) -> Ratio {
    return 1.0F + metal::copysign(metal::max(metal::abs(ratio - 1.0F), least_bend), ratio - 1.0F);
}

struct Interface {
    float beneath;
    float ambient = 1.0F;
    Film film = {};
    Seen_bundle light = {};

    [[gnu::always_inline]] static auto of(const metal_surface_properties surface, const Passage passage, const bool within, const bool dispersed) -> Interface {
        const float ratio = bending(surface.ior / passage.ior);
        const float amplitude = metal::copysign(metal::sqrt(metal::min(surface.specular.a * normal_reflectance(ratio), strongest_reflectance)), ratio - 1.0F);
        const float weighted = (1.0F + amplitude) / (1.0F - amplitude);
        const float inner = passage.ior * metal::mix(metal::max(weighted, 1.0F / weighted), weighted, metal::max(surface.transmission.a, float(within)));
        const Film film{surface.film_weight, {.thickness = surface.film_thickness, .index = surface.film_ior}};
        return Interface{.beneath = metal::select(inner, passage.ior, within), .ambient = metal::select(passage.ior, inner, within), .film = film}.lit(passage, dispersed);
    }

    auto lit(const Passage passage, const bool dispersed = false) const -> Interface {
        const bool spectral = dispersed || film.weight * film.layer.thickness > 0.0F;
        return with<&Interface::light>(*this, spectral ? seen_bundle(passage.spectrum(0U)) : Seen_bundle{});
    }

    auto operator()(const float cosine) const -> float3 { return film(cosine, ambient, Phasor(beneath), light, float3(dielectric_fresnel(cosine, beneath, ambient))); }

    auto entered(const Visible_facets at) const -> float3 { return 1.0F - (1.0F - at.lost) * (*this)(at.cosine); }
};

// --- [LAYERS]

struct Fibers {
    enum : uint { media = 1U, mirrors = 0U };

    Microflakes flakes;

    auto immersed(const Passage) const -> Fibers { return *this; }

    template <typename... At>
    auto entered(const At... cosine) const -> float3 {
        return float3(1.0F - flakes.reflected(cosine...));
    }

    template <typename... At>
    auto trapped(const float alpha_beneath, const At... cosine) const -> float {
        return flakes.trapped(alpha_beneath, cosine...);
    }

    auto evaluate(const float3 view, const float3 light, const float) const -> Scattered { return {.value = float3(flakes(view, light))}; }
};

struct Lacquer {
    enum : uint { media = 2U, mirrors = 1U };

    Microfacets facets;
    Interface interface;

    [[gnu::always_inline]] auto immersed(const Passage outer) const -> Lacquer {
        return {facets.widened(outer.variance), Interface{.beneath = metal::max(interface.beneath, outer.ior), .ambient = outer.ior, .film = interface.film}.lit(outer)};
    }

    template <typename... At>
    auto entered(const At... cosine) const -> float3 {
        return interface.entered(facets.visible(cosine...));
    }

    template <typename... At>
    auto trapped(const float alpha_beneath, const At... cosine) const -> float {
        return coat_trapped_energy(interface.beneath / interface.ambient, alpha_beneath, facets.leaned(cosine)...);
    }

    auto evaluate(const float3 view, const float3 light, const float radius) const -> Scattered { return facets.mirrored(view, light, radius, interface); }
};

template <typename Lobe>
struct Layer {
    Lobe lobe;
    metal::float3x3 frame;
    float weight;
    float ior = 0.0F;
    float variance = 0.0F;
    float darkening = 1.0F;
    float3 tint = 1.0F;
    float3 underside = 1.0F;

    template <typename... At>
    auto passed(const float index, const At... cosine) const -> float3 {
        return metal::powr(tint, float3(0.5F * slant(index, cosine...)));
    }

    auto own(const float3 turned, const float added) const -> Energy {
        const float3 mirrored = float(Lobe::mirrors) * turned;
        return {.mirrored = mirrored, .spread = metal::min(metal::sqrt(variance + added), 1.0F) * mirrored, .upward = (1.0F - float(Lobe::mirrors)) * underside * turned};
    }
};

static inline auto fuzz_layer(const float weight, const float3 color, const float roughness, const metal::float3x3 frame) -> Layer<Fibers> {
    return {.lobe = {Microflakes::upright(roughness)}, .frame = frame, .weight = weight, .underside = color};
}

static inline auto coat_layer(const metal_surface_properties surface, const metal::float3x3 frame) -> Layer<Lacquer> {
    const Microfacets facets = Microfacets::rough(surface.coat_roughness, surface.coat_anisotropy);
    return {
        .lobe = {facets, {.beneath = surface.coat_ior}},
        .frame = frame,
        .weight = surface.coat.a,
        .ior = surface.coat_ior,
        .variance = facets.mean_variance(),
        .darkening = surface.coat_darkening,
        .tint = metal::max(surface.coat.rgb, FLT_MIN),
    };
}

// --- [BASE]

struct Substance {
    float3 tint;
    float3 buried;
    float3 depth;
    float4 indices;
    Conductor conductor;
    Phasor conductor_index;
    Rough_diffuse opaque;
    Sheet interior;
    Hazy_facets facets;
    Interface interface;
    float conducting;
    float conductance;
    float transmitting;
    float walled;
    float index;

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
    Glints glints;
    float3 body;
    float3 repeated;
    Sheet strayed;
    Energy outgoing;

    auto normal() const -> float3 { return frame[2]; }

    auto average() const -> Energy { return substance.energy(substance.facets.visible(), substance.buried); }

    auto mirrored_share(const float cosine) const -> float { return substance.energy(substance.facets.visible(cosine), substance.buried).mirrored_share(); }

    auto returning() const -> float3 { return float3(-view.xy, view.z); }

    auto diffused(const float3 light) const -> float3 {
        const float3 facing(light.xy, metal::abs(light.z));
        const float above = float(light.z > 0.0F);
        const Visible_facets at = substance.facets.visible(facing);
        const auto entered = [&] { return substance.interface.entered(at) * metal::mix(substance.interior.transmitted, substance.interior.reflected + substance.opaque(view, facing), above); };
        const auto solid = [&] { return strayed.reflected * substance.facets.strayed(substance.index, facing.z); };
        const float3 upward = repeated * at.lost + (substance.clear() > 0.0F ? solid() : float3(0.0F));
        return M_1_PI_F * facing.z * (metal::mix(strayed.transmitted, upward, above) + (metal::any(body > 0.0F) ? body * entered() : float3(0.0F)));
    }

    auto mirrored(const float3 light, const float radius) const -> Scattered {
        const auto lobe = [&](const float3 seen) { return substance.facets.mirrored(seen, light, radius, [&](const float cosine) { return substance.reflectance(cosine); }); };
        const Scattered seen = mixed(retroreflection, [&] { return lobe(view); }, [&] { return lobe(returning()); });
        return {glints(substance.facets.core, safe_normalize(view + light), radius) * seen.value, rec709_luma(outgoing.mirrored) * seen.density};
    }

    auto refracted(const float3 light) const -> Scattered {
        const auto between = [&](const float index) {
            const float3 joined = -safe_normalize(view + index * light);
            return metal::copysign(joined, joined * joined.z);
        };
        const bool dispersed = metal::any(substance.indices != substance.index);
        const Steps<wavelength_lanes> lanes(dispersed ? wavelength_lanes : 1U);
        const Scattered bent = fold(lanes, Scattered{}, [&](const uint lane, const Scattered sum) {
            const float index = substance.indices[lane];
            const float2 response = substance.facets.refracted(view, light, between(index), index);
            return sum + Scattered{response.x * (dispersed ? substance.interface.light.colors[int(lane)] : float3(1.0F)), response.y / float(lanes.count)};
        });
        return {(1.0F - substance.interface(metal::dot(view, between(substance.index)))) * substance.through(view.z) * bent.value, bent.density};
    }

    auto passed(const float3 light, const float radius) const -> Scattered {
        const auto wall = [&] { return substance.wall_facets().mirrored(view, float3(light.xy, -light.z), radius, [&](const float cosine) { return substance.wall(cosine).transmitted; }); };
        const Scattered seen = mixed(substance.walled, [&] { return refracted(light); }, wall);
        return {substance.clear() * seen.value, rec709_luma(outgoing.passed) * seen.density};
    }

    auto evaluate(const float3 toward, const float radius = 0.0F) const -> Scattered {
        const float3 light = toward * frame;
        const auto below = [&] { return substance.clear() > 0.0F ? passed(light, radius) : Scattered{}; };
        const auto lit = [&] { return (light.z > 0.0F ? mirrored(light, radius) : below()) + Scattered{.value = diffused(light)}; };
        return view.z > 0.0F && light.z != 0.0F ? lit() : Scattered{};
    }

    template <typename Surroundings>
    [[gnu::always_inline]] auto lit(const Surroundings around) const -> float3 {
        const auto sparkle = [&](const float3 toward, const float radius) { return glints(substance.facets.core, safe_normalize(view + toward * frame), radius); };
        const auto arriving = [&](const Hazy_facets facets, const float3 toward) {
            return facets.over([&](const Microfacets lobe) { return around.reflected(Mirror_lobe::about(frame * toward, metal::copysign(1.0F, toward.z) * normal(), lobe.alpha()), sparkle); });
        };
        const auto mirror = [&] { return mixed(retroreflection, [&] { return arriving(substance.facets, returning()); }, [&] { return arriving(substance.facets, view); }); };
        const auto beyond = [&] {
            const auto bent = [&](const float index) {
                const float bend = 0.5F * (1.0F - 1.0F / index);
                return arriving(substance.facets.scaled(bend * bend), metal::refract(-view, float3(0.0F, 0.0F, 1.0F), 1.0F / index));
            };
            const bool dispersed = metal::any(substance.indices != substance.index);
            const auto split = [&](const uint lane, const float3 sum) { return sum + bent(substance.indices[lane]) * (dispersed ? substance.interface.light.colors[int(lane)] : float3(1.0F)); };
            return mixed(
                substance.walled, [&] { return fold(Steps<wavelength_lanes>(dispersed ? wavelength_lanes : 1U), float3(0.0F), split); }, [&] { return arriving(substance.wall_facets(), -view); });
        };
        const float3 spread = outgoing.upward * around.irradiance(normal()) + (metal::any(outgoing.downward > 0.0F) ? outgoing.downward * around.irradiance(-normal()) : float3(0.0F));
        return M_1_PI_F * spread + outgoing.mirrored * mirror() + (metal::any(outgoing.passed > 0.0F) ? outgoing.passed * beyond() : float3(0.0F));
    }

    auto sample(const float3 random) const -> float3 {
        const Choice above = chosen(random.x, safe_div(rec709_luma(outgoing.mirrored), rec709_luma(outgoing.glossy())));
        const auto mirror = [&] {
            const Choice back = chosen(above.rest, retroreflection);
            return substance.facets.drawn(back.rest).reflection(metal::select(view, returning(), bool3(back.first)), random.yz);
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

    auto glass() const -> Scattering_body { return {tint_depth() * safe_div(1.0F, surface.transmission_depth), surface.scattering.rgb, surface.scattering.a}; }

    auto tint_depth() const -> float3 { return -metal::log(metal::max(surface.transmission.rgb, FLT_MIN)); }

    auto fleshy() const -> float { return (1.0F - surface.transmission.a) * surface.subsurface.a; }

    auto entered(const Passage passage) const -> float { return float(passage.walked) * (1.0F - surface.thin_wall) * fleshy(); }

    [[gnu::always_inline]] auto substance(const Passage passage) const -> Substance {
        const float thin = surface.thin_wall;
        const float solid = (1.0F - thin) * fleshy();
        const float clouded = (1.0F - thin) * surface.transmission.a;
        const bool within = passage.within && surface.transmission.a > 0.0F;
        const bool deep = surface.thickness <= 0.0F && surface.transmission_depth > 0.0F && clouded > 0.0F && metal::any(surface.scattering.rgb > 0.0F);
        const float thickness = (deep ? unbounded_depth : surface.thickness) * float(!passage.walked && !within);
        const float walled = metal::max(thin, float(thickness > 0.0F));
        const bool dispersed = surface.dispersion * surface.transmission.a * (1.0F - walled) > 0.0F;
        const Interface interface = Interface::of(surface, passage, within, dispersed);
        const float ratio = bending(surface.ior / passage.ior);
        const float4 indices = dispersed ? bending(refractive_index(surface.ior, surface.dispersion)(interface.light.at) / passage.ior) : float4(ratio);
        const Sheet leaf = flesh().leaf() * (thin * fleshy() * surface.subsurface.rgb);
        const Sheet body = solid > 0.0F ? flesh().sheet(metal::select(INFINITY, thickness, thickness > 0.0F)) * solid : Sheet{};
        const Sheet cloud = clouded * thickness > 0.0F ? glass().cloud(thickness, slant(ratio)) * clouded : Sheet{};
        const Conductor conductor{surface.conductor.rgb, float3(surface.edge)};
        return {
            .tint = surface.specular.rgb,
            .buried = body.reflected * float(passage.walked),
            .depth = metal::mix(glass().extinction * thickness, tint_depth() * metal::mix(0.5F, 1.0F, walled), metal::max(thin, float(surface.transmission_depth <= 0.0F))),
            .indices = metal::select(indices, 1.0F / indices, bool4(within)),
            .conductor = conductor,
            .conductor_index = surface.film_weight * surface.film_thickness * surface.conductor.a > 0.0F ? conductor.refractive_index(interface.light.at) : Phasor(1.0F),
            .opaque = {surface.base.rgb * (surface.base.a * (1.0F - surface.transmission.a - fleshy())), surface.diffuse_roughness},
            .interior = leaf + cloud + body * float(!passage.walked),
            .facets =
                {
                    .core = Microfacets::rough(surface.roughness, surface.anisotropy, passage.variance),
                    .broad = Microfacets::rough(metal::mix(surface.roughness, 1.0F, surface.haze_spread), (1.0F - 2.0F * surface.haze_crossing) * surface.anisotropy, passage.variance),
                    .haze = surface.haze,
                },
            .interface = interface,
            .conducting = surface.conductor.a,
            .conductance = surface.conductor_weight,
            .transmitting = surface.transmission.a,
            .walled = walled,
            .index = metal::select(ratio, 1.0F / ratio, within),
        };
    }

    [[gnu::always_inline]] auto operator()(const Passage passage) const -> Base_lobes {
        const Substance held = substance(passage);
        const float3 view = passage.view * frame;
        const Visible_facets at = held.facets.visible(view);
        const Visible_facets around = held.facets.visible();
        const float3 crossing = (1.0F - held.conducting) * held.interface.entered(at);
        const Energy own{.entering = entered(passage) * crossing, .emitted = surface.emission.rgb * surface.emission.a};
        return {
            .substance = held,
            .frame = frame,
            .view = view,
            .retroreflection = surface.retroreflection,
            .glints = passage.glints,
            .body = crossing / held.interface.entered(around),
            .repeated = held.repeated() * (at.lost / around.lost),
            .strayed = held.clear() > 0.0F ? held.strayed(at, view.z) : Sheet{},
            .outgoing = held.energy(at, float3(0.0F)) + own,
        };
    }
};

// --- [STACKS]

struct Trap {
    float index;
    float alpha;
    float escaping;
    float mean;

    template <typename Lobe, typename Below>
    auto held(const Lobe& lobe, const Below& below, const float cosine) const -> float {
        return metal::mix(1.0F - escaping, lobe.trapped(alpha, cosine), below.mirrored_share(refraction_cosine(cosine, index)));
    }
};

template <typename Lobe, typename Surroundings>
struct Covered_surroundings {
    Surroundings around;
    Layer<Lobe> top;
    float index;
    float3 outward;

    template <typename Sparkle>
    auto reflected(const Mirror_lobe lobe, const Sparkle sparkle) const -> float3 {
        const auto within = [&](const float3 direction, const float radius) { return sparkle(refracted(direction, top.frame[2], index), radius / index); };
        const float slope = metal::dot(lobe.axis, top.frame[2]);
        const auto leaving = [&] {
            const float cosine = refraction_cosine(lobe.cosine, 1.0F / index);
            const float freed = 1.0F - top.lobe.trapped(lobe.facets, cosine);
            return freed * top.passed(index, cosine) * around.reflected(lobe.refracted(refracted(lobe.axis, top.frame[2], 1.0F / index), index), within);
        };
        return slope > 0.0F ? leaving() : around.reflected(lobe, sparkle);
    }

    auto irradiance(const float3 normal) const -> float3 { return metal::select(float3(1.0F), outward, bool3(metal::dot(normal, top.frame[2]) > 0.0F)) * around.irradiance(normal); }
};

template <typename Lobe, typename Below>
struct Over_lobes {
    Layer<Lobe> top;
    metal::array<Below, Lobe::media> below;
    float3 view;
    float coverage;
    Energy own;
    float3 through;
    float3 outward;
    Sheet repeated;
    Trap trap;
    Energy mean;
    Energy outgoing;

    auto normal() const -> float3 { return metal::select(below[Lobe::media - 1U].normal(), top.frame[2], bool3(coverage > 0.0F)); }

    auto average() const -> Energy { return coverage > 0.0F ? mean : below[Lobe::media - 1U].average(); }

    auto mirrored_share(const float cosine) const -> float { return coverage > 0.0F ? mean.mirrored_share() : below[Lobe::media - 1U].mirrored_share(cosine); }

    static auto reaching(const uint medium, const float3 covered, const float covering) -> float3 { return float(medium == 0U) * covered + float(medium + 1U == Lobe::media) * (1.0F - covering); }

    auto evaluate(const float3 light, const float radius = 0.0F) const -> Scattered {
        const float cosine = metal::dot(light, top.frame[2]);
        const bool above = coverage > 0.0F && cosine > 0.0F;
        const float index = metal::select(1.0F, trap.index, above);
        const float3 inside = refracted(light, top.frame[2], index);
        const float measure = safe_div(cosine, index * index * metal::dot(inside, top.frame[2]), 1.0F);
        const float3 crossing = above ? top.lobe.entered(cosine) * top.passed(index, cosine) : float3(1.0F);
        const auto returned = [&]() -> Scattered {
            const Scattered reflected = top.lobe.evaluate(view * top.frame, light * top.frame, radius);
            const float3 repeating = M_1_PI_F * cosine * trap.held(top.lobe, below[0], cosine) * crossing * repeated.reflected;
            return {coverage * top.underside * reflected.value + repeating, rec709_luma(own.mirrored) * reflected.density};
        };
        const auto passed = [&](const uint medium, const Scattered sum) {
            const float bends = float(medium == 0U);
            const float3 share = reaching(medium, measure * through * crossing, coverage);
            const auto seen = [&] {
                const Scattered under = below[medium].evaluate(metal::mix(light, inside, bends), metal::mix(radius, radius / index, bends));
                const float3 glossy = below[medium].outgoing.glossy();
                return sum + Scattered{share * under.value, safe_div(rec709_luma(reaching(medium, measure * through, coverage) * glossy), rec709_luma(glossy)) * under.density};
            };
            return metal::any(share > 0.0F) ? seen() : sum;
        };
        return fold(Steps<uint(Lobe::media)>(), above ? returned() : Scattered{.value = M_1_PI_F * metal::abs(cosine) * repeated.transmitted}, passed);
    }

    template <typename Surroundings>
    [[gnu::always_inline]] auto lit(const Surroundings around) const -> float3 {
        const auto covered = [&] {
            const float3 spread = own.upward * around.irradiance(top.frame[2]) + (metal::any(own.downward > 0.0F) ? own.downward * around.irradiance(-top.frame[2]) : float3(0.0F));
            const float3 passed = M_1_PI_F * spread + through * below[0].lit(Covered_surroundings<Lobe, Surroundings>{around, top, trap.index, outward});
            if constexpr (Lobe::mirrors == 1U) {
                return passed + own.mirrored * around.reflected(Mirror_lobe::about(metal::reflect(-view, top.frame[2]), top.frame[2], top.lobe.facets.alpha()), Glints{});
            } else {
                return passed;
            }
        };
        return (coverage > 0.0F ? covered() : float3(0.0F)) + (coverage < 1.0F ? (1.0F - coverage) * below[Lobe::media - 1U].lit(around) : float3(0.0F));
    }

    auto sample(const float3 random) const -> float3 {
        const float glossy = rec709_luma(outgoing.glossy());
        const float mirrored = rec709_luma(own.mirrored);
        const Choice mirror = chosen(random.x, safe_div(mirrored, glossy));
        const Choice covered = chosen(mirror.rest, safe_div(rec709_luma(reaching(0U, through, coverage) * below[0].outgoing.glossy()), glossy - mirrored));
        const auto leaving = [&] {
            const uint medium = uint(!covered.first) * (Lobe::media - 1U);
            const float3 inside = below[medium].sample(float3(covered.rest, random.yz));
            const float slope = metal::dot(inside, top.frame[2]);
            const float rarity = metal::select(1.0F, 1.0F / trap.index, medium == 0U && slope > 0.0F);
            return float(refraction_cosine(slope, rarity) > 0.0F) * refracted(inside, top.frame[2], rarity);
        };
        if constexpr (Lobe::mirrors == 1U) {
            return mirror.first ? top.frame * top.lobe.facets.reflection(view * top.frame, random.yz) : leaving();
        } else {
            return leaving();
        }
    }
};

template <typename Top, typename Below>
struct Over;

template <typename Lobe, typename Below>
struct Over<Layer<Lobe>, Below> {
    Layer<Lobe> top;
    Below below;

    [[gnu::always_inline]] auto operator()(const Passage passage) const {
        const Layer<Lobe> layer = with<&Layer<Lobe>::lobe>(top, top.lobe.immersed(passage));
        const float index = metal::max(layer.ior / passage.ior, 1.0F);
        const float cosine = metal::dot(passage.view, layer.frame[2]);
        const float coverage = layer.weight * float(!passage.within && cosine > 0.0F);
        const float variance = passage.variance + crossing_spread(1.0F - 1.0F / index) * (layer.variance + passage.variance);
        const auto beneath = [&] { return with<&Passage::view, &Passage::ior, &Passage::variance>(passage, refracted(passage.view, layer.frame[2], index), passage.ior * index, variance); };
        const auto seen = fold(Steps<uint(Lobe::media)>(),
            decltype(Over_lobes<Lobe, decltype(below(passage))>::below){},
            [&](const uint medium, decltype(Over_lobes<Lobe, decltype(below(passage))>::below) held) __attribute__((always_inline)) {
                const bool present = metal::any(Over_lobes<Lobe, decltype(below(passage))>::reaching(medium, float3(coverage), coverage) > 0.0F);
                held[medium] = present ? below(medium == 0U ? beneath() : passage) : held[medium];
                return held;
            });
        const auto covered = [&]() __attribute__((always_inline)) -> Over_lobes<Lobe, decltype(below(passage))> {
            const Energy base = seen[0].average();
            const float3 crossing = layer.lobe.entered();
            const float3 leaving = layer.passed(index);
            const float open = rec709_luma(crossing);
            const float escaping = open / (index * index);
            const float trapped = metal::mix(open * (1.0F - escaping), layer.lobe.trapped(base.alpha()), base.mirrored_share());
            const Trap trap{.index = index, .alpha = base.alpha(), .escaping = escaping, .mean = metal::clamp(trapped / open, FLT_EPSILON, 1.0F)};
            const float3 bounced = layer.underside * leaving * leaving * base.reflected();
            const float3 settled = bounced / (1.0F - (1.0F - escaping) * bounced);
            const Sheet settling{base.reflected() * metal::mix(float3(1.0F), escaping * settled, layer.darkening), base.transmitted() * settled * layer.darkening};
            const auto exchanged = [&](const float3 entering, const float3 out) { return Energy{.upward = entering * out * settling.reflected, .downward = entering * settling.transmitted}; };

            const float3 inward = coverage * crossing * leaving;
            const float3 outward = leaving * (1.0F - trap.mean);
            const Sheet first{1.0F - coverage + inward * outward, 1.0F - coverage + inward};
            const float3 through = coverage * layer.lobe.entered(cosine) * layer.passed(index, cosine);
            const Energy repeated = exchanged(through * trap.held(layer.lobe, seen[0], cosine), float3(1.0F));
            const Energy own = layer.own(coverage * (1.0F - layer.lobe.entered(cosine)), passage.variance);
            const auto emerging = [&](const uint medium, const Energy sum) {
                const Energy leaves = seen[medium].outgoing;
                const float3 share = Over_lobes<Lobe, decltype(below(passage))>::reaching(medium, through, coverage);
                return sum + with<&Energy::upward>(leaves * Sheet{share, share}, leaves.upward * Over_lobes<Lobe, decltype(below(passage))>::reaching(medium, through * outward, coverage));
            };
            return {
                .top = layer,
                .below = seen,
                .view = passage.view,
                .coverage = coverage,
                .own = own + repeated * Sheet{leaving, float3(1.0F)},
                .through = through,
                .outward = outward,
                .repeated = {repeated.upward / (trap.mean * open), repeated.downward},
                .trap = trap,
                .mean = layer.own(coverage * (1.0F - crossing), passage.variance) + base * first + exchanged(inward * trap.mean, leaving),
                .outgoing = fold(Steps<uint(Lobe::media)>(), own + repeated, emerging),
            };
        };
        const auto exposed = seen[Lobe::media - 1U];
        return coverage > 0.0F ? covered() : Over_lobes<Lobe, decltype(below(passage))>{.top = layer, .below = seen, .view = passage.view, .trap = {.index = 1.0F}, .outgoing = exposed.outgoing};
    }
};

template <typename Top, typename Below>
Over(Top, Below) -> Over<Top, Below>;

// --- [RESPONSE]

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

    auto evaluate(const float3 light, const float radius = 0.0F) const -> Scattered {
        const Scattered scattered = lobes.evaluate(light, radius);
        const float cosine = metal::dot(light, horizon[2]);
        const float spread = metal::max(cosine * rec709_luma(lobes.outgoing.upward), -cosine * rec709_luma(lobes.outgoing.downward));
        return {scattered.value, safe_div(metal::fma(M_1_PI_F, spread, scattered.density), total)};
    }

    template <typename Evaluate>
    auto sample(const float3 random, const Evaluate evaluated) const -> Sampled {
        const Energy held = lobes.outgoing;
        const float glossy = rec709_luma(held.glossy());
        const float entering = rec709_luma(held.entering);
        const Choice mirrored = chosen(random.x, safe_div(glossy, total));
        const Choice buried = chosen(mirrored.rest, safe_div(entering, total - glossy));
        const Choice upward = chosen(buried.rest, safe_div(rec709_luma(held.upward), rec709_luma(held.upward + held.downward)));
        const bool enters = !mirrored.first && buried.first;
        const auto spread = [&] {
            const float3 above = cone_sample(horizon, metal::sqrt(1.0F - random.y), random.z);
            return metal::select(metal::reflect(above, horizon[2]), above, bool3(!enters && upward.first));
        };
        const float3 direction = mirrored.first ? lobes.sample(float3(mirrored.rest, random.yz)) : spread();
        const Scattered seen = enters ? Scattered{} : evaluated(direction);
        return {
            .direction = direction,
            .throughput = safe_div(seen.value, float3(seen.density)) + float(enters) * safe_div(total, entering) * held.entering,
            .density = seen.density,
            .enters = enters,
        };
    }

    auto sample(const float3 random) const -> Sampled {
        return sample(random, [&](const float3 light) { return evaluate(light); });
    }

    template <typename Surroundings>
    [[gnu::always_inline]] auto lit(const Surroundings around) const -> float3 {
        return lobes.lit(around);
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

template <typename Lobes>
Response(Lobes, metal::float3x3, float) -> Response<Lobes>;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto layered(const metal_surface_properties surface, const metal::float3x3 frame, const metal::float3x3 coat_frame) {
    const float3 fuzz_normal = safe_normalize(metal::mix(frame[2], coat_frame[2], surface.coat.a));
    return Over{fuzz_layer(surface.fuzz.a, surface.fuzz.rgb, surface.fuzz_roughness, basis(fuzz_normal, frame[0])), Over{coat_layer(surface, coat_frame), Base{surface, frame}}};
}

template <typename Layers>
[[gnu::always_inline]] static inline auto viewed(const Layers layers, const Passage passage) {
    const auto lobes = layers(passage);
    return Response{lobes, basis(lobes.normal()), lobes.outgoing.total()};
}

}

#endif
