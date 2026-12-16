#pragma once

#include "../../shading/aperture.h"
#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"
#include "../../shading/projections.h"

#ifdef __METAL_VERSION__
#include "../../shading/fields.h"
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Anchor_parameters {
    metal_camera_parameters camera;
    packed_float4 target;
    packed_float2 position;
    uint32_t projected;
} Anchor_parameters;

typedef struct Flare_ramp {
    uint32_t first;
    uint32_t count;
    float offset;
} Flare_ramp;

typedef struct Flare_spectra {
    Flare_ramp hotspot;
    Flare_ramp starburst;
    Flare_ramp bar;
    Flare_ramp ring;
    Flare_ramp ghosts;
} Flare_spectra;

typedef struct Flare_layer {
    Anchor_parameters anchor;
    metal_noise_source_parameters streaks;
    metal_iris_parameters iris;
    metal_seed_parameters field;
    metal_seed_parameters draws;
    metal_packed_float3x2 frame;
    Flare_spectra spectra;
    float hotspot_gain;
    float hotspot_size;
    float hotspot_band;
    float starburst_gain;
    float starburst_length;
    float starburst_density;
    float starburst_sharpness;
    float shimmer;
    float bar_gain;
    float bar_length;
    float bar_thickness;
    packed_float2 bar_turn;
    float ring_gain;
    float ring_radius;
    float ring_width;
    float ring_band;
    float ring_magnification;
    float ghost_gain;
    float ghost_size;
    float ghost_first;
    float ghost_last;
    float ghost_variation;
    float ghost_softness;
    int32_t ghost_count;
    float fringe;
    float bar_fall;
    float ghost_spacing;
} Flare_layer;

typedef struct Flare_occlusion {
    Anchor_parameters anchor;
    float radius;
} Flare_occlusion;

typedef struct Ray_occlusion {
    Anchor_parameters anchor;
} Ray_occlusion;

typedef struct Ray_march {
    Anchor_parameters anchor;
    metal_seed_parameters seed;
    float reach;
    float jitter;
    float gain;
    float falloff;
    uint32_t samples;
} Ray_march;

static_assert(sizeof(Anchor_parameters) == 180U && alignof(Anchor_parameters) == 4U);
static_assert(sizeof(Flare_ramp) == 12U && alignof(Flare_ramp) == 4U);
static_assert(sizeof(Flare_spectra) == 60U && alignof(Flare_spectra) == 4U);
static_assert(sizeof(Flare_layer) == 528U && alignof(Flare_layer) == 4U);
static_assert(sizeof(Flare_occlusion) == 184U && alignof(Flare_occlusion) == 4U);
static_assert(sizeof(Ray_occlusion) == 180U && alignof(Ray_occlusion) == 4U);
static_assert(sizeof(Ray_march) == 212U && alignof(Ray_march) == 4U);
static_assert(__builtin_offsetof(Anchor_parameters, target) == 152U && __builtin_offsetof(Anchor_parameters, projected) == 176U);
static_assert(__builtin_offsetof(Flare_layer, iris) == 284U && __builtin_offsetof(Flare_layer, spectra) == 356U);
static_assert(__builtin_offsetof(Flare_layer, hotspot_gain) == 416U && __builtin_offsetof(Flare_layer, fringe) == 516U);
static_assert(__builtin_offsetof(Ray_march, reach) == 192U && __builtin_offsetof(Ray_march, gain) == 200U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto anchor_point(const Anchor_parameters anchor) -> float3 {
    const float4 target = float4(anchor.target);
    const Projected source = anchor.projected == 0U ? Projected{float2(anchor.position), INFINITY}
                             : target.w != 0.0F     ? camera_pixel(anchor.camera, float4(target.xyz, 1.0F))
                                                    : distant(anchor.camera, target.xyz);
    return present(float3(source.point, source.depth), present(source.point));
}

static inline auto optical_falloff(const float share, const float power) -> float {
    return share <= 0.0F ? 0.0F : power == 0.0F ? 1.0F : power == 2.0F ? share * share : metal::fast::powr(share, power);
}

template <typename Spectrum>
static inline auto flare_light(const Flare_layer parameters, const float3 pixel, const Spectrum spectrum) -> float4 {
    const float3 source = anchor_point(parameters.anchor);
    const auto light = [&] {
        const float side = pixel.z;
        const metal::float3x2 frame = transform(parameters.frame);
        const float2 point = frame * float3(pixel.xy - 0.5F, 1.0F);
        const float2 at = frame * float3(source.xy - 0.5F, 1.0F);
        const float2 offset = point - at;
        const float reach = metal::fast::length(offset);
        const auto colored = [&](const Flare_ramp ramp, const float4 share) __attribute__((always_inline)) {
            const float4 color = metal::any(share.rgb > 0.0F) ? spectrum(ramp, share.a) : float4(0.0F);
            return metal::fmax(share.rgb, 0.0F) * (color.rgb * color.a);
        };
        const auto hotspot = [&] {
            const float span = metal::max(parameters.hotspot_size, 1.0F / metal::max(side, 1.0F));
            const float norm = reach / span;
            const float soft = metal::max(parameters.hotspot_band / (span * side), 0.15F);
            const float core = 1.0F / (1.0F + norm * norm / (0.08F + 0.45F * soft * soft));
            const float halo = metal::fast::exp(-norm / (0.65F + soft));
            const float profile = (0.72F * core + 0.48F * halo) * (1.0F - metal::smoothstep(1.6F, 3.2F, norm));
            return float4(float3(parameters.hotspot_gain * profile), metal::saturate(0.5F * norm));
        };
        const auto starburst = [&] {
            const float share = reach / parameters.starburst_length;
            const float fade = 1.0F - share;
            const auto streak = [&] {
                const float2 heading = reach > 0.0F ? offset / reach : float2(1.0F, 0.0F);
                const float4 site = float4(parameters.starburst_density / math_tau * heading, parameters.shimmer, 0.0F);
                const float grain = basis_sample(parameters.streaks, site, seeded(parameters.field)).value;
                const float rays = metal::fast::powr(metal::max(metal::saturate(1.75F * grain - 0.45F), FLT_MIN), parameters.starburst_sharpness);
                const int blades = metal::max(parameters.iris.blades, 2);
                const float spikes = float(blades * (blades % 2 == 0 ? 1 : 2));
                const float sector = math_tau / spikes;
                const float angle = metal::precise::atan2(-heading.y, heading.x) - parameters.iris.rotation;
                const float delta = angle - sector * metal::rint(angle / sector);
                const float principal = metal::fast::exp(-metal::abs(delta) * (16.0F + 4.0F * parameters.starburst_sharpness));
                const float3 dispersion = parameters.fringe == 0.0F
                                              ? float3(1.0F)
                                              : metal::mix(float3(1.0F), float3(1.0F + 0.35F * share, 1.0F, 1.0F - 0.35F * share), metal::saturate(metal::abs(parameters.fringe) * 4.0F));
                return dispersion * (rays + 0.65F * principal * metal::fast::exp(-1.5F * share));
            };
            return float4(fade > 0.0F ? parameters.starburst_gain * fade * fade * streak() : float3(0.0F), share);
        };
        const auto bar = [&] {
            const float2 turn = float2(parameters.bar_turn);
            const float share = metal::abs(wedge(offset, turn)) / parameters.bar_length;
            const float profile = optical_falloff(1.0F - share, parameters.bar_fall);
            const float across = metal::abs(metal::dot(offset, turn)) * side;
            const float core = field_stroke(across, parameters.bar_thickness, 1.0F);
            const float sheen = 0.35F * metal::fast::exp(-across / metal::max(parameters.bar_thickness, 1.5F));
            return float4(float3(parameters.bar_gain * profile * (core + (1.0F - core) * sheen)), share);
        };
        const auto ring = [&] {
            const float delta = metal::fast::distance(point, parameters.ring_magnification * at) - parameters.ring_radius;
            const auto band = [&](const float shift) { return field_stroke((delta + shift) * side, parameters.ring_width * side, parameters.ring_band); };
            const float spread = parameters.fringe * parameters.ring_width * 0.6F;
            const float3 profile = parameters.fringe == 0.0F ? float3(band(0.0F)) : float3(band(-spread), band(0.0F), band(spread));
            return float4(parameters.ring_gain * profile, delta / parameters.ring_width + 0.5F);
        };
        const auto component = [&](const float gain, const float size, const Flare_ramp ramp, const auto profile)
                                   __attribute__((always_inline)) { return gain > 0.0F && size > 0.0F ? colored(ramp, profile()) : float3(0.0F); };
        const float3 direct = component(parameters.hotspot_gain, parameters.hotspot_size, parameters.spectra.hotspot, hotspot)
                              + component(parameters.starburst_gain, parameters.starburst_length, parameters.spectra.starburst, starburst)
                              + component(parameters.bar_gain, parameters.bar_length, parameters.spectra.bar, bar)
                              + component(parameters.ring_gain, parameters.ring_width, parameters.spectra.ring, ring);
        const auto ghosts = [&] {
            const uint field = seeded(parameters.draws);
            const auto outline = iris_outline(parameters.iris);
            const auto weights = iris_weights(parameters.iris, parameters.fringe);
            const auto reflection = [&](const int ghost) __attribute__((always_inline)) {
                const float2 draw = unit_draws(int4(ghost, 0, 0, 0), field).xy;
                const float place = (float(ghost) + 0.5F + parameters.ghost_variation * (draw.y - 0.5F)) / float(parameters.ghost_count);
                const float spacing = parameters.ghost_spacing == 1.0F ? place : metal::fast::powr(metal::saturate(place), parameters.ghost_spacing);
                const float scale = metal::mix(parameters.ghost_first, parameters.ghost_last, spacing);
                const float shrink = 1.0F - parameters.ghost_variation * draw.x;
                const float radius = parameters.ghost_size * shrink;
                const float ramp = parameters.ghost_softness * radius + 1.0F;
                const float2 center = scale * at;
                const float2 delta = (point - center) * side;
                const float2 turned = metal::copysign(1.0F, scale) * delta * float2(1.0F, -1.0F);
                const auto shaded = [&] {
                    const float2 shape = outline(turned);
                    const float meniscus = 0.55F + 0.85F * metal::smoothstep(0.55F, 0.96F, shape.x / metal::max(radius, FLT_MIN));
                    const float2 radial = 0.35F * center / (1.0F + 0.5F * metal::fast::length(center));
                    const float4 cat = iris_cat_eye(parameters.iris, radial)(turned, float4(radius));
                    return weights(shape, radius, ramp).rgb * cat.rgb * (meniscus * parameters.ghost_gain / (shrink * shrink));
                };
                return shrink > 0.0F && metal::fast::length(delta) <= (parameters.iris.circumradius * radius + ramp / 2.0F) / metal::min(parameters.iris.squeeze, 1.0F) ? float4(shaded(), place)
                                                                                                                                                                        : float4(0.0F);
            };
            const auto summed = [&](const auto& self, const int ghost, const float3 sum) -> float3 {
                return ghost < parameters.ghost_count ? self(self, ghost + 1, sum + colored(parameters.spectra.ghosts, reflection(ghost))) : sum;
            };
            return summed(summed, 0, direct);
        };
        return parameters.ghost_gain > 0.0F && parameters.ghost_size > 0.0F && parameters.ghost_count > 0 ? ghosts() : direct;
    };
    return metal::isnan(source.z) ? float4(0.0F) : float4(light(), 1.0F);
}

template <typename Tap>
static inline auto ray_light(const Ray_march parameters, const float2 point, const Tap tap) -> float4 {
    const float3 source = anchor_point(parameters.anchor);
    const auto rays = [&] {
        const float2 delta = source.xy - point;
        const float distance = metal::fast::length(delta);
        const float span = metal::min(parameters.reach, distance);
        const uint count = uint(metal::min(float(parameters.samples), metal::max(1.0F, metal::ceil(span))));
        const auto marched = [&] {
            const float interval = 1.0F / float(count);
            const float2 step = delta * (interval * span / distance);
            const float offset = 0.5F + (parameters.jitter == 0.0F ? 0.0F : parameters.jitter * (unit_draws(int4(int2(point), 0, 0), seeded(parameters.seed)).x - 0.5F));
            const auto integrated = [&](const auto& self, const uint index, const float4 sum) -> float4 {
                const float weight = optical_falloff(1.0F - (float(index) + 0.5F) * interval, parameters.falloff);
                return index < count ? self(self, index + 1U, sum + weight * float4(tap(point + (float(index) + offset) * step), 1.0F)) : sum;
            };
            const float4 sum = integrated(integrated, 0U, float4(0.0F));
            return sum.a > 0.0F ? sum.rgb / sum.a : tap(point);
        };
        return count > 1U ? marched() : tap(point);
    };
    return metal::isnan(source.z) ? float4(0.0F) : float4(parameters.gain * rays(), 1.0F);
}
#endif
