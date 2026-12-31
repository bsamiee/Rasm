#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "body.h"
#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/scatter.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/effects/fields.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/lobes.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_layer_foil_orders = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FOIL]

typedef struct SUBJECT(relief) effect_foil_relief {
    packed_float2 lines PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of a wave over a unit of the figure, along each axis") USUAL(0.0F, 64.0F);
    float cross_lines PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of a second wave over a unit, along the other axis alone") USUAL(0.0F, 64.0F);
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the lines and the lozenges") USUAL(-1.5707963F, 1.5707963F);
    float arms PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Waves around the middle") USUAL(-32.0F, 32.0F);
    float winding PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of those arms for each doubling of the distance from the middle") USUAL(-6.2831853F, 6.2831853F);
    float circles PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Waves of those arms from the middle over a unit outward, whole circles without arms") USUAL(0.0F, 32.0F);
    float core PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Distance from the middle over which the waves set in");
    float fading PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Rate at which the waves die away outward") USUAL(0.0F, 8.0F);
    float waves PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Turns the crossed waves and arms give the grooves") USUAL(-1.0F, 1.0F);
    float crossed PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Turns the second wave gives them") USUAL(-1.0F, 1.0F);
    float clouds PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Turns smooth noise gives them") USUAL(-1.0F, 1.0F);
    float facets PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Turns each facet of cracked ice gives them") USUAL(-1.0F, 1.0F);
    float grain PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Features of that noise and facets over a unit") USUAL(1.0F, 32.0F);
    packed_float2 tiles PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Lozenges over a unit, along each axis") USUAL(0.0F, 64.0F);
    float tiled PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Turns by which one lozenge differs from the next at most") USUAL(-1.0F, 1.0F);
} effect_foil_relief;

typedef struct SUBJECT(light) effect_layer_foil {
    effect_foil_relief relief MEANING("How the grooves turn from place to place");
    shading_optical_grating grating;
    packed_float2 hues PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Part of the rainbow it shows, from violet at 0 to red at 1");
    packed_float2 center PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Points right and down from the corner of the layer to the middle of the figure") LANES("right", "down")
        USUAL(0.0F, 1024.0F);
    float span PARAMETER(parameter_unit_drawing, 0x1p-10F, INFINITY, "Points a unit of the figure spans");
    float strength PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on the light the grooves send back, which up to 1 is taken from what lies beneath") USUAL(0.0F, 1.0F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the grooves, which blurs one color into the next") USUAL(0.05F, 0.5F);
    float crossing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light of a second set of grooves across the first, whose rainbow rolls against it as the sheet leans");
    float turn PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Turns added to every groove") USUAL(-0.5F, 0.5F);
    uint32_t seed;
} effect_layer_foil;

// --- [FLAKES]

typedef struct SUBJECT(pattern) effect_layer_flake {
    packed_float3 color PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Reflectance of a flake, linear Rec.709, below 0 for a color outside those primaries") LANES("red", "green", "blue")
        USUAL(0.0F, 1.0F);
    float strength PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on their light, 0 for no flakes") USUAL(0.0F, 1.0F);
    float glint PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share that flashes as a facet does. The rest shines from every side, as a printed star");
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 1.5707963F, "Farthest a flake leans out of the sheet");
    float roughness PARAMETER(parameter_unit_one, 0.02F, 1.0F, "Perceptual roughness of a facet") USUAL(0.05F, 0.3F);
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius over which a flake fades at its edge");
    float spike PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light of the four rays of a flash beside that of the flake") USUAL(0.0F, 1.0F);
    float spike_reach PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Radii those rays run out") USUAL(1.0F, 6.0F);
    float spike_angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of those rays") USUAL(-0.7853982F, 0.7853982F);
} effect_layer_flake;

// --- [FINISHES]

typedef struct effect_layer_finish {
    effect_layer_body body MEANING("What the finish lies on, its rows after this record. With opacity 0 the finish lies on the layer itself");
    shading_scatter_settings flakes MEANING("Where flakes lie, their radii and their light, in shares of the shorter side from the middle of the layer");
    effect_layer_flake flake;
    effect_layer_foil foil;
    uint32_t reserved[3];
} effect_layer_finish;

// --- [SWEEP]

typedef struct SUBJECT(light) effect_layer_sweep {
    packed_float3 color MEANING("Light of the band, linear Rec.709");
    float progress PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Way the band has come, outside the layer at both ends");
    packed_float2 heading MEANING("Unit direction it moves in, right and down");
    float width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the layer over which it fades to each side") USUAL(0.05F, 0.4F);
} effect_layer_sweep;

static_assert(sizeof(effect_foil_relief) == 68U && sizeof(effect_layer_foil) == 120U && alignof(effect_layer_foil) == 4U);
static_assert(sizeof(effect_layer_flake) == 44U && sizeof(effect_layer_sweep) == 28U);
static_assert(alignof(effect_layer_finish) == 16U && __builtin_offsetof(effect_layer_finish, flakes) == sizeof(effect_layer_body));
static_assert(sizeof(effect_layer_finish) == sizeof(effect_layer_body) + sizeof(shading_scatter_settings) + sizeof(effect_layer_flake) + sizeof(effect_layer_foil) + 12U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Farthest a flake or its flash shows from its place, held to two cells of its level") [[gnu::always_inline]] static inline float effect_layer_flake_reach(
    const effect_layer_flake flake, const float size, const float cell, const float pixel) {
    const float rays = flake.spike * flake.glint > 0.0F ? flake.spike_reach * __builtin_fmaxf(size, 1.4142136F * pixel) : 0.0F;
    return __builtin_fminf(__builtin_fmaxf(size, rays), 2.0F * cell);
}

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Layer_ray {
    float3 toward;
    float3 across;
    float3 up;
    float3 irradiance;

    static auto of(const device shading_light* const lamp, const float3 point) -> Layer_ray {
        constexpr float3 turned(1.0F, -1.0F, 1.0F);
        const graphics::shading::Light light{*lamp};
        const graphics::shading::Face face = light.seen_from(point);
        const float3 toward = safe_normalize(face.middle);
        const auto arriving = [&] { return graphics::shading::Lamps<1U, const device shading_light*>{lamp, 1U}.irradiance(point, toward); };
        const auto deviation = [&](const float3 axis) __attribute__((always_inline)) {
            const float share = safe_div(light.round() ? 0.5F : metal::rsqrt(3.0F), metal::max(metal::length(face.middle), metal::length(axis)));
            return turned * share * (axis - metal::dot(axis, toward) * toward);
        };
        return {turned * toward, deviation(face.across), deviation(face.up), toward.z > 0.0F ? arriving() : float3(0.0F)};
    }
};

template <typename Read>
struct Layer_finish {
    const thread effect_layer_finish& record;
    const thread Site& site;
    Read elements;

    auto foiled() const -> bool { return record.foil.strength > 0.0F; }

    auto flaked() const -> bool { return record.flake.strength > 0.0F && record.flakes.levels > 0U; }

    auto shows() const -> bool { return record.body.light.lamps > 0U && (foiled() || flaked()); }

    auto operator()(const float2 slope, const device shading_light* const lamps, const float3 point) const -> Light_layer {
        const metal::float3x3 frame = graphics::shading::basis(slope_normal(slope), float3(1.0F, 0.0F, 0.0F));
        const Light_layer foil = foiled() ? Light_layer{grooved(frame, lamps, point), float4(mirrored(), 1.0F), 1.0F} : packed_layer(float4(0.0F));
        return flaked() ? packed_layer(sparkled(frame, lamps, point)).over(foil) : foil;
    }

    // --- [GROOVES]

    static auto turned(const thread effect_foil_relief& relief, const float2 point, const float pixel, const uint seed) -> float {
        const float radius = metal::length(point);
        const float2 place = point * relief.grain;
        const float2 leaned = point * rotation(relief.angle);
        const auto wavy = [&](const auto phase, const auto rate) __attribute__((always_inline)) { return metal::cos(phase) * sinc(pixel * rate / math_tau); };
        const auto waved = [&] {
            const float around = relief.arms * metal::precise::atan2(point.y, point.x) + relief.winding * metal::log2(metal::max(radius, FLT_MIN)) + math_tau * relief.circles * radius;
            const float along = metal::length(float2(relief.arms, relief.winding * M_LOG2E_F + math_tau * relief.circles * radius)) / metal::max(radius, pixel);
            const float3 wave = wavy(float3(leaned * float2(relief.lines), around), float3(float2(relief.lines), along));
            return wave.x * wave.y * wave.z * metal::exp(-relief.fading * radius) * metal::saturate(safe_div(radius, relief.core, 1.0F));
        };
        const auto cracked = [&] {
            const auto found = Cells<>{{}, 1.0F, 0.0F}(placed(place).branched(seed));
            return 0.5F * (place.x + found.first.from.x) + M_SQRT1_2_F * (metal::length(found.other.from) - metal::length(found.first.from));
        };
        const auto tiled = [&] {
            const float2 scaled = leaned * float2(relief.tiles);
            const float2 skewed(scaled.x + scaled.y, scaled.x - scaled.y);
            const float2 cell = metal::floor(skewed);
            const float sharpness = 1.0F / metal::max(pixel * (relief.tiles.x + relief.tiles.y), FLT_MIN);
            const float2 covered = metal::clamp(0.5F + (0.5F - metal::abs(skewed - cell - 0.5F)) * sharpness, 0.0F, metal::saturate(sharpness));
            return covered.x * covered.y * (unit_draws(int4(int2(cell), 0, 0), seed).x - 0.5F);
        };
        const float woven = (relief.waves != 0.0F ? relief.waves * waved() : 0.0F) + (relief.crossed != 0.0F ? relief.crossed * wavy(leaned.y * relief.cross_lines, relief.cross_lines) : 0.0F);
        return woven + (relief.tiled != 0.0F ? relief.tiled * tiled() : 0.0F) + (relief.clouds != 0.0F ? relief.clouds * perlin_noise(place, seed) : 0.0F)
               + (relief.facets != 0.0F ? relief.facets * cracked() : 0.0F);
    }

    auto grooved(const metal::float3x3 frame, const device shading_light* const lamps, const float3 point) const -> float3 {
        constexpr float faintest = 3.5F;
        constexpr float sharpest = 0x1p-16F;
        const thread effect_layer_foil& foil = record.foil;
        const float2 place = (site.local() - float2(foil.center)) / foil.span;
        const auto grooves = rotation(math_tau * (foil.turn + turned(foil.relief, place, site.pixel() / foil.span, foil.seed)));
        const shading_spectrum_samples visible = shading_spectrum_samples_visible;
        const float daylight = observed(visible, shading_spectrum_daylight_d65).received.y;
        const float2 hues = metal::saturate(float2(foil.hues));
        const float2 seen = metal::mix(float2(visible.shortest), float2(visible.longest), metal::max(hues.xx, hues));
        const auto range = with<&shading_spectrum_samples::shortest, &shading_spectrum_samples::longest>(visible, seen.x, metal::max(seen.y, metal::nextafter(seen.x, INFINITY)));
        const auto split = [&](const float2 across, const float2 variance, const float covariance, const float cosine) {
            const float along = metal::sqrt(variance.y);
            const auto parted = [&] {
                const float shared = covariance / variance.y;
                const float spread = metal::sqrt(metal::max(variance.x - shared * shared * variance.y, sharpest));
                const Diffraction orders{foil.grating, range, across.x - shared * across.y, spread, cosine, effect_layer_foil_orders};
                const float3 received = observed(orders, shading_spectrum_daylight_d65).received;
                return metal::max(transform(shading_color_gamut_rec709.from_xyz) * received, 0.0F) * (normal_density(across.y / along) / along / daylight);
            };
            return metal::abs(across.y) < faintest * along ? parted() : float3(0.0F);
        };
        const float3 sent = fold(Steps<effect_layer_most_lamps>(record.body.light.lamps), float3(0.0F), [&](const uint index, const float3 held) {
            const Layer_ray ray = Layer_ray::of(lamps + index, point);
            const float3 path = (ray.toward + float3(0.0F, 0.0F, 1.0F)) * frame;
            const float2 across = path.xy * grooves;
            const float2 wide = (ray.across * frame).xy * grooves;
            const float2 tall = (ray.up * frame).xy * grooves;
            const float slopes = path.z * foil.roughness * foil.roughness;
            const float2 variance = metal::max(0.5F * slopes * slopes + wide * wide + tall * tall, sharpest);
            const float covariance = wide.x * wide.y + tall.x * tall.y;
            const auto crossed = [&] { return foil.crossing * split(float2(across.y, -across.x), variance.yx, -covariance, path.z); };
            const auto lit = [&] { return ray.irradiance * (split(across, variance, covariance, path.z) + (foil.crossing > 0.0F ? crossed() : float3(0.0F))); };
            return metal::any(ray.irradiance != 0.0F) ? held + lit() : held;
        });
        return foil.strength * sent;
    }

    auto mirrored() const -> float3 {
        const float3 whole = record.foil.grating.efficiency(float4(0.0F), 2.0F, Wavelengths{float4(rgb_wavelengths, 1.0F), 0.0F}).rgb;
        return metal::mix(float3(1.0F), whole, metal::saturate(record.foil.strength * (1.0F + record.foil.crossing)));
    }

    // --- [FLAKES]

    auto sparkled(const metal::float3x3 frame, const device shading_light* const lamps, const float3 point) const -> float4 {
        struct Reflection {
            float3 halfway;
            float3 irradiance;
            graphics::shading::Microfacets facets;
        };

        const effect_layer_flake flake = record.flake;
        const uint count = record.body.light.lamps;
        const auto reflected = [&](const uint index) {
            const Layer_ray ray = Layer_ray::of(lamps + index, point);
            const float variance = 0.25F * (metal::length_squared(ray.across) + metal::length_squared(ray.up));
            return Reflection{safe_normalize(ray.toward + float3(0.0F, 0.0F, 1.0F)), ray.irradiance, graphics::shading::Microfacets::rough(flake.roughness, float2(0.0F), variance)};
        };
        const auto rays = collected<effect_layer_most_lamps>([&](const uint index) { return index < count ? reflected(index) : Reflection{}; });
        const float side = site.side();
        const float pixel = site.pixel() / side;
        const auto spiked = rotation(flake.spike_angle);
        const float spread = flake.spike * flake.glint > 0.0F ? flake.spike_reach : 0.0F;
        const auto read = elements.scatter(__builtin_offsetof(effect_layer_finish, flakes), site.middle(), float2(side));
        const auto reach = [=](const float size, const float, const Scatter_lattice lattice) { return effect_layer_flake_reach(flake, size, lattice.cell, pixel); };
        const float4 sent =
            Scatter(record.flakes)
                .fold(site.centered() / side, reach, M_SQRT2_F * pixel, read, float4(0.0F), [&](const float4 held, const Scatter_element found, const float2 offset, const Scatter_lattice) {
                    const float2 lean = bearing(flake.tilt * metal::sqrt(found.draw.x));
                    const float3 facet = frame * float3(lean.y * bearing(math_tau * found.draw.y), lean.x);
                    const float disc = found.disc(offset, flake.softness, pixel);
                    const float2 local = metal::abs(spiked * (offset / found.size));
                    const float2 arms = spread > 0.0F ? metal::exp(-2.0F * (local + local.yx / spread)) : float2(0.0F);
                    const float flash = flake.glint * (disc + flake.spike * (arms.x + arms.y));
                    const float even = (1.0F - flake.glint) * disc * M_1_PI_F;
                    const auto answered = [&](const uint index, const float3 sum) {
                        const Reflection ray = rays[index];
                        const float match = metal::dot(facet, ray.halfway);
                        const float spark = flash > 0.0F ? 0.25F * ray.facets.distribution(float3(metal::sqrt(metal::max(1.0F - match * match, 0.0F)), 0.0F, match)) : 0.0F;
                        return sum + (flash * spark + even) * ray.irradiance;
                    };
                    return flash + even > 0.0F ? held + found.share * float4(found.gain * fold(Steps<effect_layer_most_lamps>(count), float3(0.0F), answered), disc) : held;
                });
        return float4(flake.strength * float3(flake.color) * sent.rgb, metal::saturate(flake.strength) * metal::saturate(sent.a));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Layer, typename Read>
[[gnu::always_inline]] static inline auto drawn(const thread effect_layer_finish& record, const Layer_site<Layer> at, const Read elements) -> Lit_layer {
    return laid_out<true>(record.body, at, Layer_finish<Read>{record, at.site, elements});
}

static inline auto drawn(const thread effect_layer_sweep& record, const Site& at) -> Lit_layer {
    const float4 under = at.linear(at.color);
    const float away = metal::dot(at.uv() - 0.5F, safe_normalize(float2(record.heading))) - (2.0F * record.progress - 1.0F);
    return {under, under.a * (1.0F - metal::smoothstep(0.0F, metal::max(record.width, FLT_MIN), metal::abs(away))) * float3(record.color)};
}

#endif
