#pragma once

#ifdef __METAL_VERSION__
#include "flakes.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "lobes.h"
#include "properties.h"

namespace shading {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint wavelength_lanes = sizeof(float4) / sizeof(float);

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LIGHT_TRANSPORT]

static inline auto wavelength_bundle(const float offset = 0.5F, const float averaging = 1.0F) -> metal_spectral_quadrature {
    return {.shortest = visible_light.shortest, .longest = visible_light.longest, .count = wavelength_lanes, .offset = offset, .averaging = averaging};
}

struct Inner_wall {
    float3 normal = float3(0.0F);
    float share = 0.0F;
    float passed = 0.0F;
    float variance = 0.0F;

    auto open() const -> float { return 1.0F - share; }

    auto whole() const -> float { return open() + share * passed; }

    auto turned(const float3 direction) const -> float3 { return metal::reflect(direction, normal); }
};

struct Passage {
    float3 view;
    float ior = 1.0F;
    metal::float3x3 variance = metal::float3x3(0.0F);
    bool within = false;
    bool walked = false;
    Glints glints = {};
    float3 softened = float3(0.0F);
    Inner_wall inner = {};
    metal_spectral_quadrature spectrum = wavelength_bundle();
    uint lane = wavelength_lanes;

    auto observer() const -> Seen_bundle {
        const auto sample = spectrum(0U);
        const float4 weights = metal::select(float4(0.0F), float4(1.0F), uint4(0U, 1U, 2U, 3U) == lane);
        const metal::float4x3 selected(float3(weights.x), float3(weights.y), float3(weights.z), float3(weights.w));
        return lane < wavelength_lanes ? Seen_bundle{sample.at, selected} : seen_bundle(sample);
    }

    auto tangent_covariance(const metal::float3x3 frame) const -> float3 {
        const metal::float2x3 tangent(frame[0], frame[1]);
        const auto local = metal::transpose(tangent) * variance * tangent;
        return float3(local[0].x, local[1].y, local[0].y);
    }
};

struct Seen_light {
    float3 radiance;
    float3 mirrored;

    friend auto operator+(const Seen_light a, const Seen_light b) -> Seen_light { return {a.radiance + b.radiance, a.mirrored + b.mirrored}; }

    friend auto operator*(const Seen_light a, const float3 share) -> Seen_light { return {a.radiance * share, a.mirrored * share}; }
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

    friend auto operator*(const Energy a, const float share) -> Energy { return a * Sheet{float3(share), float3(share)}; }

    auto glossy() const -> float3 { return mirrored + passed; }

    auto reflected() const -> float3 { return mirrored + upward; }

    auto transmitted() const -> float3 { return passed + downward; }

    auto total() const -> float { return luminance(reflected() + transmitted() + entering); }

    auto mirrored_share() const -> float { return safe_div(luminance(mirrored), luminance(reflected())); }

    auto alpha() const -> float { return safe_div(luminance(spread), luminance(mirrored), 1.0F); }
};

static inline auto slant(const float index, const float cosine) -> float { return 1.0F / metal::max(refraction_cosine(cosine, index), FLT_EPSILON); }

static inline auto slant(const float index) -> float { return slant(metal::max(index, 1.0F), Visible_facets::at(0.0F).cosine); }

struct Interface {
    float beneath;
    float ambient = 1.0F;
    Film film = {};
    Seen_bundle light = {};
    bool split = false;

    static constexpr constant float least_contrast = 0x1p-14F;

    template <typename Ratio>
    static auto bending(const Ratio ratio) -> Ratio {
        return 1.0F + metal::copysign(metal::max(metal::abs(ratio - 1.0F), least_contrast), ratio - 1.0F);
    }

    [[gnu::always_inline]] static auto of(const metal_surface_properties surface, const Passage passage, const bool within, const bool dispersed) -> Interface {
        constexpr float strongest = 1.0F - 0x1p-12F;
        const float ratio = surface.ior / passage.ior;
        const float amplitude = metal::copysign(metal::sqrt(metal::min(surface.specular.a * surface_index_reflect(ratio), strongest)), ratio - 1.0F);
        const float weighted = (1.0F + amplitude) / (1.0F - amplitude);
        const float inner = passage.ior * metal::mix(metal::max(weighted, 1.0F / weighted), weighted, metal::max(surface.transmission.a, float(within)));
        const Film film{surface.film_weight, {.thickness = surface.film_thickness, .index = surface.film_ior}};
        return Interface{.beneath = metal::select(inner, passage.ior, within), .ambient = metal::select(passage.ior, inner, within), .film = film}.lit(passage, dispersed);
    }

    auto lit(const thread Passage& passage, const bool dispersed = false) const -> Interface {
        const bool alone = passage.lane < wavelength_lanes;
        const bool spectral = dispersed || (alone && film.weight * film.layer.thickness > 0.0F);
        return with<&Interface::light, &Interface::split>(*this, spectral ? passage.observer() : Seen_bundle{}, alone);
    }

    auto operator()(const float cosine, const float scale = 1.0F) const -> float3 {
        const float index = beneath * scale;
        return film(cosine, ambient, [=](const Wavelengths) { return Phasor(index); }, light, split, float3(dielectric_fresnel(cosine, index, ambient)));
    }

    auto entered(const Visible_facets at) const -> float3 { return 1.0F - (1.0F - at.lost) * (*this)(at.cosine); }
};

// --- [LAYERS]

struct Fibers {
    enum : uint { media = 1U, mirrors = 0U };

    Microflakes flakes;

    auto immersed(const Passage, const metal::float3x3) const -> Fibers { return *this; }

    auto index() const -> float { return 1.0F; }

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

    static auto trapped_energy(const float index, const float alpha_beneath, const float leaned) -> float {
        return index < 1.0F ? dielectric_fresnel(leaned, index) : 1.0F - rational(freed, float3(leaned, alpha_beneath, 1.0F / index));
    }

    static auto trapped_energy(const float index, const float alpha_beneath) -> float {
        return index < 1.0F ? mean_dielectric_fresnel(index) : rational(mean_trapped, float3(0.0F, alpha_beneath, 1.0F / index));
    }

    // --- [RESPONSE]

    [[gnu::always_inline]] auto immersed(const Passage outer, const metal::float3x3 frame) const -> Lacquer {
        return {facets.widened(outer.tangent_covariance(frame)), with<&Interface::ambient>(interface, outer.ior).lit(outer)};
    }

    auto index() const -> float { return interface.beneath / interface.ambient; }

    auto entered() const -> float3 { return index() < 1.0F ? float3(1.0F - mean_dielectric_fresnel(index())) : interface.entered(facets.visible()); }

    auto entered(const float3 direction) const -> float3 { return refraction_cosine(direction.z, index()) > 0.0F ? interface.entered(facets.visible(direction)) : float3(0.0F); }

    template <typename... At>
    auto trapped(const float alpha_beneath, const At... at) const -> float {
        return trapped_energy(index(), alpha_beneath, facets.leaned(at)...);
    }

    auto evaluate(const float3 view, const float3 light, const float radius) const -> Scattered { return facets.mirrored(view, light, radius, interface); }

private:
    // --- [MONTE_CARLO_FITS]

    static constexpr constant Rational<8U, 4U> freed{
        {{1.2398F, {3, 0, 3}}, {-0.19796F, {3, 0, 2}}, {0.00867F, {3, 0, 0}}, {0.6508F, {2, 3, 1}}, {-0.92135F, {2, 2, 1}}, {3.33891F, {0, 2, 3}}, {-0.76761F, {0, 2, 2}}, {0.09188F, {0, 1, 0}}},
        {{1.0F, {3, 0, 3}}, {0.00844F, {1, 0, 2}}, {2.41575F, {0, 2, 1}}, {0.22054F, {0, 1, 0}}}
    };
    static constexpr constant Rational<4U, 4U> mean_trapped{
        {{0.05824F, {0, 0, 0}}, {-0.05141F, {0, 0, 1}}, {1.9348F, {0, 1, 1}}, {-1.88778F, {0, 1, 3}}}, {{1.0F, {0, 2, 1}}, {-0.31409F, {0, 4, 2}}, {0.44452F, {0, 1, 0}}, {0.55884F, {0, 0, 1}}}
    };
};

template <typename Lobe>
struct Layer {
    Lobe lobe;
    metal::float3x3 frame;
    float weight;
    float darkening = 1.0F;
    float3 tint = 1.0F;
    float3 underside = 1.0F;

    template <typename... At>
    auto passed(const float index, const At... cosine) const -> float3 {
        return metal::powr(tint, float3(0.5F * slant(index, cosine...)));
    }

    auto own(const float3 turned) const -> Energy {
        if constexpr (Lobe::mirrors == 1U) {
            return {.mirrored = turned, .spread = lobe.facets.alpha() * turned};
        } else {
            return {.upward = underside * turned};
        }
    }
};

static inline auto fuzz_layer(const float weight, const float3 color, const float roughness, const metal::float3x3 frame) -> Layer<Fibers> {
    return {.lobe = {Microflakes::upright(roughness)}, .frame = frame, .weight = weight, .underside = color};
}

// --- [SUBSTRATES]

MEANING("Axis from its parts to the right and down, whose length is the sine of its lean") static inline auto leaned_axis(const float2 lean) -> float3 {
    return safe_normalize(float3(lean, metal::sqrt(metal::saturate(1.0F - metal::length_squared(lean)))));
}

struct Flashing {
    float share MEANING("Light from inside the body that leaves in the lobe of its fibers or layers") = 0.0F;
    float3 color = float3(0.0F);
    float3 spared MEANING("Light the body still gets") = float3(1.0F);
};

struct Inner_flash {
    float3 color;
    float3 edge;
    float3 axis;
    float index;

    auto frame() const -> metal::float3x3 { return basis(axis, float3(1.0F, 0.0F, 0.0F)); }

    MEANING("Squared sine in air of light that meets the layers at a cosine, with which their order falls") auto level(const float cosine) const -> float {
        return index * index * (1.0F - cosine * cosine);
    }

    MEANING("Color over that head on, for even light from all around where no level is given") auto tinted(const float level = 0.5F) const -> float3 {
        return metal::mix(float3(1.0F), edge, metal::saturate(level / (1.0F - conductor_edge_cosine * conductor_edge_cosine)));
    }

    MEANING("Light the body still gets over what it gets head on, as the flash took the rest") auto spared(const float3 tint) const -> float3 {
        return metal::saturate(safe_div(1.0F - color * tint, 1.0F - color, float3(1.0F)));
    }

    auto leaving(const float share, const float3 tint) const -> Flashing { return {metal::saturate(share), color * tint, spared(tint)}; }
};

struct Leaning_pile {
    float3 color;
    float3 axis;
    float alpha;
    float share;

    // --- [LEAST_SQUARES_FITS]

    static constexpr constant float2 deepening = float2(0.07F, 0.21F);

    MEANING("Light a body of leaning fibers sends back in a direction over its mean. It reaches deeper where their tips face it than on the other side, and loses there what a deeper way absorbs, so "
            "white stays white") auto
    shaded(const float3 direction) const -> float3 {
        const auto shading = [&] {
            const auto sides = [&](const float3 toward) {
                const float along = metal::dot(toward, axis);
                return metal::fma(alpha * alpha - 1.0F, along * along, 1.0F);
            };
            const float opened = sides(float3(-direction.xy, direction.z)) / sides(direction);
            return metal::powr(color, metal::powr(float3(opened), share * metal::fma(color, float3(deepening.y), float3(deepening.x))) - 1.0F);
        };
        return share > 0.0F ? shading() : float3(1.0F);
    }
};

struct Substance {
    float3 tint;
    float3 buried;
    Inner_flash flash;
    Leaning_pile pile;
    float3 depth;
    float4 indices;
    Conductor conductor;
    Rough_diffuse opaque;
    Sheet interior;
    Sheet cloud;
    Hazy_facets facets;
    Interface interface;
    Inner_wall inner;
    float conducting;
    float conductance;
    float transmitting;
    float walled;
    float index;

    auto clear() const -> float { return (1.0F - conducting) * transmitting; }

    auto through(const float cosine) const -> float3 { return metal::exp(-depth * metal::mix(1.0F, slant(index, cosine), walled)); }

    [[gnu::noinline]] auto wall(const float cosine) const -> Sheet { return Sheet::clear(interface(cosine), through(cosine)); }

    auto wall_facets(const float added = 0.0F) const -> Hazy_facets { return facets.scaled(crossing_spread(index - 1.0F), added); }

    auto bent_facets(const float added) const -> Hazy_facets { return added > 0.0F ? facets.scaled(1.0F, added) : facets; }

    auto bends() const -> float { return metal::smoothstep(Interface::least_contrast, 8.0F * Interface::least_contrast, metal::abs(index - 1.0F)); }

    auto parallel() const -> float { return 1.0F - (1.0F - walled) * bends(); }

    auto bent(const float3 direction) const -> float3 { return refracted(direction, float3(0.0F, 0.0F, 1.0F), index); }

    // --- [LEAST_SQUARES_FITS]

    static constexpr constant float2 straying = float2(8.0F, 2.8F);

    // --- [FLASH]

    auto flashing() const -> Flashing {
        const auto shining = [&] {
            const float alpha = facets.broad.alpha();
            const float strayed = metal::exp(-straying.x * bends() * metal::length_squared(flash.axis.xy) / metal::fma(straying.y, alpha, 1.0F));
            return flash.leaving(strayed * (1.0F - facets.broad.visible().lost) * (1.0F - bends() * Lacquer::trapped_energy(index, alpha)), flash.tinted());
        };
        return metal::any(flash.color > 0.0F) ? shining() : Flashing{};
    }

    auto flashing(const float3 view) const -> Flashing {
        const auto shining = [&] {
            const float3 seen = bent(view);
            const float3 local = seen * flash.frame();
            const float3 turned = metal::reflect(-seen, flash.axis);
            const float rising = metal::max(turned.z, 0.0F);
            const float alpha = facets.broad.alpha(local);
            const float width = 2.0F * index * alpha;
            const float beyond = metal::fdim(index * metal::length(turned.xy), 1.0F);
            const float reached = (1.0F - beyond * metal::rsqrt(metal::fma(width, width, beyond * beyond))) * metal::min(safe_div(rising, seen.z, 1.0F), 1.0F);
            const float leaned = Microfacets::leaned(refraction_cosine(rising, 1.0F / index), facets.core.alpha(view));
            return flash.leaving(reached * (1.0F - facets.broad.visible(local).lost) * (1.0F - bends() * Lacquer::trapped_energy(index, alpha, leaned)), flash.tinted(flash.level(local.z)));
        };
        const Flashing seen = metal::any(flash.color > 0.0F) ? shining() : Flashing{};
        return with<&Flashing::spared>(seen, seen.spared * pile.shaded(view));
    }

    // --- [ENERGY]

    [[gnu::noinline]] auto reflectance(const float cosine) const -> float3 {
        const auto dielectric = [&] { return tint * mixed(transmitting * walled, [&] { return interface(cosine); }, [&] { return wall(cosine).reflected; }); };
        const auto metallic = [&] {
            return conductance * interface.film(cosine, interface.ambient, [&](const Wavelengths at) { return conductor.refractive_index(at); }, interface.light, interface.split, conductor(cosine));
        };
        return mixed(conducting, dielectric, metallic);
    }

    auto repeated() const -> float3 {
        const float3 mean = conductance * conductor.mean();
        const float lost = facets.visible().lost;
        return conducting * mean * mean * (1.0F - lost) / (1.0F - mean * lost);
    }

    template <typename... At>
    auto crossing(const Visible_facets at, const At... cosine) const -> Energy {
        const auto solid = [&] {
            const float3 budget = interface.entered(at);
            const float3 lost = metal::min(budget, float3(bends() * metal::saturate(facets.strayed(index, cosine...))));
            const float returned = mean_dielectric_fresnel(index);
            const float3 survival = through(at.cosine);
            const float3 extinguished = budget * (1.0F - survival);
            return Energy{
                .passed = (budget - lost) * survival,
                .upward = returned * lost * survival + extinguished * cloud.reflected,
                .downward = (1.0F - returned) * lost * survival + extinguished * cloud.transmitted,
            };
        };
        const auto sheet = [&] {
            const Sheet pane = wall(at.cosine);
            const Visible_facets visible = wall_facets().visible(cosine...);
            const float3 passed = metal::min(pane.transmitted, (1.0F - visible.lost) * wall(visible.cosine).transmitted);
            const float3 extinguished = metal::fdim(float3(1.0F), pane.reflected + pane.transmitted);
            return Energy{
                .passed = passed,
                .upward = at.lost * pane.reflected + extinguished * cloud.reflected,
                .downward = pane.transmitted - passed + extinguished * cloud.transmitted,
            };
        };
        const auto crossed = [&] {
            const Energy whole = mixed(walled, solid, sheet) * clear();
            return with<&Energy::passed>(whole, whole.passed * inner.whole());
        };
        return clear() > 0.0F ? crossed() : Energy{};
    }

    auto energy(const Visible_facets at, const float3 buried_seen, const thread Energy& glass, const thread Flashing& seen) const -> Energy {
        const float met = 1.0F - at.lost;
        const float3 mirrored = met * reflectance(at.cosine);
        const float3 entered = (1.0F - conducting) * interface.entered(at);
        const float3 flashed = seen.share * entered * seen.color;
        const float3 spared = seen.spared * flash.spared(flash.tinted());
        return glass
               + Energy{
                   .mirrored = mirrored + flashed,
                   .spread = facets.alpha() * mirrored + metal::min(index * facets.broad.alpha(), 1.0F) * flashed,
                   .upward = entered * (spared * (opaque.albedo + interior.reflected + buried_seen) + (1.0F - seen.share) * flash.color) + at.lost * repeated(),
                   .downward = entered * spared * interior.transmitted,
               };
    }
};

struct Base_lobes {
    Substance substance;
    metal::float3x3 frame;
    float3 view;
    float retroreflection;
    Flashing flash;
    float3 remaining;
    Glints glints;
    float3 body;
    float3 repeated;
    Sheet strayed;
    float3 softened;
    float3 spread;
    float3 entered;
    float4 metamerism;
    fluorescence glow;
    float glow_passed;
    Energy outgoing;

    auto normal() const -> float3 { return frame[2]; }

    auto average() const -> Energy {
        const Visible_facets around = substance.facets.visible();
        return substance.energy(around, substance.buried, substance.crossing(around), substance.flashing());
    }

    auto mirrored_share(const float3 direction) const -> float {
        const float3 local = direction * frame;
        const Visible_facets at = substance.facets.visible(local);
        return substance.energy(at, substance.buried, substance.crossing(at, local), substance.flashing(local)).mirrored_share();
    }

    auto evaluate(const float3 toward, const float radius = 0.0F) const -> Scattered {
        const float3 light = toward * frame;
        const auto below = [&] { return substance.clear() > 0.0F ? passed(light, radius) : Scattered{}; };
        const auto lit = [&] { return (light.z > 0.0F ? mirrored(light, radius) : below()) + Scattered{.value = M_1_PI_F * metal::abs(light.z) * respread(light)}; };
        return view.z > 0.0F && light.z != 0.0F ? lit() : Scattered{};
    }

    template <typename Around>
    [[gnu::always_inline]] auto lit(const Around around) const -> Seen_light {
        const auto gathered = [&](const Hazy_facets facets, const float3 toward, const auto response) {
            return facets.over([&](const Microfacets lobe) {
                return around.received(Mirror_lobe::about(frame * toward, metal::copysign(1.0F, toward.z) * normal(), lobe.tensor(frame), lobe.alpha(toward)), response(lobe)).radiance;
            });
        };
        const auto mirror = [&](const float3 seen) {
            return gathered(substance.facets, float3(-seen.xy, seen.z), [&](const Microfacets lobe) {
                const auto flashing = [&, lobe](const float3 light, const float radius) { return sparkling(lobe, seen + light * frame, radius); };
                return responding<4U>(faced(), float4(0.0F), flashing, [&, lobe](const Incidence at) { return turned(lobe, seen, at.inside * frame, at.radius).value; });
            });
        };
        const auto within = [&] {
            const float3 seen = substance.bent(view);
            const metal::float3x3 layers = substance.flash.frame();
            const metal::float3x3 grain = frame * layers;
            const Microfacets facets = substance.facets.broad;
            const Mirror_lobe lobe = Mirror_lobe::about(frame * metal::reflect(-seen, layers[2]), grain[2], facets.tensor(grain), facets.alpha(seen * layers));
            const auto response = responding<4U>(flashed(), metamerism, Steady{}, [&](const Incidence at) {
                const float3 inside = at.inside * frame;
                return flashed(inside, refracted(inside, float3(0.0F, 0.0F, 1.0F), 1.0F / substance.index), at.radius).value;
            });
            return around.received(lobe.immersed(normal(), substance.index), response).radiance;
        };
        const auto bent = [&](const uint lane, const float3 color) {
            const float index = substance.indices[lane];
            const float bend = 0.5F * (1.0F - 1.0F / index);
            const float3 toward = refracted(-view, float3(0.0F, 0.0F, 1.0F), index);
            return toward.z < 0.0F ? gathered(substance.facets.scaled(bend * bend), toward, [&](const Microfacets) { return Cosine_response{color}; }) : float3(0.0F);
        };
        const auto solid = [&] {
            const bool dispersed = metal::any(substance.indices != substance.index);
            return fold(Steps<wavelength_lanes>(dispersed ? wavelength_lanes : 1U), float3(0.0F), [&](const uint lane, const float3 sum) {
                return sum + bent(lane, outgoing.passed * (dispersed ? substance.interface.light.colors[int(lane)] : float3(1.0F)));
            });
        };
        const auto wall = [&] {
            const Inner_wall inner = substance.inner;
            const auto seen = [&](const float share, const bool turns) {
                const auto passing = [&](const float3 toward) { return turns ? inner.turned(toward) : toward; };
                const auto response = [&](const Microfacets lobe) {
                    return responding<4U>(outgoing.passed * safe_div(share, inner.whole()), float4(0.0F), Steady{}, [&, lobe](const Incidence at) {
                        return share * substance.clear() * walled(lobe, passing(at.inside * frame), at.radius).value;
                    });
                };
                return share > 0.0F ? gathered(substance.wall_facets(turns ? inner.variance : 0.0F), passing(-view), response) : float3(0.0F);
            };
            return seen(inner.open(), false) + seen(inner.share * inner.passed, true);
        };
        const auto side = [&](const float outward, const float3 color, const float3 kept, const float glowing) {
            const auto response = responding<1U>(color * kept, metamerism, Steady{}, [&](const Incidence at) { return at.density * kept * respread(at.inside * frame); });
            const bool shows = metal::any(color > 0.0F) || glow.yield * glowing > 0.0F;
            const Received found = shows ? around.received(Mirror_lobe::lambertian(outward * normal()), response, glow) : Received{};
            return found.radiance + glowing * entered * found.glow;
        };
        const float3 scattered = side(1.0F, outgoing.upward, 1.0F - safe_div(spread, outgoing.upward), 1.0F - glow_passed) + side(-1.0F, outgoing.downward, float3(1.0F), glow_passed);
        const float3 softer = metal::any(spread > 0.0F) ? around.received(Mirror_lobe::lambertian(softened), Cosine_response{spread, metamerism}).radiance : float3(0.0F);
        const float3 inner = flash.share > 0.0F ? within() : float3(0.0F);
        const bool shines = metal::any(faced() > 0.0F);
        const float3 mirroring = shines && retroreflection < 1.0F ? (1.0F - retroreflection) * mirror(view) : float3(0.0F);
        const float3 returned = shines && retroreflection > 0.0F ? retroreflection * mirror(returning()) : float3(0.0F);
        const float3 beyond = metal::any(outgoing.passed > 0.0F) ? mixed(substance.parallel(), solid, wall) : float3(0.0F);
        return {scattered + softer + inner + mirroring + returned + beyond, mirroring};
    }

    auto sample(const float3 random) const -> float3 {
        const Choice above = chosen(random.x, safe_div(luminance(outgoing.mirrored), luminance(outgoing.glossy())));
        const auto mirror = [&] {
            const Choice within = chosen(above.rest, safe_div(luminance(flashed()), luminance(outgoing.mirrored)));
            const Choice back = chosen(within.rest, retroreflection);
            const auto face = [&] { return substance.facets.drawn(back.rest).reflection(metal::select(view, returning(), bool3(back.first)), random.yz); };
            const auto flashing = [&] {
                const metal::float3x3 layers = substance.flash.frame();
                const float3 inside = layers * substance.facets.broad.reflection(substance.bent(view) * layers, random.yz);
                return float(inside.z > 0.0F) * refracted(inside, float3(0.0F, 0.0F, 1.0F), 1.0F / substance.index);
            };
            return within.first ? flashing() : face();
        };
        const auto crossing = [&] {
            const Inner_wall inner = substance.inner;
            const Choice straight = chosen(above.rest, safe_div(inner.open(), inner.whole(), 1.0F));
            const float added = straight.first ? 0.0F : inner.variance;
            const Choice wall = chosen(straight.rest, substance.parallel());
            const float lane = wall.rest * float(wavelength_lanes);
            const auto solid = [&] { return refracted(-view, substance.bent_facets(added).drawn(metal::fract(lane)).visible_normal(view, random.yz), substance.indices[uint(lane)]); };
            const auto pane = [&] { return float3(1.0F, 1.0F, -1.0F) * substance.wall_facets(added).drawn(wall.rest).reflection(view, random.yz); };
            const float3 passed = wall.first ? pane() : solid();
            return straight.first ? passed : inner.turned(passed);
        };
        return frame * (above.first ? mirror() : crossing());
    }

private:
    auto returning() const -> float3 { return float3(-view.xy, view.z); }

    auto flashed() const -> float3 { return flash.share * entered * flash.color; }

    auto faced() const -> float3 { return metal::fdim(outgoing.mirrored, flashed()); }

    auto respread(const float3 light) const -> float3 {
        const float3 facing(light.xy, metal::abs(light.z));
        const float above = float(light.z > 0.0F);
        const Visible_facets at = substance.facets.visible(facing);
        const auto lit_body = [&] {
            const Flashing seen = substance.flashing(facing);
            const float3 returned = metal::mix(substance.interior.transmitted, substance.interior.reflected + substance.opaque(view, facing), above);
            return substance.interface.entered(at) * (flash.spared * seen.spared * returned + above * (1.0F - seen.share) * remaining);
        };
        const auto solid = [&] { return strayed.reflected * substance.crossing(at, facing).upward; };
        const float3 upward = repeated * at.lost + (substance.clear() > 0.0F ? solid() : float3(0.0F));
        return metal::mix(strayed.transmitted, upward, above) + (metal::any(body > 0.0F) ? body * lit_body() : float3(0.0F));
    }

    auto sparkling(const Microfacets facets, const float3 joined, const float radius) const -> float {
        const float3 half_vector = safe_normalize(joined);
        return metal::any(glints.flakes.density > 0.0F) ? glints(facets.distribution(half_vector), half_vector, radius) : 1.0F;
    }

    auto turned(const Microfacets facets, const float3 seen, const float3 light, const float radius) const -> Scattered {
        const Scattered reflected = facets.mirrored(seen, light, radius, [&](const float cosine) { return substance.reflectance(cosine); });
        const float flashing = sparkling(facets, seen + light, radius);
        return {flashing * reflected.value, reflected.density, flashing * reflected.mirrored};
    }

    auto flashed(const float3 inside, const float3 light, const float radius) const -> Scattered {
        const metal::float3x3 layers = substance.flash.frame();
        const float3 leaving = substance.bent(view);
        const float3 from = leaving * layers;
        const float3 to = inside * layers;
        const float slant = safe_div(metal::max(from.z, to.z) * inside.z, to.z * metal::max(leaving.z, inside.z));
        const float3 color = slant * entered * substance.flash.color * substance.interface.entered(substance.facets.visible(light));
        const Scattered seen = substance.facets.broad.mirrored(from, to, radius, [&](const float cosine) { return color * substance.flash.tinted(substance.flash.level(cosine)); });
        return {seen.value, luminance(flashed()) * seen.density};
    }

    auto mirrored(const float3 light, const float radius) const -> Scattered {
        const auto within = [&] {
            const float index = substance.index;
            const float3 inside = substance.bent(light);
            return flashed(inside, light, radius / index) * safe_div(light.z, index * index * inside.z, 1.0F);
        };
        const auto lobe = [&](const float3 seen) { return substance.facets.over([&](const Microfacets facets) { return turned(facets, seen, light, radius); }); };
        const Scattered seen = mixed(retroreflection, [&] { return lobe(view); }, [&] { return with<&Scattered::mirrored>(lobe(returning()), float3(0.0F)); });
        const Scattered face{seen.value, luminance(faced()) * seen.density, seen.mirrored};
        return flash.share > 0.0F ? face + within() : face;
    }

    auto transmitted(const Hazy_facets facets, const float3 light) const -> Scattered {
        const bool dispersed = metal::any(substance.indices != substance.index);
        const Steps<wavelength_lanes> lanes(dispersed ? wavelength_lanes : 1U);
        return fold(lanes, Scattered{}, [&](const uint lane, const Scattered sum) {
            const float index = substance.indices[lane];
            const float3 joined = safe_normalize(view + index * light);
            const float3 normal = joined * metal::copysign(1.0F, joined.z);
            const float cosine = metal::dot(view, normal);
            const float2 response = facets.refracted(view, light, normal, index);
            const float3 passed = (1.0F - substance.interface(cosine, index / substance.index)) * substance.through(cosine);
            const float3 color = dispersed ? substance.interface.light.colors[int(lane)] : float3(1.0F);
            return sum + Scattered{response.x * color * passed, response.y / float(lanes.count)};
        });
    }

    auto walled(const Microfacets facets, const float3 light, const float radius) const -> Scattered {
        return facets.mirrored(view, float3(light.xy, -light.z), radius, [&](const float cosine) {
            return mixed(substance.walled, [&] { return (1.0F - substance.interface(cosine)) * substance.through(cosine); }, [&] { return substance.wall(cosine).transmitted; });
        });
    }

    auto passed(const float3 light, const float radius) const -> Scattered {
        const Inner_wall inner = substance.inner;
        const auto seen = [&](const float3 toward, const float added) {
            const auto solid = [&] { return transmitted(substance.bent_facets(added), toward); };
            const auto wall = [&] { return substance.wall_facets(added).over([&](const Microfacets facets) { return walled(facets, toward, radius); }); };
            return toward.z < 0.0F ? mixed(substance.parallel(), solid, wall) : Scattered{};
        };
        const auto met = [&] {
            const Scattered both = seen(light, 0.0F) * inner.open() + seen(inner.turned(light), inner.variance) * (inner.share * inner.passed);
            return with<&Scattered::density>(both, safe_div(both.density, inner.whole()));
        };
        const Scattered crossed = inner.share > 0.0F ? met() : seen(light, 0.0F);
        return {substance.clear() * crossed.value, luminance(outgoing.passed) * crossed.density};
    }
};

static inline auto glow_of(const metal_surface_properties& surface) -> fluorescence {
    return {surface.fluorescence.rgb, surface.fluorescence.a, surface.fluorescence_band.x, surface.fluorescence_band.y * metal::rsqrt(half_height_variance)};
}

struct Base {
    metal_surface_properties surface;
    metal::float3x3 frame;
    float3 hidden = 0.0F;

    auto flesh() const -> Medium<> { return extinguishing(1.0F / metal::max(surface.subsurface_radius.rgb, FLT_EPSILON), scattering_albedo(surface.subsurface.rgb, surface.subsurface_radius.a)); }

    auto glass() const -> Medium<> { return extinguishing(tint_depth() * safe_div(1.0F, surface.transmission_depth), metal::saturate(surface.scattering.rgb)); }

    [[gnu::always_inline]] auto substance(const Passage passage) const -> Substance {
        const float thin = surface.thin_wall;
        const float solid = (1.0F - thin) * fleshy();
        const float clouded = (1.0F - thin) * surface.transmission.a;
        const bool within = passage.within && surface.transmission.a > 0.0F;
        const bool deep = surface.thickness <= 0.0F && surface.transmission_depth > 0.0F && clouded > 0.0F && metal::any(surface.scattering.rgb > 0.0F);
        constexpr float endless = 1.0e+6F;
        const float thickness = (deep ? endless : surface.thickness) * float(!within && (!passage.walked || thin > 0.0F));
        const float walled = metal::max(thin, float(thickness > 0.0F && !passage.walked));
        const bool dispersed = surface.dispersion * surface.transmission.a * (1.0F - walled) > 0.0F;
        const Interface interface = Interface::of(surface, passage, within, dispersed);
        const float3 detail = hidden + passage.tangent_covariance(frame);
        const float ratio = surface.ior / passage.ior;
        const float4 indices = dispersed ? Interface::bending(refractive_index(surface.ior, surface.dispersion)(interface.light.at) / passage.ior) : float4(Interface::bending(ratio));
        const Sheet leaf = Sheet::leaf(surface.subsurface_radius.a) * (thin * fleshy() * surface.subsurface.rgb);
        const Sheet body = solid > 0.0F ? flesh().reduced(surface.subsurface_radius.a).sheet(metal::select(INFINITY, thickness, thickness > 0.0F)) * solid : Sheet{};
        const Medium medium = glass();
        const Sheet cloud = thickness > 0.0F && surface.transmission.a > 0.0F && metal::any(medium.scattering > 0.0F) ? medium.cloud(surface.scattering.a, thickness) : Sheet{};
        const float3 opaque = surface.base.rgb * (surface.base.a * (1.0F - surface.transmission.a - fleshy()));
        const float flashed = flash(passage.ior);
        const float kept = 1.0F - flashed;
        const float3 diffuse = opaque + leaf.reflected + body.reflected;
        return {
            .tint = surface.specular.rgb,
            .buried = kept * body.reflected * float(passage.walked),
            .flash = {.color = flashed * surface.haze.rgb * diffuse, .edge = float3(surface.edge), .axis = leaned_axis(surface.haze_lean), .index = surface.ior},
            .pile =
                {.color = metal::clamp(diffuse, FLT_MIN, 1.0F),
                    .axis = leaned_axis(surface.fuzz_lean),
                    .alpha = metal::max(surface.fuzz_roughness * surface.fuzz_roughness, slimmest_fiber * slimmest_fiber),
                    .share = metal::any(surface.fuzz_lean != 0.0F) ? surface.fuzz.a * (1.0F - surface.coat.a) : 0.0F},
            .depth = surface.transmission_depth > 0.0F ? medium.extinction() * thickness : tint_depth() * metal::mix(0.5F, 1.0F, walled),
            .indices = metal::select(indices, 1.0F / indices, bool4(within)),
            .conductor = {surface.conductor.rgb, float3(surface.edge)},
            .opaque = {kept * opaque, surface.diffuse_roughness},
            .interior = {kept * (leaf.reflected + body.reflected * float(!passage.walked)), leaf.transmitted + body.transmitted * float(!passage.walked)},
            .cloud = cloud,
            .facets =
                {
                    .core = Microfacets::rough(surface.roughness, surface.anisotropy, detail),
                    .broad = Microfacets::rough(surface.haze_roughness, surface.haze_anisotropy, detail),
                    .haze = surface.haze.rgb * (surface.haze.a * (1.0F - surface.haze_within)),
                },
            .interface = interface,
            .inner = with<&Inner_wall::normal>(passage.inner, passage.inner.normal * frame),
            .conducting = surface.conductor.a,
            .conductance = surface.conductor_weight,
            .transmitting = surface.transmission.a,
            .walled = walled,
            .index = metal::select(Interface::bending(ratio), 1.0F / Interface::bending(ratio), within),
        };
    }

    [[gnu::always_inline]] auto operator()(const Passage passage) const -> Base_lobes {
        const Substance held = substance(passage);
        const float3 view = passage.view * frame;
        const Visible_facets at = held.facets.visible(view);
        const Visible_facets around = held.facets.visible();
        const Energy glass = held.crossing(at, view);
        const Energy usual = held.crossing(around);
        const Flashing seen = held.flashing(view);
        const float3 crossing = (1.0F - held.conducting) * held.interface.entered(at);
        const float3 reach = surface.subsurface_radius.rgb;
        const float3 spreading = float(metal::any(passage.softened != 0.0F)) * (1.0F - surface.thin_wall) * safe_div(reach, float3(metal::max3(reach.x, reach.y, reach.z)));
        const Energy own{.entering = entered(passage) * crossing, .emitted = surface.emission.rgb * surface.emission.a};
        return {
            .substance = held,
            .frame = frame,
            .view = view,
            .retroreflection = surface.retroreflection,
            .flash = seen,
            .remaining = held.flash.color * safe_div(1.0F - seen.share, 1.0F - held.flashing().share),
            .glints = passage.glints,
            .body = safe_div(crossing, held.interface.entered(around)),
            .repeated = held.repeated() * safe_div(at.lost, around.lost),
            .strayed = {safe_div(glass.upward, usual.upward), glass.downward},
            .softened = passage.softened,
            .spread = spreading * crossing * held.interior.reflected * seen.spared * held.flash.spared(held.flash.tinted()),
            .entered = crossing,
            .metamerism = surface.metamerism,
            .glow = glow_of(surface),
            .glow_passed = 0.5F * surface.thin_wall,
            .outgoing = held.energy(at, float3(0.0F), glass, seen) + own,
        };
    }

private:
    auto tint_depth() const -> float3 { return -metal::log(metal::max(surface.transmission.rgb, FLT_MIN)); }

    auto fleshy() const -> float { return (1.0F - surface.transmission.a) * surface.subsurface.a; }

    MEANING("Light from inside the body that keeps its way as it leaves into this index. A rough face scatters the more of it the more it bends it, so a film of like index gives it back") auto flash(
        const float outside) const -> float {
        constexpr float scattered = 7.5F;
        return surface.haze.a * surface.haze_within * metal::exp(-scattered * surface.roughness * surface.roughness * metal::abs(surface.ior / outside - 1.0F));
    }

    auto entered(const Passage passage) const -> float { return float(passage.walked) * (1.0F - surface.thin_wall) * fleshy() * (1.0F - flash(passage.ior)); }
};

// --- [LAYER_STACKS]

struct Trap {
    float index;
    float alpha;
    float escaping;
    float mean;

    template <typename Lobe, typename Below>
    auto held(const Lobe& lobe, const Below& below, const float3 local, const float3 inside) const -> float {
        return metal::mix(1.0F - escaping, lobe.trapped(alpha, local), below.mirrored_share(inside));
    }
};

template <typename Lobe, typename Below>
struct Over_lobes {
    Layer<Lobe> top;
    metal::array<Below, Lobe::media> below;
    float3 view;
    float coverage;
    float3 mirrored;
    float3 upward;
    float3 through;
    float3 outward;
    Sheet repeated;
    Trap trap;
    Energy mean;
    Energy outgoing;

    auto normal() const -> float3 { return metal::select(below[Lobe::media - 1U].normal(), top.frame[2], bool3(coverage > 0.0F)); }

    auto average() const -> Energy { return coverage > 0.0F ? mean : below[Lobe::media - 1U].average(); }

    auto mirrored_share(const float3 direction) const -> float { return coverage > 0.0F ? mean.mirrored_share() : below[Lobe::media - 1U].mirrored_share(direction); }

    auto crossing(const float3 local) const -> float3 { return local.z > 0.0F ? top.lobe.entered(local) * top.passed(trap.index, local.z) : float3(0.0F); }

    auto repeating(const float3 local, const float3 inside) const -> float3 { return trap.held(top.lobe, below[0], local, inside) * crossing(local) * repeated.reflected; }

    static auto reaching(const uint medium, const float3 covered, const float covering) -> float3 { return float(medium == 0U) * covered + float(medium + 1U == Lobe::media) * (1.0F - covering); }

    auto evaluate(const float3 light, const float radius = 0.0F) const -> Scattered {
        const float3 local = light * top.frame;
        const float cosine = local.z;
        const bool above = coverage > 0.0F && cosine > 0.0F;
        const float index = metal::select(1.0F, trap.index, above);
        const float3 inside = refracted(light, top.frame[2], index);
        const float measure = safe_div(cosine, index * index * metal::dot(inside, top.frame[2]), 1.0F);
        const float3 entering = above ? crossing(local) : float3(1.0F);
        const auto returned = [&]() -> Scattered {
            const Scattered reflected = top.lobe.evaluate(view * top.frame, local, radius);
            const float3 share = coverage * top.underside;
            return {share * reflected.value + M_1_PI_F * cosine * repeating(local, inside), luminance(mirrored) * reflected.density, share * reflected.mirrored};
        };
        const auto passed = [&](const uint medium, const Scattered sum) {
            const float bends = float(medium == 0U);
            const float3 share = reaching(medium, measure * through * entering, coverage);
            const auto seen = [&] {
                const Scattered under = below[medium].evaluate(metal::mix(light, inside, bends), metal::mix(radius, radius / index, bends));
                const float3 glossy = below[medium].outgoing.glossy();
                const float drawn = safe_div(luminance(reaching(medium, measure * through, coverage) * glossy), luminance(glossy));
                return sum + Scattered{share * under.value, drawn * under.density, share * under.mirrored};
            };
            return metal::any(share > 0.0F) ? seen() : sum;
        };
        return fold(Steps<uint(Lobe::media)>(), above ? returned() : Scattered{.value = M_1_PI_F * metal::abs(cosine) * repeated.transmitted}, passed);
    }

    template <typename Around>
    struct Beneath {
        const Over_lobes& over;
        Around around;

        template <typename Response>
        [[gnu::always_inline]] auto received(const Mirror_lobe lobe, const Response response, const fluorescence body = {}) const -> Received {
            const float3 normal = over.top.frame[2];
            const float index = over.trap.index;
            const bool rises = metal::dot(lobe.axis, normal) > 0.0F;
            const auto leaving = [&] {
                const float cosine = refraction_cosine(lobe.cosine, 1.0F / (lobe.index * index));
                return (1.0F - over.top.lobe.trapped(metal::min(lobe.index * lobe.facets, 1.0F), cosine)) * over.top.passed(index, cosine);
            };
            const float3 usual = !rises ? float3(1.0F) : lobe.diffuse ? over.outward : leaving();
            const auto entering = [&](const Incidence at) {
                const auto crossed = [&] {
                    const float3 inside = lobe.diffuse ? refracted(at.outside, normal, index) : at.inside;
                    return over.crossing(at.outside * over.top.frame) * (lobe.diffuse ? 1.0F / (index * index) : 1.0F) * response(with<&Incidence::inside>(at, inside));
                };
                return rises ? crossed() : response(at);
            };
            const Received beyond = around.received(rises && !lobe.diffuse ? lobe.immersed(normal, index) : lobe, seen_through(response, usual, entering), body);
            return {beyond.radiance, usual.b * beyond.glow};
        }
    };

    template <typename Around>
    [[gnu::always_inline]] auto lit(const Around around) const -> Seen_light {
        constexpr bool mirrors = Lobe::mirrors == 1U;
        const auto turned = [&](const Incidence at) { return coverage * top.underside * top.lobe.evaluate(view * top.frame, at.inside * top.frame, at.radius).value; };
        const auto covered = [&]() -> Seen_light {
            const auto respread = [&](const Incidence at) {
                const float3 again = at.density * repeating(at.inside * top.frame, refracted(at.inside, top.frame[2], trap.index));
                return mirrors ? again : turned(at) + again;
            };
            const auto spread = [&] { return around.received(Mirror_lobe::lambertian(top.frame[2]), responding<mirrors ? 1U : 4U>(upward, float4(0.0F), Steady{}, respread)).radiance; };
            const auto passed = [&] { return around.received(Mirror_lobe::lambertian(-top.frame[2]), Cosine_response{repeated.transmitted}).radiance; };
            const float3 scattered = (metal::any(upward > 0.0F) ? spread() : float3(0.0F)) + (metal::any(repeated.transmitted > 0.0F) ? passed() : float3(0.0F));
            const Seen_light beneath = metal::any(through > 0.0F) ? below[0].lit(Beneath<Around>{*this, around}) * through : Seen_light{};
            if constexpr (mirrors) {
                const auto mirror = [&] {
                    const auto lobe = Mirror_lobe::about(metal::reflect(-view, top.frame[2]), top.frame[2], top.lobe.facets.tensor(top.frame), top.lobe.facets.alpha(view * top.frame));
                    return around.received(lobe, responding<4U>(mirrored, float4(0.0F), Steady{}, turned)).radiance;
                };
                const float3 shown = metal::any(mirrored > 0.0F) ? mirror() : float3(0.0F);
                return Seen_light{scattered + shown, shown} + beneath;
            } else {
                return Seen_light{scattered, float3(0.0F)} + beneath;
            }
        };
        const Seen_light covering = coverage > 0.0F ? covered() : Seen_light{};
        return coverage < 1.0F ? covering + below[Lobe::media - 1U].lit(around) * float3(1.0F - coverage) : covering;
    }

    auto sample(const float3 random) const -> float3 {
        const float glossy = luminance(outgoing.glossy());
        const float reflected = luminance(mirrored);
        const Choice mirror = chosen(random.x, safe_div(reflected, glossy));
        const Choice covered = chosen(mirror.rest, safe_div(luminance(reaching(0U, through, coverage) * below[0].outgoing.glossy()), glossy - reflected));
        const auto leaving = [&] {
            const uint medium = uint(!covered.first) * (Lobe::media - 1U);
            const float3 inside = below[medium].sample(float3(covered.rest, random.yz));
            const float slope = metal::dot(inside, top.frame[2]);
            const float rarity = metal::select(1.0F, 1.0F / trap.index, medium == 0U && slope > 0.0F);
            return refracted(inside, top.frame[2], rarity);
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

    [[gnu::always_inline]] auto under(const Passage passage, const float index, const float coverage) const -> metal::array<decltype(below(passage)), Lobe::media> {
        if constexpr (Lobe::media == 1U) {
            return {{below(passage)}};
        } else {
            const auto coated = [&]() __attribute__((always_inline)) {
                const auto spread = passage.variance * (1.0F / (index * index)) + top.lobe.facets.tensor(top.frame) * crossing_spread(1.0F - 1.0F / index);
                return below(with<&Passage::view, &Passage::ior, &Passage::variance>(passage, refracted(passage.view, top.frame[2], index), passage.ior * index, spread));
            };
            return {{coverage > 0.0F ? coated() : decltype(below(passage)){}, coverage < 1.0F ? below(passage) : decltype(below(passage)){}}};
        }
    }

    [[gnu::always_inline]] auto operator()(const Passage passage) const {
        const Layer<Lobe> layer = with<&Layer<Lobe>::lobe>(top, top.lobe.immersed(passage, top.frame));
        const float index = layer.lobe.index();
        const float3 local = passage.view * layer.frame;
        const float cosine = local.z;
        const float coverage = layer.weight * float(!passage.within && cosine > 0.0F);
        const auto seen = under(passage, index, coverage);
        const auto covered = [&]() __attribute__((always_inline)) -> Over_lobes<Lobe, decltype(below(passage))> {
            const Energy base = seen[0].average();
            const float3 crossing = layer.lobe.entered();
            const float3 leaving = layer.passed(index);
            const float open = luminance(crossing);
            const float escaping = metal::saturate(open / (index * index));
            const float diffuse = open * (1.0F - escaping);
            const float trapped = index < 1.0F ? diffuse : metal::mix(diffuse, layer.lobe.trapped(base.alpha()), base.mirrored_share());
            const Trap trap{.index = index, .alpha = base.alpha(), .escaping = escaping, .mean = metal::saturate(safe_div(trapped, open))};
            const float3 bounced = layer.underside * leaving * leaving * base.reflected();
            const float3 settled = safe_div(bounced, 1.0F - (1.0F - escaping) * bounced);
            const Sheet settling{base.reflected() * metal::mix(float3(1.0F), escaping * settled, layer.darkening), base.transmitted() * settled * layer.darkening};
            const auto exchanged = [&](const float3 entering, const float3 out) { return Energy{.upward = entering * out * settling.reflected, .downward = entering * settling.transmitted}; };

            const float3 inward = coverage * crossing * leaving;
            const float3 outward = leaving * (1.0F - trap.mean);
            const Energy uncovered = coverage < 1.0F ? seen[Lobe::media - 1U].average() * (1.0F - coverage) : Energy{};
            const float3 entered = layer.lobe.entered(local);
            const float3 through = coverage * entered * layer.passed(index, cosine);
            const float3 inside = refracted(passage.view, layer.frame[2], index);
            const Energy repeated = exchanged(through * trap.held(layer.lobe, seen[0], local, inside), float3(1.0F));
            const Energy own = layer.own(coverage * (1.0F - entered));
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
                .mirrored = own.mirrored,
                .upward = own.upward + repeated.upward * leaving,
                .through = through,
                .outward = outward,
                .repeated = {safe_div(repeated.upward, float3(trap.mean * open)), repeated.downward},
                .trap = trap,
                .mean = uncovered + layer.own(coverage * (1.0F - crossing)) + base * Sheet{inward * outward, inward} + exchanged(inward * trap.mean, leaving),
                .outgoing = fold(Steps<uint(Lobe::media)>(), own + repeated, emerging),
            };
        };
        const auto& exposed = seen[Lobe::media - 1U];
        return coverage > 0.0F ? covered() : Over_lobes<Lobe, decltype(below(passage))>{.top = layer, .below = seen, .view = passage.view, .trap = {.index = 1.0F}, .outgoing = exposed.outgoing};
    }
};

template <typename Top, typename Below>
Over(Top, Below) -> Over<Top, Below>;

// --- [SCATTERING_RESPONSE]

struct Sampled {
    float3 direction;
    float3 throughput;
    float3 mirrored;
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
        const float spread = metal::max(cosine * luminance(lobes.outgoing.upward), -cosine * luminance(lobes.outgoing.downward));
        return with<&Scattered::density>(scattered, safe_div(metal::fma(M_1_PI_F, spread, scattered.density), total));
    }

    template <typename Evaluate>
    auto sample(const float3 random, const Evaluate evaluated) const -> Sampled {
        const Energy held = lobes.outgoing;
        const float glossy = luminance(held.glossy());
        const float entering = luminance(held.entering);
        const Choice mirrored = chosen(random.x, safe_div(glossy, total));
        const Choice buried = chosen(mirrored.rest, safe_div(entering, total - glossy));
        const Choice upward = chosen(buried.rest, safe_div(luminance(held.upward), luminance(held.upward + held.downward)));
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
            .mirrored = safe_div(seen.mirrored, float3(seen.density)),
            .density = seen.density,
            .enters = enters,
        };
    }

    auto sample(const float3 random) const -> Sampled {
        return sample(random, [&](const float3 light) { return evaluate(light); });
    }

    template <typename Around>
    [[gnu::always_inline]] auto lit(const Around around) const -> Seen_light {
        return lobes.lit(around);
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

[[gnu::always_inline]] static inline auto layered(
    const metal_surface_properties surface, const metal::float3x3 frame, const metal::float3x3 coat_frame, const float3 base_detail = float3(0.0F), const float3 coat_detail = float3(0.0F)) {
    const Layer<Lacquer> coat{
        .lobe = {Microfacets::rough(surface.coat_roughness, surface.coat_anisotropy, coat_detail), {.beneath = surface.coat_ior}},
        .frame = coat_frame,
        .weight = surface.coat.a,
        .darkening = surface.coat_darkening,
        .tint = metal::max(surface.coat.rgb, FLT_MIN),
    };
    const auto sheen = [&] {
        const auto upright = basis(metal::mix(frame[2], coat_frame[2], surface.coat.a), frame[0]);
        const auto directions = [&](const metal::float3x3 axes, const Microfacets slopes) {
            const auto local = metal::transpose(upright) * axes;
            const float3 grown = local * leaned_axis(surface.fuzz_lean);
            return (slopes.tensor(local) + Dual<3>::outer(grown, 2.0F * grown)) * (0.5F / (1.0F + slopes.mean_variance()));
        };
        const auto bare = [&] { return directions(frame, Microfacets::rough(surface.roughness, surface.anisotropy, base_detail)); };
        const auto fibers = mixed(surface.coat.a, bare, [&] { return directions(coat.frame, coat.lobe.facets); });
        return Layer<Fibers>{.lobe = {Microflakes::fibers(fibers, surface.fuzz_roughness)}, .frame = upright, .weight = surface.fuzz.a, .underside = surface.fuzz.rgb};
    };
    return Over{surface.fuzz.a > 0.0F ? sheen() : Layer<Fibers>{.frame = frame}, Over{coat, Base{surface, frame, base_detail}}};
}

template <typename Layers>
[[gnu::always_inline]] static inline auto viewed(const Layers layers, const Passage passage) {
    const auto lobes = layers(passage);
    return Response{lobes, basis(lobes.normal()), lobes.outgoing.total()};
}

}

#endif
