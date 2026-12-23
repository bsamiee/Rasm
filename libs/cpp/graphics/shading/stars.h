#pragma once

#include "primitives.h"
#include "scatter.h"

#ifdef __METAL_VERSION__
#include "noise.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_star_parameters {
    metal_scatter_parameters elements;
    packed_float2 streak;
    float flight;
    float halo;
    float spikes;
    float points;
    float twinkle;
    float rate;
} metal_star_parameters;

static_assert(sizeof(metal_star_parameters) == 152U && alignof(metal_star_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto star_glare(const float gain) -> float { return gain / (1.0F + gain); }

template <typename Emission>
static inline auto star_palette(const uint count, const float draw, const Emission emission) -> float3 {
    const auto interpolated = [&] {
        const uint last = count - 1U;
        const float at = metal::saturate(draw) * float(last);
        const uint first = metal::min(uint(at), last);
        const float3 near = emission(first);
        return first < last ? metal::mix(near, emission(first + 1U), at - float(first)) : near;
    };
    return count != 0U ? interpolated() : float3(0.0F);
}

[[gnu::always_inline]] static inline auto star_reach(const float2 lobes, const float size, const float gain) -> float {
    constexpr float threshold = 0.001F;
    const float2 peak = gain * star_glare(gain) * lobes / threshold;
    const float halo = metal::fast::powr(peak.x, 2.0F / 3.0F);
    return size * metal::max(2.0F * metal::sqrt(metal::max(metal::max(halo, peak.y) - 1.0F, 0.0F)), 3.5F);
}

[[gnu::always_inline]] static inline auto star_smear(const metal_star_parameters stars, const float2 at, const Scatter_lattice lattice) -> float2 {
    return float2(stars.streak) * metal::fast::exp2(stars.elements.parallax * lattice.depth) + at * (lattice.approach * stars.flight);
}

static inline auto star_gaussian(const float2 offset, const float2 along, const float span) -> float {
    const float middle = metal::dot(offset, along) + 0.5F * span;
    const auto averaged = [&] {
        const float near = metal::abs(middle) - 0.5F * span;
        const float far = metal::abs(middle) + 0.5F * span;
        const float mass = normal_survival(near) - normal_survival(far);
        const float cross = metal::dot(offset, float2(-along.y, along.x));
        return metal::fast::exp(-0.5F * cross * cross) * (metal::sqrt(math_tau) * metal::max(mass, 0.0F) / span);
    };
    return span > metal::sqrt(FLT_EPSILON) ? averaged() : metal::fast::exp(-0.5F * metal::length_squared(offset + along * (0.5F * span)));
}

template <typename Read, typename Tint>
[[gnu::always_inline]] static inline auto star_light(const metal_star_parameters stars,
    const float2 at,
    const float pixel,
    const Read read,
    const Tint tint,
    const float placement = -1.0F,
    const float2 variation = float2(0.0F),
    const float rotation = 0.0F,
    const float ray_width = 1.0F) -> float3 {
    const metal_scatter_parameters scatter = stars.elements;
    const float finest = 0.6F * pixel;
    const float2 lobes(metal::max(stars.halo, 0.0F), stars.points > 0.0F && ray_width > 0.0F ? metal::max(stars.spikes, 0.0F) : 0.0F);
    const auto sweep_limit = [](const Scatter_lattice lattice) { return 2.0F * lattice.cell; };
    const auto distance_to_trail = [](const float2 offset, const float2 smear, const float length, const float trail) {
        return trail > 0.0F ? segment_offset(offset, -smear * (trail / length), float2(0.0F)) : offset;
    };
    const auto lit = [&](const float3 held, const Scattered star, const float2 offset, const Scatter_lattice lattice) __attribute__((always_inline)) {
        const float bound = sweep_limit(lattice);
        const float radius = metal::min(star_reach(lobes, star.size, star.gain), bound);
        const float2 smear = star_smear(stars, star.site, lattice);
        const float length = metal::length(smear);
        const float trail = metal::min(length, bound - radius);
        const float2 delta = distance_to_trail(offset, smear, length, trail);
        const float distance = metal::length_squared(delta);
        const auto shine = [&]() __attribute__((always_inline)) {
            const float squared = distance / (star.size * star.size);
            const float edge = 1.0F - distance / (radius * radius);
            const float fall = 1.0F / (1.0F + 0.25F * squared);
            const auto spikes = [&] {
                const float angle = metal::precise::atan2(delta.y, delta.x) - rotation;
                const float cycles = period_product(angle / math_tau, stars.points);
                const float off_axis = (cycles - metal::rint(cycles)) * (math_tau / stars.points);
                const float across = metal::sqrt(squared) * metal::sin(off_axis) / ray_width;
                return lobes.y * metal::fast::exp(-across * across);
            };
            const auto twinkled = [&] {
                const Noise_point phase = Noise_point(scatter.time) * stars.rate;
                const auto channel = [&](const float channel_offset) { return gradient_noise(phase, star.key, float4(64.0F * star.draw.y + channel_offset)); };
                return metal::fast::exp2(stars.twinkle * float3(channel(0.0F), channel(0.17F), channel(0.31F)));
            };
            const float rays = lobes.y > 0.0F ? spikes() : 0.0F;
            const float glare = fall * (lobes.x * metal::fast::sqrt(fall) + rays);
            const float span = trail / star.size;
            const float2 along = trail > 0.0F ? smear / length : float2(0.0F);
            const float spread = star_gaussian(offset / star.size, along, span) + star_glare(star.gain) * glare / (1.0F + span / metal::sqrt(math_tau));
            return tint(star.draw.x) * (stars.twinkle == 0.0F ? float3(1.0F) : twinkled()) * (star.gain * star.share * edge * edge * spread);
        };
        return distance < radius * radius && star.gain > 0.0F ? held + shine() : held;
    };
    const auto planned = [&](const int level) {
        const Scatter_lattice lattice = scatter_lattice(scatter, level);
        const float bound = sweep_limit(lattice);
        const float2 most = scatter_attribute_bound(scatter, lattice, variation);
        const float radius = metal::min(star_reach(lobes, metal::max(most.x, finest), most.y), bound);
        const float approach = lattice.approach * stars.flight;
        const float remaining = 1.0F - metal::max(approach, 0.0F);
        const float2 smear = star_smear(stars, at, lattice);
        const float width = remaining > 0.0F ? metal::min(radius / remaining, bound) : bound;
        const float2 sweep = remaining > 0.0F ? smear / (1.0F - approach) : float2(0.0F);
        const float2 low = metal::max(metal::min(float2(0.0F), sweep) - width, -bound);
        const float2 high = metal::min(metal::max(float2(0.0F), sweep) + width, bound);
        const float2 axis = width < bound ? safe_normalize(smear) : float2(0.0F);
        return scatter_window(lattice, at, float4(low, high), scatter_jitter(scatter, placement), axis, width, metal::nextafter(radius * radius, INFINITY));
    };
    const auto near = [&](const Scatter_band plan, const float2 site) {
        const float2 smear = star_smear(stars, site, plan.lattice);
        const float length = metal::length(smear);
        const float2 delta = distance_to_trail(at - site, smear, length, metal::min(length, sweep_limit(plan.lattice)));
        return metal::length_squared(delta) <= plan.reach;
    };
    return scatter_swept(scatter, at, finest, read, float3(0.0F), planned, near, lit, scatter_start(scatter), scatter_end(scatter), placement, variation);
}
#endif
