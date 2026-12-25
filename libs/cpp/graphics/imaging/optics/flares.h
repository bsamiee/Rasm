#pragma once

#include "../../shading/aperture.h"
#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"
#include "../../shading/projections.h"

#ifdef __METAL_VERSION__
#include "../../shading/fields.h"
#include "../../shading/random/sequences.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto anchor_point(const Anchor_parameters anchor) -> float3 {
    const float4 target = float4(anchor.target);
    const Projected source = anchor.projected == 0U ? Projected{float2(anchor.position), INFINITY}
                             : target.w == 0.0F     ? distant(anchor.camera, target.xyz)
                                                    : camera_pixel(anchor.camera, float4(target.xyz, 1.0F));
    return present(float3(source.point, source.depth), present(source.point));
}

static inline auto optical_falloff(const float share, const float power) -> float {
    return share <= 0.0F ? 0.0F : power == 0.0F ? 1.0F : power == 1.0F ? share : power == 2.0F ? share * share : metal::fast::powr(share, power);
}

template <typename Spectrum>
static inline auto flare_light(const Flare_layer parameters, const float3 pixel, const Spectrum spectrum) -> float4 {
    const float3 source = anchor_point(parameters.anchor);
    const auto light = [&] {
        const float side = pixel.z;
        const metal::float3x2 frame = transform(parameters.frame);
        const metal::float2x2 axes(frame[0], frame[1]);
        const float2 at = frame * float3(source.xy - 0.5F, 1.0F);
        const float2 offset = axes * (pixel.xy - source.xy);
        const float2 point = at + offset;
        const float reach = metal::fast::length(offset);
        const float2 heading = reach > 0.0F ? offset / reach : float2(1.0F, 0.0F);
        const auto footprint = [&](const float2 normal) { return metal::abs(metal::dot(normal, axes[0])) + metal::abs(metal::dot(normal, axes[1])); };
        const auto colored = [&](const Flare_ramp ramp, const float4 share) __attribute__((always_inline)) {
            const float4 color = metal::any(share.rgb > 0.0F) ? spectrum(ramp, share.a) : float4(0.0F);
            return metal::fmax(share.rgb, 0.0F) * (color.rgb * color.a);
        };
        const auto hotspot = [&] {
            const float span = metal::max(parameters.hotspot_size, footprint(heading));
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
                const float4 site = float4(parameters.starburst_density / math_tau * heading, parameters.shimmer, 0.0F);
                const float angular = reach > 0.0F ? footprint(float2(-heading.y, heading.x)) / reach : INFINITY;
                const float resolved = parameters.starburst_density > 0.0F ? metal::saturate(1.0F - angular * parameters.starburst_density / math_tau) : 1.0F;
                const float grain = resolved > 0.0F ? metal::mix(0.5F, basis_sample(parameters.streaks, site, seeded(parameters.field)).value, resolved) : 0.5F;
                const float rays = metal::fast::powr(metal::max(metal::saturate(1.75F * grain - 0.45F), FLT_MIN), parameters.starburst_sharpness);
                const auto spikes = [&] {
                    const int blades = parameters.iris.blades;
                    const float sector = math_tau / float(blades * (blades % 2 == 0 ? 1 : 2));
                    const float angle = metal::precise::atan2(-heading.y, heading.x) - parameters.iris.rotation;
                    const float delta = metal::abs(angle - sector * metal::rint(angle / sector));
                    const float decay = 16.0F + 4.0F * parameters.starburst_sharpness;
                    const float half_arc = 0.5F * metal::min(angular, sector);
                    const float wa = metal::fast::exp(-decay * delta);
                    const auto integral = [&](const float from) { return metal::copysign(1.0F - metal::fast::exp(-decay * metal::abs(from)), from); };
                    const float end = delta + half_arc;
                    const float mass = end <= sector * 0.5F ? integral(end) : 2.0F * integral(sector * 0.5F) - integral(sector - end);
                    return half_arc * decay > metal::sqrt(FLT_EPSILON) ? (mass - integral(delta - half_arc)) / (2.0F * half_arc * decay) : wa;
                };
                const float principal = iris_circular(parameters.iris) ? 0.0F : spikes();
                const float chromatic = 0.35F * share * metal::clamp(parameters.fringe * 4.0F, -1.0F, 1.0F);
                const float3 dispersion(1.0F + chromatic, 1.0F, 1.0F - chromatic);
                return dispersion * (rays + 0.65F * principal * metal::fast::exp(-1.5F * share));
            };
            return float4(fade > 0.0F ? parameters.starburst_gain * fade * fade * streak() : float3(0.0F), share);
        };
        const auto bar = [&] {
            const float2 turn = float2(parameters.bar_turn);
            const float share = metal::abs(wedge(offset, turn)) / parameters.bar_length;
            const float profile = optical_falloff(1.0F - share, parameters.bar_fall);
            const float across = metal::abs(metal::dot(offset, turn)) * side;
            const float core = field_stroke(across, parameters.bar_thickness, footprint(turn) * side);
            const float sheen = 0.35F * metal::fast::exp(-across / metal::max(parameters.bar_thickness, 1.5F));
            return float4(float3(parameters.bar_gain * profile * (core + (1.0F - core) * sheen)), share);
        };
        const auto ring = [&] {
            const float2 radial = point - parameters.ring_magnification * at;
            const float delta = metal::fast::length(radial) - parameters.ring_radius;
            const float band_width = metal::max(parameters.ring_band, footprint(safe_normalize(radial)) * side);
            const auto band = [&](const float shift) { return field_stroke((delta + shift) * side, parameters.ring_width * side, band_width); };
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
            const auto weights = iris_weights(parameters.iris, metal::clamp(parameters.fringe, -1.0F, 1.0F));
            const float pixel_area = metal::abs(wedge(axes[0], axes[1])) * (side * side);
            const float aperture = iris_area(parameters.iris) * (parameters.ghost_size * parameters.ghost_size);
            const auto reflection = [&](const int ghost) __attribute__((always_inline)) {
                const float2 draw = unit_draws(int4(ghost, 0, 0, 0), field).xy;
                const float place = (float(ghost) + 0.5F + parameters.ghost_variation * (draw.y - 0.5F)) / float(parameters.ghost_count);
                const float spacing = parameters.ghost_spacing == 1.0F ? place : metal::fast::powr(metal::saturate(place), parameters.ghost_spacing);
                const float scale = metal::mix(parameters.ghost_first, parameters.ghost_last, spacing);
                const float shrink = 1.0F - parameters.ghost_variation * draw.x;
                const float radius = parameters.ghost_size * shrink;
                const float2 center = scale * at;
                const float2 delta = (point - center) * side;
                const float2 turned = metal::copysign(1.0F, scale) * delta * float2(1.0F, -1.0F);
                const float2 normal = safe_normalize(delta);
                const float ramp = parameters.ghost_softness * radius + side * footprint(metal::any(normal != 0.0F) ? normal : heading);
                const auto shaded = [&] {
                    const float2 shape = outline(turned);
                    const float meniscus = 0.55F + 0.85F * metal::smoothstep(0.55F, 0.96F, shape.x / metal::max(radius, FLT_MIN));
                    const float2 radial = 0.35F * center / (1.0F + 0.5F * metal::fast::length(center));
                    const float4 cat = iris_cat_eye(parameters.iris, radial)(turned, float4(radius));
                    const float density = parameters.ghost_gain * safe_div(aperture, metal::max(pixel_area, aperture * shrink * shrink));
                    return weights(shape, radius, ramp).rgb * cat.rgb * (meniscus * density);
                };
                return shrink > 0.0F && metal::fast::length(delta) <= (parameters.iris.circumradius * radius + ramp / 2.0F) / metal::min(parameters.iris.squeeze, 1.0F) ? float4(shaded(), place)
                                                                                                                                                                        : float4(0.0F);
            };
            return fold(0U, uint(parameters.ghost_count), 1U, direct, [&](const uint ghost, const float3 sum) { return sum + colored(parameters.spectra.ghosts, reflection(int(ghost))); });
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
        const uint count = uint(metal::min(float(parameters.samples), metal::ceil(metal::max(span, 0.0F))));
        const auto marched = [&] {
            const float interval = 1.0F / float(count);
            const float2 step = delta * (interval * span / distance);
            const float offset = count == 1U || parameters.jitter == 0.0F ? 0.5F : metal::fma(parameters.jitter, sample_sequence(uint2(point), parameters.seed.period, seeded({parameters.seed.seed, 0U, parameters.seed.stream}))(0U).square.x - 0.5F, 0.5F);
            return fold(0U, count, 1U, float4(0.0F, 0.0F, 0.0F, 1.0F), [&](const uint index, const float4 held) {
                const float sample = float(index) + offset;
                const float remaining = optical_falloff(float(count - 1U - index) * interval, parameters.falloff + 1.0F);
                return float4(metal::fma(float3(held.a - remaining), tap(point + sample * step), held.rgb), remaining);
            }).rgb;
        };
        return count > 0U && span > 0.0F ? marched() : tap(point);
    };
    return metal::isnan(source.z) ? float4(0.0F) : float4(parameters.gain > 0.0F ? parameters.gain * rays() : float3(0.0F), 1.0F);
}
#endif
