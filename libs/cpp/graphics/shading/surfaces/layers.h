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
#include "sheets.h"

namespace graphics::shading {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint wavelength_lanes = sizeof(float4) / sizeof(float);

// --- [TYPES] ---------------------------------------------------------------------------

static inline auto wavelength_bundle(const float offset = 0.5F, const float averaging = 1.0F) -> shading_spectrum_samples {
    return {.shortest = shading_spectrum_samples_visible.shortest, .longest = shading_spectrum_samples_visible.longest, .count = wavelength_lanes, .offset = offset, .averaging = averaging};
}

struct Inner_wall {
    float3 normal = float3(0.0F);
    float share = 0.0F;
    float passed = 0.0F;
    float variance = 0.0F;
    float front_glass MEANING("Share of the glass before an air gap, 0 for a single pane") = 0.0F;

    auto open() const -> float { return 1.0F - share; }

    auto whole() const -> float { return open() + share * passed; }

    MEANING("Light that goes straight on beside light the wall turned, each asked by its share, by the variance the wall adds and by its way") template <typename Seen>
    auto parted(const Seen seen) const {
        const auto straight = seen(open(), 0.0F, [](const float3 way) { return way; });
        return share > 0.0F ? straight + seen(share * passed, variance, [&](const float3 way) { return turned(way); }) : straight;
    }

    auto turned(const float3 direction) const -> float3 { return metal::reflect(direction, normal); }
};

struct Shading_context {
    float3 view;
    float3 softened = float3(0.0F);
    Inner_wall inner = {};
    metal::float3x3 variance = metal::float3x3(0.0F);
    Glints glints = {};
    float ior = 1.0F;
    uint lane = wavelength_lanes;
    shading_spectrum_samples spectrum = wavelength_bundle();
    bool within = false;
    bool walked = false;

    auto observer() const -> Seen_bundle {
        const auto sample = spectrum(0U);
        const float4 weights = metal::select(float4(0.0F), float4(1.0F), uint4(0U, 1U, 2U, 3U) == lane);
        const metal::float4x3 selected(float3(weights.x), float3(weights.y), float3(weights.z), float3(weights.w));
        return lane < wavelength_lanes ? Seen_bundle{sample.at, selected} : seen_bundle(sample);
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

    friend auto operator+(const Energy& a, const Energy b) -> Energy {
        return {a.mirrored + b.mirrored, a.spread + b.spread, a.passed + b.passed, a.upward + b.upward, a.downward + b.downward, a.entering + b.entering, a.emitted + b.emitted};
    }

    friend auto operator*(const Energy a, const Sheet& layer) -> Energy {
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

static inline auto film_of(const shading_surface_properties& surface, const float share) -> Film {
    return {surface.film_weight * share, {.thickness = surface.film_thickness, .index = surface.film_ior}};
}

struct Interface {
    float beneath;
    float ambient = 1.0F;
    Film film = {};
    Seen_bundle light = {};
    bool split = false;
    bool cavity = false;

    static constexpr constant float least_contrast = 0x1p-14F;

    template <typename Ratio>
    static auto bending(const Ratio ratio) -> Ratio {
        return 1.0F + metal::copysign(metal::max(metal::abs(ratio - 1.0F), least_contrast), ratio - 1.0F);
    }

    [[gnu::always_inline]] static auto of(const shading_surface_properties surface, const Film film, const Shading_context context, const bool within, const bool dispersed) -> Interface {
        constexpr float strongest = 1.0F - 0x1p-12F;
        const float ratio = surface.ior / context.ior;
        const float amplitude = metal::copysign(metal::sqrt(metal::min(surface.specular.a * shading_surface_index_reflect(ratio), strongest)), ratio - 1.0F);
        const float weighted = (1.0F + amplitude) / (1.0F - amplitude);
        const float inner = context.ior * metal::mix(metal::max(weighted, 1.0F / weighted), weighted, metal::max(surface.transmission.a, float(within)));
        return Interface{
            .beneath = metal::select(inner, context.ior, within),
            .ambient = metal::select(context.ior, inner, within),
            .film = film,
            .cavity = context.walked && context.inner.front_glass > 0.0F && surface.thin_wall == 0.0F
        }
            .lit(context, dispersed);
    }

    [[gnu::always_inline]] auto lit(const thread Shading_context& context, const bool dispersed = false) const -> Interface {
        const bool alone = context.lane < wavelength_lanes;
        const bool spectral = dispersed || (alone && film.weight * film.layer.thickness > 0.0F);
        return with<&Interface::light, &Interface::split>(*this, spectral ? context.observer() : Seen_bundle{}, alone);
    }

    auto operator()(const float cosine, const float scale = 1.0F) const -> float3 {
        const float index = beneath * scale;
        const float3 face = film(cosine, ambient, [=](const Wavelengths) { return Phasor(index); }, light, split, float3(dielectric_fresnel(cosine, index, ambient)));
        return cavity ? 3.0F * face / (1.0F + 2.0F * face) : face;
    }

    auto entered(const Visible_facets at) const -> float3 { return 1.0F - (1.0F - at.lost) * (*this)(at.cosine); }

    auto mean_entry(const Visible_facets around) const -> float3 {
        const auto across_critical_angle = [&] {
            const float ratio = film.layer.index / ambient;
            const float cone = ratio * ratio;
            const float cosine = around.cosine;
            const float outside = cosine * metal::sqrt(1.0F - cone);
            const float inside = metal::sqrt(1.0F - cone * (1.0F - cosine * cosine));
            return metal::mix(entered({around.lost, outside}), entered({around.lost, inside}), cone);
        };
        return film.weight > 0.0F && film.layer.thickness > 0.0F && film.layer.index < ambient ? across_critical_angle() : entered(around);
    }
};

// --- [LAYERS]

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

    [[gnu::always_inline]] auto immersed(const Shading_context outer, const metal::float3x3 frame) const -> Lacquer {
        return {facets.widened(tangent_covariance(outer.variance, frame)), with<&Interface::ambient>(interface, outer.ior).lit(outer)};
    }

    auto index() const -> float { return interface.beneath / interface.ambient; }

    auto entered() const -> float3 { return index() < 1.0F ? float3(1.0F - mean_dielectric_fresnel(index())) : interface.mean_entry(facets.visible()); }

    auto entered(const float3 direction) const -> float3 { return refraction_cosine(direction.z, index()) > 0.0F ? interface.entered(facets.visible(direction)) : float3(0.0F); }

    template <typename... At>
    auto trapped(const float alpha_beneath, const At... at) const -> float {
        return trapped_energy(index(), alpha_beneath, facets.leaned(at)...);
    }

    auto evaluate(const float3 view, const float3 light, const float radius) const -> Bsdf_value { return facets.mirrored(view, light, radius, interface); }

    auto shown(const float3 view, const metal::float3x3 frame) const -> Mirror_lobe { return Mirror_lobe::about(frame * float3(-view.xy, view.z), frame[2], facets.tensor(frame), facets.alpha(view)); }

    auto drawn(const float3 view, const float2 random) const -> float3 { return facets.reflection(view, random); }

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

// --- [SUBSTRATES]

MEANING("Axis from its parts to the right and down, whose length is the sine of its lean") static inline auto leaned_axis(const float2 lean) -> float3 {
    return safe_normalize(float3(lean, metal::sqrt(metal::saturate(1.0F - metal::length_squared(lean)))));
}

struct Flashing {
    float share MEANING("Light from inside the body that leaves in the lobe of its fibers or layers") = 0.0F;
    float3 color = float3(0.0F);
    float3 spared MEANING("Light the body still gets") = float3(1.0F);
};

struct Substance {
    float3 tint;
    float3 buried;
    float3 flash MEANING("Color its fibers or layers send back from inside, head on");
    metal::float3x3 layers;
    float ior;
    Film film;
    float3 body;
    float3 lie MEANING("Way the fibers of a pile lean, as long as they are sharp");
    float3 deepening;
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

    [[gnu::always_inline]] auto wall(const float cosine) const -> Sheet {
        return by_reference([&]() __attribute__((always_inline)) {
            const float3 face = interface(cosine);
            const float3 distance = depth * metal::mix(1.0F, slant(index, cosine), walled);
            const auto pane = [&](const float fraction) { return Sheet::clear(face, metal::exp(-fraction * distance)); };
            return inner.front_glass > 0.0F ? laid_over(pane(inner.front_glass), pane(1.0F - inner.front_glass)) : pane(1.0F);
        });
    }

    auto wall_facets(const float added = 0.0F) const -> Hazy_facets { return facets.scaled(crossing_spread(index - 1.0F), added); }

    auto bent_facets(const float added) const -> Hazy_facets { return added > 0.0F ? facets.scaled(1.0F, added) : facets; }

    auto bends() const -> float { return metal::smoothstep(Interface::least_contrast, 8.0F * Interface::least_contrast, metal::abs(index - 1.0F)); }

    auto parallel() const -> float { return 1.0F - (1.0F - walled) * bends(); }

    auto bent(const float3 direction) const -> float3 { return refracted(direction, float3(0.0F, 0.0F, 1.0F), index); }

    MEANING("Flash at the squared sine of its light in air, half for light from all around, and what it leaves the body") auto flashed(const float share, const float level = 0.5F) const -> Flashing {
        constexpr float oblique = 0.75F;
        const auto interference = [&] {
            const auto order = [&](const float at) {
                return 0.5625F / (1.0625F - 0.5F * metal::cos(4.0F * M_PI_F * metal::sqrt(metal::max(ior * ior - at, 0.0F)) * film.layer.thickness / rgb_wavelengths));
            };
            const float3 facing = order(0.0F);
            return film.weight * metal::dot(flash, float3(1.0F)) / metal::dot(facing, float3(1.0F)) * (order(level) - metal::mix(facing, order(oblique), level / oblique));
        };
        const float3 turning = film.weight > 0.0F && film.layer.thickness > 0.0F ? interference() : float3(0.0F);
        const float3 color = metal::max(flash * metal::mix(float3(1.0F), conductor.edge, metal::saturate(level / (1.0F - conductor_edge_cosine * conductor_edge_cosine))) + turning, 0.0F);
        return {metal::saturate(share), color, metal::saturate(safe_div(1.0F - color, 1.0F - flash, float3(1.0F)))};
    }

    auto flashing() const -> Flashing {
        constexpr float2 straying(8.0F, 2.8F);
        const auto shining = [&] {
            const float alpha = facets.broad.alpha();
            const float strayed = metal::exp(-straying.x * bends() * metal::length_squared(layers[2].xy) / metal::fma(straying.y, alpha, 1.0F));
            return flashed(strayed * (1.0F - facets.broad.visible().lost.x) * (1.0F - bends() * Lacquer::trapped_energy(index, alpha)));
        };
        return metal::any(flash > 0.0F) ? shining() : Flashing{};
    }

    auto flashing(const float3 view) const -> Flashing {
        const auto shining = [&] {
            const float3 seen = bent(view);
            const float3 local = seen * layers;
            const float3 turned = metal::reflect(-seen, layers[2]);
            const float rising = metal::max(turned.z, 0.0F);
            const float alpha = facets.broad.alpha(local);
            const float width = 2.0F * index * alpha;
            const float beyond = metal::fdim(index * metal::length(turned.xy), 1.0F);
            const float reached = (1.0F - beyond * metal::rsqrt(metal::fma(width, width, beyond * beyond))) * metal::min(safe_div(rising, seen.z, 1.0F), 1.0F);
            const float leaned = Microfacets::leaned(refraction_cosine(rising, 1.0F / index), facets.core.alpha(view));
            return flashed(reached * (1.0F - facets.broad.visible(local).lost.x) * (1.0F - bends() * Lacquer::trapped_energy(index, alpha, leaned)), ior * ior * (1.0F - local.z * local.z));
        };
        const Flashing seen = metal::any(flash > 0.0F) ? shining() : Flashing{};
        return metal::any(deepening > 0.0F) ? with<&Flashing::spared>(seen, seen.spared * piled(view)) : seen;
    }

    MEANING("Light a leaning pile sends back over its mean, less where tips face the way and it reaches deeper. White stays white") auto piled(const float3 direction) const -> float3 {
        const float2 along(metal::dot(direction, lie), metal::dot(float3(-direction.xy, direction.z), lie));
        const float2 across = 1.0F - along * along;
        return metal::powr(body, metal::powr(float3(across.y / across.x), deepening) - 1.0F);
    }

    [[gnu::noinline]] auto reflectance(const float cosine) const -> float3 {
        const auto dielectric = [&] { return tint * mixed(transmitting * walled, [&] { return interface(cosine); }, [&] { return wall(cosine).reflected; }); };
        const auto metallic = [&] {
            return conductance * interface.film(cosine, interface.ambient, [&](const Wavelengths at) { return conductor.refractive_index(at); }, interface.light, interface.split, conductor(cosine));
        };
        return mixed(conducting, dielectric, metallic);
    }

    auto repeated() const -> float3 {
        const float3 mean = conductance * conductor.mean();
        const float3 lost = facets.visible().lost;
        return conducting * mean * mean * (1.0F - lost) / (1.0F - mean * lost);
    }

    template <typename... At>
    auto crossing(const Visible_facets at, const At... cosine) const -> Energy {
        const auto parted = [&](const float3 passed, const float3 above, const float3 below, const float3 extinguished) {
            return Energy{.passed = passed, .upward = above + extinguished * cloud.reflected, .downward = below + extinguished * cloud.transmitted};
        };
        const auto solid = [&] {
            const float3 budget = interface.entered(at);
            const float3 lost =
                metal::min(budget, float3(bends() * metal::saturate(facets.mean([&](const Microfacets lobe) { return Hazy_facets::strayed_energy(index, lobe.alpha(cosine...), cosine.z...); }))));
            const float returned = mean_dielectric_fresnel(index);
            const float3 survival = through(at.cosine);
            return parted((budget - lost) * survival, returned * lost * survival, (1.0F - returned) * lost * survival, budget * (1.0F - survival));
        };
        const auto sheet = [&] {
            const Sheet pane = wall(at.cosine);
            const Visible_facets visible = wall_facets().visible(cosine...);
            const float3 passed = metal::min(pane.transmitted, (1.0F - visible.lost) * wall(visible.cosine).transmitted);
            return parted(passed, at.lost * pane.reflected, pane.transmitted - passed, metal::fdim(float3(1.0F), pane.reflected + pane.transmitted));
        };
        const auto crossed = [&] {
            const Energy whole = mixed(walled, solid, sheet) * clear();
            return with<&Energy::passed>(whole, whole.passed * inner.whole());
        };
        return clear() > 0.0F ? crossed() : Energy{};
    }

    auto energy(const Visible_facets at, const float3 buried_seen, const thread Energy& glass, const thread Flashing& seen) const -> Energy {
        const float3 met = 1.0F - at.lost;
        const float3 mirrored = met * reflectance(at.cosine);
        const float3 entered = (1.0F - conducting) * interface.entered(at);
        const float3 shone = seen.share * entered * seen.color;
        const float3 spared = seen.spared * flashed(0.0F).spared;
        return glass
               + Energy{
                   .mirrored = mirrored + shone,
                   .spread = facets.mean([](const Microfacets lobe) { return lobe.alpha(); }) * mirrored + metal::min(index * facets.broad.alpha(), 1.0F) * shone,
                   .upward = entered * (spared * (opaque.albedo + interior.reflected + buried_seen) + (1.0F - seen.share) * flash) + at.lost * repeated(),
                   .downward = entered * spared * interior.transmitted,
               };
    }

    template <typename... At>
    auto energy(const At... direction) const -> Energy {
        const Visible_facets at = facets.visible(direction...);
        return energy(at, buried, crossing(at, direction...), flashing(direction...));
    }
};

static inline auto glow_of(const shading_surface_properties& surface) -> shading_fluorescence {
    return {surface.fluorescence.rgb, surface.fluorescence.a, surface.fluorescence_band.x, surface.fluorescence_band.y * metal::rsqrt(half_height_variance)};
}

struct Base {
    shading_surface_properties surface;
    metal::float3x3 frame;
    float3 hidden = 0.0F;

    auto flesh() const -> Medium<> { return medium_of(1.0F / metal::max(surface.subsurface_radius.rgb, FLT_EPSILON), scattering_albedo(surface.subsurface.rgb, surface.subsurface_radius.a)); }

    auto glass() const -> Medium<> { return medium_of(tint_depth() * safe_div(1.0F, surface.transmission_depth), metal::saturate(surface.scattering.rgb)); }

    [[gnu::always_inline]] auto substance(const Shading_context context) const -> Substance {
        const float thin = surface.thin_wall;
        const float solid = (1.0F - thin) * fleshy();
        const bool within = context.within && surface.transmission.a > 0.0F;
        const bool deep = surface.thickness <= 0.0F && surface.transmission_depth > 0.0F && (1.0F - thin) * surface.transmission.a > 0.0F && metal::any(surface.scattering.rgb > 0.0F);
        constexpr float endless = 1.0e+6F;
        const float thickness = (deep ? endless : surface.thickness) * float(!within && (!context.walked || thin > 0.0F));
        const float walled = metal::max(thin, float(thickness > 0.0F && !context.walked));
        const bool dispersed = surface.dispersion * surface.transmission.a * (1.0F - walled) > 0.0F;
        const Film film = film_of(surface, 1.0F - surface.film_on_coat);
        const bool inside = metal::abs(film.layer.index - surface.ior) < 0.01F;
        const Interface interface = Interface::of(surface, inside ? Film{} : film, context, within, dispersed);
        const float3 detail = hidden + tangent_covariance(context.variance, frame);
        const float ratio = surface.ior / context.ior;
        const float4 indices = dispersed ? Interface::bending(refractive_index(surface.ior, surface.dispersion)(interface.light.at) / context.ior) : float4(Interface::bending(ratio));
        const Sheet leaf = Sheet::leaf(surface.subsurface_radius.a) * (thin * fleshy() * surface.subsurface.rgb);
        const Sheet body = solid > 0.0F ? flesh().reduced(surface.subsurface_radius.a).sheet(metal::select(INFINITY, thickness, thickness > 0.0F)) * solid : Sheet{};
        const Medium medium = glass();
        const Sheet cloud =
            thickness > 0.0F && surface.transmission.a > 0.0F && metal::any(medium.scattering > 0.0F) ? medium.cloud(surface.scattering.a, thickness, mean_dielectric_fresnel(1.0F / ratio)) : Sheet{};
        const float3 opaque = surface.base.rgb * (surface.base.a * (1.0F - surface.transmission.a - fleshy()));
        const float flashed = flash(context.ior);
        const float kept = 1.0F - flashed;
        const float3 diffuse = opaque + leaf.reflected + body.reflected;
        const float sharpest = metal::max(surface.fuzz_roughness * surface.fuzz_roughness, slimmest_fiber * slimmest_fiber);
        return {
            .tint = surface.specular.rgb,
            .buried = kept * body.reflected * float(context.walked),
            .flash = flashed * surface.haze.rgb * diffuse,
            .layers = basis(leaned_axis(surface.haze_lean), float3(1.0F, 0.0F, 0.0F)),
            .ior = surface.ior,
            .film = inside ? film : Film{},
            .body = metal::clamp(diffuse, FLT_MIN, 1.0F),
            .lie = leaned_axis(surface.fuzz_lean) * metal::sqrt(1.0F - sharpest * sharpest),
            .deepening = float(metal::any(surface.fuzz_lean != 0.0F)) * surface.fuzz.a * (1.0F - surface.coat.a) * metal::fma(diffuse, float3(0.21F), float3(0.07F)),
            .depth = surface.transmission_depth > 0.0F ? medium.extinction() * thickness : tint_depth() * metal::mix(0.5F, 1.0F, walled),
            .indices = metal::select(indices, 1.0F / indices, bool4(within)),
            .conductor = {surface.conductor.rgb, float3(surface.edge)},
            .opaque = {kept * opaque, surface.diffuse_roughness},
            .interior = {kept * (leaf.reflected + body.reflected * float(!context.walked)), leaf.transmitted + body.transmitted * float(!context.walked)},
            .cloud = cloud,
            .facets =
                {
                    .core = Microfacets::rough(surface.roughness, surface.anisotropy, detail),
                    .broad = Microfacets::rough(surface.haze_roughness, surface.haze_anisotropy, detail),
                    .haze = surface.haze.rgb * (surface.haze.a * (1.0F - surface.haze_within)),
                },
            .interface = interface,
            .inner = with<&Inner_wall::normal>(context.inner, context.inner.normal * frame),
            .conducting = surface.conductor.a,
            .conductance = surface.conductor_weight,
            .transmitting = surface.transmission.a,
            .walled = walled,
            .index = metal::select(Interface::bending(ratio), 1.0F / Interface::bending(ratio), within),
        };
    }

    [[gnu::always_inline]] auto operator()(const Shading_context context) const {
        const Substance held = substance(context);
        const float3 view = context.view * frame;
        const Visible_facets at = held.facets.visible(view);
        const Visible_facets around = held.facets.visible();
        const Energy glass = held.crossing(at, view);
        const Energy usual = held.crossing(around);
        const Flashing seen = held.flashing(view);
        const float3 crossing = (1.0F - held.conducting) * held.interface.entered(at);
        const float3 reach = surface.subsurface_radius.rgb;
        const float3 spreading = float(metal::any(context.softened != 0.0F)) * (1.0F - surface.thin_wall) * safe_div(reach, float3(metal::max3(reach.x, reach.y, reach.z)));
        const float walked = float(context.walked) * (1.0F - surface.thin_wall) * fleshy() * (1.0F - flash(context.ior));
        const Energy own{.entering = walked * crossing, .emitted = surface.emission.rgb * surface.emission.a};
        return Lobes{
            .substance = held,
            .frame = frame,
            .view = view,
            .retroreflection = surface.retroreflection,
            .flash = seen,
            .remaining = held.flash * safe_div(1.0F - seen.share, 1.0F - held.flashing().share),
            .glints = context.glints,
            .body = safe_div(crossing, held.interface.mean_entry(around)),
            .repeated = held.repeated() * safe_div(at.lost, around.lost),
            .strayed = {safe_div(glass.upward, usual.upward), glass.downward},
            .softened = context.softened,
            .spread = spreading * crossing * held.interior.reflected * seen.spared * held.flashed(0.0F).spared,
            .entered = crossing,
            .metamerism = surface.metamerism,
            .glow = glow_of(surface),
            .glow_passed = 0.5F * surface.thin_wall,
            .outgoing = held.energy(at, float3(0.0F), glass, seen) + own,
        };
    }

private:
    struct Lobes {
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
        shading_fluorescence glow;
        float glow_passed;
        Energy outgoing;

        auto normal() const -> float3 { return frame[2]; }

        auto average() const -> Energy { return substance.energy(); }

        auto mirrored_share(const float3 direction) const -> float { return substance.energy(direction * frame).mirrored_share(); }

        auto evaluate(const float3 toward, const float radius = 0.0F) const -> Bsdf_value {
            const float3 light = toward * frame;
            const auto below = [&] { return substance.clear() > 0.0F ? passed(light, radius) : Bsdf_value{}; };
            const auto lit = [&] { return (light.z > 0.0F ? mirrored(light, radius) : below()) + Bsdf_value{.value = M_1_PI_F * metal::abs(light.z) * respread(light)}; };
            return view.z > 0.0F && light.z != 0.0F ? lit() : Bsdf_value{};
        }

        template <typename Around>
        [[gnu::always_inline]] auto lit(const Around around) const -> Seen_light {
            const auto gathered = [&](const Hazy_facets facets, const float3 toward, const auto response) {
                return facets.over([&](const Microfacets lobe) {
                    return around.received(Mirror_lobe::about(frame * toward, metal::copysign(1.0F, toward.z) * normal(), lobe.tensor(frame), lobe.alpha(toward)), response(lobe)).radiance;
                });
            };
            const auto mirror = [&](const float share, const float3 seen) {
                const auto answered = [&](const Microfacets lobe) {
                    const auto flashing = [&, lobe](const float3 light, const float radius) { return sparkling(lobe, seen + light * frame, radius); };
                    return Light_response{faced(), [&, lobe](const Incidence at) { return turned(lobe, seen, at.inside * frame, at.radius).value; }, float4(0.0F), 4.0F, flashing};
                };
                return share > 0.0F && metal::any(faced() > 0.0F) ? share * gathered(substance.facets, float3(-seen.xy, seen.z), answered) : float3(0.0F);
            };
            const auto within = [&] {
                const float3 seen = substance.bent(view);
                const metal::float3x3 grain = frame * substance.layers;
                const Microfacets facets = substance.facets.broad;
                const Mirror_lobe lobe = Mirror_lobe::about(frame * metal::reflect(-seen, substance.layers[2]), grain[2], facets.tensor(grain), facets.alpha(seen * substance.layers));
                const auto answered = [&](const Incidence at) {
                    const float3 inside = at.inside * frame;
                    return flashed(inside, refracted(inside, float3(0.0F, 0.0F, 1.0F), 1.0F / substance.index), at.radius).value;
                };
                return around.received(lobe.immersed(normal(), substance.index), Light_response{flashed(), answered, metamerism, 4.0F}).radiance;
            };
            const auto solid = [&] {
                const bool dispersed = metal::any(substance.indices != substance.index);
                return fold(Steps<wavelength_lanes>(dispersed ? wavelength_lanes : 1U), float3(0.0F), [&](const uint lane, const float3 sum) {
                    const float index = substance.indices[lane];
                    const float bend = 0.5F * (1.0F - 1.0F / index);
                    const float3 toward = refracted(-view, float3(0.0F, 0.0F, 1.0F), index);
                    const float3 color = outgoing.passed * (dispersed ? substance.interface.light.colors[int(lane)] : float3(1.0F));
                    return toward.z < 0.0F ? sum + gathered(substance.facets.scaled(bend * bend), toward, [&](const Microfacets) { return cosine_response(color); }) : sum;
                });
            };
            const auto wall = [&] {
                return substance.inner.parted([&](const float share, const float added, const auto onward) {
                    return gathered(substance.wall_facets(added), onward(-view), [&](const Microfacets lobe) {
                        const auto answered = [&, lobe](const Incidence at) { return share * substance.clear() * walled(lobe, onward(at.inside * frame), at.radius).value; };
                        return Light_response{outgoing.passed * safe_div(share, substance.inner.whole()), answered, float4(0.0F), 4.0F};
                    });
                });
            };
            const auto side = [&](const float outward, const float3 color, const float3 kept, const float glowing) {
                const Light_response response{color * kept, [&](const Incidence at) { return at.density * kept * respread(at.inside * frame); }, metamerism};
                const bool shows = metal::any(color > 0.0F) || glow.yield * glowing > 0.0F;
                const Received found = shows ? around.received(Mirror_lobe::lambertian(outward * normal()), response, glow) : Received{};
                return found.radiance + glowing * entered * found.glow;
            };
            const float3 scattered = side(1.0F, outgoing.upward, 1.0F - safe_div(spread, outgoing.upward), 1.0F - glow_passed) + side(-1.0F, outgoing.downward, float3(1.0F), glow_passed);
            const float3 softer = metal::any(spread > 0.0F) ? around.received(Mirror_lobe::lambertian(softened), cosine_response(spread, metamerism)).radiance : float3(0.0F);
            const float3 inner = flash.share > 0.0F ? within() : float3(0.0F);
            const float3 mirroring = mirror(1.0F - retroreflection, view);
            const float3 beyond = metal::any(outgoing.passed > 0.0F) ? mixed(substance.parallel(), solid, wall) : float3(0.0F);
            return {scattered + softer + inner + mirroring + mirror(retroreflection, returning()) + beyond, mirroring};
        }

        auto sample(const float3 random) const -> float3 {
            const Choice above = chosen(random.x, safe_div(luminance(outgoing.mirrored), luminance(outgoing.glossy())));
            const auto mirror = [&] {
                const Choice within = chosen(above.rest, safe_div(luminance(flashed()), luminance(outgoing.mirrored)));
                const Choice back = chosen(within.rest, retroreflection);
                const auto face = [&] { return substance.facets.drawn(back.rest).reflection(metal::select(view, returning(), bool3(back.first)), random.yz); };
                const auto flashing = [&] {
                    const float3 inside = substance.layers * substance.facets.broad.reflection(substance.bent(view) * substance.layers, random.yz);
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

        auto turned(const Microfacets facets, const float3 seen, const float3 light, const float radius) const -> Bsdf_value {
            const Bsdf_value reflected = facets.mirrored(seen, light, radius, [&](const float cosine) { return substance.reflectance(cosine); });
            const float flashing = sparkling(facets, seen + light, radius);
            return {flashing * reflected.value, reflected.density, flashing * reflected.mirrored};
        }

        auto flashed(const float3 inside, const float3 light, const float radius) const -> Bsdf_value {
            const float3 leaving = substance.bent(view);
            const float3 from = leaving * substance.layers;
            const float3 to = inside * substance.layers;
            const float slant = safe_div(metal::max(from.z, to.z) * inside.z, to.z * metal::max(leaving.z, inside.z));
            const float3 passed = slant * entered * substance.interface.entered(substance.facets.visible(light));
            const Bsdf_value seen =
                substance.facets.broad.mirrored(from, to, radius, [&](const float cosine) { return passed * substance.flashed(0.0F, substance.ior * substance.ior * (1.0F - cosine * cosine)).color; });
            return {seen.value, luminance(flashed()) * seen.density};
        }

        auto mirrored(const float3 light, const float radius) const -> Bsdf_value {
            const auto within = [&] {
                const float index = substance.index;
                const float3 inside = substance.bent(light);
                return flashed(inside, light, radius / index) * safe_div(light.z, index * index * inside.z, 1.0F);
            };
            const auto lobe = [&](const float3 seen) { return substance.facets.over([&](const Microfacets facets) { return turned(facets, seen, light, radius); }); };
            const Bsdf_value seen = mixed(retroreflection, [&] { return lobe(view); }, [&] { return with<&Bsdf_value::mirrored>(lobe(returning()), float3(0.0F)); });
            const Bsdf_value face{seen.value, luminance(faced()) * seen.density, seen.mirrored};
            return flash.share > 0.0F ? face + within() : face;
        }

        auto walled(const Microfacets facets, const float3 light, const float radius) const -> Bsdf_value {
            return facets.mirrored(view, float3(light.xy, -light.z), radius, [&](const float cosine) {
                return mixed(substance.walled, [&] { return (1.0F - substance.interface(cosine)) * substance.through(cosine); }, [&] { return substance.wall(cosine).transmitted; });
            });
        }

        auto passed(const float3 light, const float radius) const -> Bsdf_value {
            const Bsdf_value crossed = substance.inner.parted([&](const float share, const float added, const auto onward) {
                const float3 toward = onward(light);
                const auto solid = [&] {
                    const bool dispersed = metal::any(substance.indices != substance.index);
                    const Steps<wavelength_lanes> lanes(dispersed ? wavelength_lanes : 1U);
                    return fold(lanes, Bsdf_value{}, [&](const uint lane, const Bsdf_value sum) {
                        const float index = substance.indices[lane];
                        const float3 joined = safe_normalize(view + index * toward);
                        const float3 normal = joined * metal::copysign(1.0F, joined.z);
                        const float cosine = metal::dot(view, normal);
                        const float2 response = substance.bent_facets(added).mean([&](const Microfacets lobe) { return lobe.refracted(view, toward, normal, index); });
                        const float3 passed = (1.0F - substance.interface(cosine, index / substance.index)) * substance.through(cosine);
                        const float3 color = dispersed ? substance.interface.light.colors[int(lane)] : float3(1.0F);
                        return sum + Bsdf_value{response.x * color * passed, response.y / float(lanes.count)};
                    });
                };
                const auto wall = [&] { return substance.wall_facets(added).over([&](const Microfacets facets) { return walled(facets, toward, radius); }); };
                return toward.z < 0.0F ? mixed(substance.parallel(), solid, wall) * share : Bsdf_value{};
            });
            return {substance.clear() * crossed.value, luminance(outgoing.passed) * safe_div(crossed.density, substance.inner.whole())};
        }
    };

    auto tint_depth() const -> float3 { return -metal::log(metal::max(surface.transmission.rgb, FLT_MIN)); }

    auto fleshy() const -> float { return (1.0F - surface.transmission.a) * surface.subsurface.a; }

    MEANING("Light from inside the body that keeps its way as it leaves into this index, less the more a rough face bends it") auto flash(const float outside) const -> float {
        constexpr float scattered = 7.5F;
        return surface.haze.a * surface.haze_within * metal::exp(-scattered * surface.roughness * surface.roughness * metal::abs(surface.ior / outside - 1.0F));
    }
};

// --- [LAYER_STACKS]

template <typename Top, typename Below>
struct Over;

template <typename Lobe, typename Below>
struct Over<Layer<Lobe>, Below> {
    Layer<Lobe> top;
    Below below;

    [[gnu::always_inline]] auto operator()(const Shading_context context) const {
        const Layer<Lobe> layer = with<&Layer<Lobe>::lobe>(top, top.lobe.immersed(context, top.frame));
        const float coverage = layer.weight * float(!context.within && metal::dot(context.view, layer.frame[2]) > 0.0F);
        return Lobes<decltype(below(context))>::of(layer, under(context, layer.lobe.index(), coverage), context.view, coverage);
    }

private:
    [[gnu::always_inline]] auto under(const Shading_context context, const float index, const float coverage) const -> metal::array<decltype(below(context)), Lobe::media> {
        if constexpr (Lobe::media == 1U) {
            return {{below(context)}};
        } else {
            const auto coated = [&]() __attribute__((always_inline)) {
                const auto spread = context.variance * (1.0F / (index * index)) + top.lobe.facets.tensor(top.frame) * crossing_spread(1.0F - 1.0F / index);
                return below(with<&Shading_context::view, &Shading_context::ior, &Shading_context::variance>(context, refracted(context.view, top.frame[2], index), context.ior * index, spread));
            };
            return {{coverage > 0.0F ? coated() : decltype(below(context)){}, coverage < 1.0F ? below(context) : decltype(below(context)){}}};
        }
    }

    template <typename Lower>
    struct Lobes {
        Layer<Lobe> top;
        metal::array<Lower, Lobe::media> below;
        float3 view;
        float coverage;
        float index;
        float alpha;
        float escaping;
        Energy own;
        float3 upward;
        float3 through;
        float3 outward;
        Sheet repeated;
        Energy mean;
        Energy outgoing;

        [[gnu::always_inline]] static auto of(const Layer<Lobe> top, const metal::array<Lower, Lobe::media> below, const float3 view, const float coverage) -> Lobes {
            const thread Lower& exposed = below[Lobe::media - 1U];
            const auto covered = [&]() __attribute__((always_inline)) -> Lobes {
                const float bend = top.lobe.index();
                const Energy base = below[0].average();
                const float3 crossing = top.lobe.entered();
                const float3 leaving = top.passed(bend);
                const float open = luminance(crossing);
                const float freed = metal::saturate(open / (bend * bend));
                const float diffuse = open * (1.0F - freed);
                const float held = metal::saturate(safe_div(bend < 1.0F ? diffuse : metal::mix(diffuse, top.lobe.trapped(base.alpha()), base.mirrored_share()), open));
                const float3 bounced = top.underside * leaving * leaving * base.reflected();
                const float3 settled = safe_div(bounced, 1.0F - (1.0F - freed) * bounced);
                const Sheet settling{base.reflected() * metal::mix(float3(1.0F), freed * settled, top.darkening), base.transmitted() * settled * top.darkening};
                const auto exchanged = [&](const float3 entering, const float3 out) { return Energy{.upward = entering * out * settling.reflected, .downward = entering * settling.transmitted}; };
                const Lobes stack{.top = top, .below = below, .view = view, .coverage = coverage, .index = bend, .alpha = base.alpha(), .escaping = freed};
                const float3 local = view * top.frame;
                const float3 entered = coverage * stack.crossing(local);
                const float3 inward = coverage * crossing * leaving;
                const float3 sent = leaving * (1.0F - held);
                const Energy uncovered = coverage < 1.0F ? exposed.average() * (1.0F - coverage) : Energy{};
                const Energy again = exchanged(entered * stack.trapped(local, refracted(view, top.frame[2], bend)), float3(1.0F));
                const Energy mirrored = top.own(coverage * (1.0F - top.lobe.entered(local)));
                const auto emerging = [&](const uint medium, const Energy sum) __attribute__((always_inline)) {
                    const Energy leaves = below[medium].outgoing;
                    const float3 share = reaching(medium, entered, coverage);
                    return sum + with<&Energy::upward>(leaves * Sheet{share, share}, leaves.upward * reaching(medium, entered * sent, coverage));
                };
                return with<&Lobes::own, &Lobes::upward, &Lobes::through, &Lobes::outward, &Lobes::repeated, &Lobes::mean, &Lobes::outgoing>(stack,
                    mirrored,
                    again.upward * leaving,
                    entered,
                    sent,
                    Sheet{safe_div(again.upward, float3(held * open)), again.downward},
                    uncovered + top.own(coverage * (1.0F - crossing)) + base * Sheet{inward * sent, inward} + exchanged(inward * held, leaving),
                    fold(Steps<uint(Lobe::media)>(), mirrored + again, emerging));
            };
            return coverage > 0.0F ? covered() : Lobes{.top = top, .below = below, .view = view, .index = 1.0F, .outgoing = exposed.outgoing};
        }

        auto normal() const -> float3 { return metal::select(below[Lobe::media - 1U].normal(), top.frame[2], bool3(coverage > 0.0F)); }

        auto average() const -> Energy { return coverage > 0.0F ? mean : below[Lobe::media - 1U].average(); }

        auto mirrored_share(const float3 direction) const -> float { return coverage > 0.0F ? mean.mirrored_share() : below[Lobe::media - 1U].mirrored_share(direction); }

        auto crossing(const float3 local) const -> float3 { return local.z > 0.0F ? top.lobe.entered(local) * top.passed(index, local.z) : float3(0.0F); }

        MEANING("Share of the light in a direction that the layer turns back into what lies beneath") auto trapped(const float3 local, const float3 inside) const -> float {
            return metal::mix(1.0F - escaping, top.lobe.trapped(alpha, local), below[0].mirrored_share(inside));
        }

        auto repeating(const float3 local, const float3 inside) const -> float3 { return trapped(local, inside) * crossing(local) * repeated.reflected; }

        static auto reaching(const uint medium, const float3 covered, const float covering) -> float3 { return float(medium == 0U) * covered + float(medium + 1U == Lobe::media) * (1.0F - covering); }

        auto evaluate(const float3 light, const float radius = 0.0F) const -> Bsdf_value {
            const float3 local = light * top.frame;
            const float cosine = local.z;
            const bool above = coverage > 0.0F && cosine > 0.0F;
            const float bend = metal::select(1.0F, index, above);
            const float3 inside = refracted(light, top.frame[2], bend);
            const float measure = safe_div(cosine, bend * bend * metal::dot(inside, top.frame[2]), 1.0F);
            const float3 entering = above ? crossing(local) : float3(1.0F);
            const auto returned = [&]() -> Bsdf_value {
                const Bsdf_value reflected = top.lobe.evaluate(view * top.frame, local, radius);
                const float3 share = coverage * top.underside;
                return {share * reflected.value + M_1_PI_F * cosine * repeating(local, inside), luminance(own.mirrored) * reflected.density, share * reflected.mirrored};
            };
            const auto passed = [&](const uint medium, const Bsdf_value sum) {
                const float bends = float(medium == 0U);
                const float3 share = reaching(medium, measure * through * entering, coverage);
                const auto seen = [&] {
                    const Bsdf_value under = below[medium].evaluate(metal::mix(light, inside, bends), metal::mix(radius, radius / bend, bends));
                    const float3 glossy = below[medium].outgoing.glossy();
                    const float drawn = safe_div(luminance(reaching(medium, measure * through, coverage) * glossy), luminance(glossy));
                    return sum + Bsdf_value{share * under.value, drawn * under.density, share * under.mirrored};
                };
                return metal::any(share > 0.0F) ? seen() : sum;
            };
            return fold(Steps<uint(Lobe::media)>(), above ? returned() : Bsdf_value{.value = M_1_PI_F * metal::abs(cosine) * repeated.transmitted}, passed);
        }

        template <typename Around>
        struct Beneath {
            const Lobes& over;
            Around around;

            template <typename Response>
            [[gnu::always_inline]] auto received(const Mirror_lobe lobe, const Response response, const shading_fluorescence body = {}) const -> Received {
                const float3 normal = over.top.frame[2];
                const bool rises = metal::dot(lobe.axis, normal) > 0.0F;
                const auto leaving = [&] {
                    const float cosine = refraction_cosine(lobe.cosine, 1.0F / (lobe.index * over.index));
                    return (1.0F - over.top.lobe.trapped(metal::min(lobe.index * lobe.facets, 1.0F), cosine)) * over.top.passed(over.index, cosine);
                };
                const float3 usual = !rises ? float3(1.0F) : lobe.diffuse ? over.outward : leaving();
                const auto entering = [&](const Incidence at) {
                    const auto crossed = [&] {
                        const float3 inside = lobe.diffuse ? refracted(at.outside, normal, over.index) : at.inside;
                        return over.crossing(at.outside * over.top.frame) * (lobe.diffuse ? 1.0F / (over.index * over.index) : 1.0F) * response.value(with<&Incidence::inside>(at, inside));
                    };
                    return rises ? crossed() : response.value(at);
                };
                const Received beyond = around.received(
                    rises && !lobe.diffuse ? lobe.immersed(normal, over.index) : lobe, Light_response{usual * response.color, entering, response.metamerism, response.fewest, response.flashing}, body);
                return {beyond.radiance, usual.b * beyond.glow};
            }
        };

        template <typename Around>
        [[gnu::always_inline]] auto lit(const Around around) const -> Seen_light {
            const auto covered = [&]() -> Seen_light {
                const float3 normal = top.frame[2];
                const auto received = [&](const Mirror_lobe& lobe, const auto& response) { return metal::any(response.color > 0.0F) ? around.received(lobe, response).radiance : float3(0.0F); };
                const auto turned = [&](const Incidence at) { return coverage * top.underside * top.lobe.evaluate(view * top.frame, at.inside * top.frame, at.radius).value; };
                const auto again = [&](const Incidence at) { return at.density * repeating(at.inside * top.frame, refracted(at.inside, normal, index)); };
                const float3 shown = received(top.lobe.shown(view * top.frame, top.frame), Light_response{own.reflected(), turned, float4(0.0F), 4.0F});
                const float3 spread = received(Mirror_lobe::lambertian(normal), Light_response{upward, again}) + received(Mirror_lobe::lambertian(-normal), cosine_response(repeated.transmitted));
                const Seen_light beneath = metal::any(through > 0.0F) ? below[0].lit(Beneath<Around>{*this, around}) * through : Seen_light{};
                return Seen_light{shown + spread, float(Lobe::mirrors) * shown} + beneath;
            };
            const Seen_light covering = coverage > 0.0F ? covered() : Seen_light{};
            return coverage < 1.0F ? covering + below[Lobe::media - 1U].lit(around) * float3(1.0F - coverage) : covering;
        }

        auto sample(const float3 random) const -> float3 {
            const float glossy = luminance(outgoing.glossy());
            const float reflected = luminance(own.mirrored);
            const Choice mirror = chosen(random.x, safe_div(reflected, glossy));
            const Choice covered = chosen(mirror.rest, safe_div(luminance(reaching(0U, through, coverage) * below[0].outgoing.glossy()), glossy - reflected));
            const auto leaving = [&] {
                const uint medium = uint(!covered.first) * (Lobe::media - 1U);
                const float3 inside = below[medium].sample(float3(covered.rest, random.yz));
                const float slope = metal::dot(inside, top.frame[2]);
                const float rarity = metal::select(1.0F, 1.0F / index, medium == 0U && slope > 0.0F);
                return refracted(inside, top.frame[2], rarity);
            };
            return mirror.first ? top.frame * top.lobe.drawn(view * top.frame, random.yz) : leaving();
        }
    };
};

template <typename Top, typename Below>
Over(Top, Below) -> Over<Top, Below>;

struct Bsdf_sample {
    float3 direction;
    float3 throughput;
    float3 mirrored;
    float density;
    bool enters;
};

template <typename Lobes>
struct Bsdf {
    Lobes lobes;
    metal::float3x3 horizon;
    float total;

    auto evaluate(const float3 light, const float radius = 0.0F) const -> Bsdf_value {
        const Bsdf_value scattered = lobes.evaluate(light, radius);
        const float cosine = metal::dot(light, horizon[2]);
        const float spread = metal::max(cosine * luminance(lobes.outgoing.upward), -cosine * luminance(lobes.outgoing.downward));
        return with<&Bsdf_value::density>(scattered, safe_div(metal::fma(M_1_PI_F, spread, scattered.density), total));
    }

    template <typename Evaluate>
    auto sample(const float3 random, const Evaluate evaluated) const -> Bsdf_sample {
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
        const Bsdf_value seen = enters ? Bsdf_value{} : evaluated(direction);
        return {
            .direction = direction,
            .throughput = safe_div(seen.value, float3(seen.density)) + float(enters) * safe_div(total, entering) * held.entering,
            .mirrored = safe_div(seen.mirrored, float3(seen.density)),
            .density = seen.density,
            .enters = enters,
        };
    }
};

template <typename Lobes>
Bsdf(Lobes, metal::float3x3, float) -> Bsdf<Lobes>;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto layered(
    const shading_surface_properties surface, const metal::float3x3 frame, const metal::float3x3 coat_frame, const float3 base_detail = float3(0.0F), const float3 coat_detail = float3(0.0F)) {
    const Layer<Lacquer> coat{
        .lobe = {Microfacets::rough(surface.coat_roughness, surface.coat_anisotropy, coat_detail), {.beneath = surface.coat_ior, .film = film_of(surface, surface.film_on_coat)}},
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
        return Layer<Microflakes>{.lobe = Microflakes::fibers(fibers, surface.fuzz_roughness), .frame = upright, .weight = surface.fuzz.a, .underside = surface.fuzz.rgb};
    };
    return Over{surface.fuzz.a > 0.0F ? sheen() : Layer<Microflakes>{.frame = frame}, Over{coat, Base{surface, frame, base_detail}}};
}

template <typename Layers>
[[gnu::always_inline]] static inline auto bsdf(const Layers layers, const Shading_context context) {
    const auto lobes = layers(context);
    return Bsdf{lobes, basis(lobes.normal()), lobes.outgoing.total()};
}

}

#endif
