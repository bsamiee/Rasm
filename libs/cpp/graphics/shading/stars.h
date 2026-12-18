#pragma once

#include "primitives.h"
#include "scatter.h"

#ifdef __METAL_VERSION__
#include "noise.h"
#endif

// --- [MODELS] --------------------------------------------------------------------------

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

static inline auto star_reach(const metal_star_parameters stars, const float size, const float gain) -> float {
    constexpr float seen = 0.001F;
    const float lit = gain * star_glare(gain) / seen;
    return size * metal::clamp(2.0F * metal::max(metal::fast::powr(metal::max(lit * stars.halo, 0.0F), 1.0F / 3.0F), metal::fast::sqrt(metal::max(lit * stars.spikes, 0.0F))), 3.5F, 64.0F);
}

static inline auto star_smear(const metal_star_parameters stars, const float2 at, const Scatter_lattice lattice) -> float2 {
    return float2(stars.streak) * metal::fast::exp2(stars.elements.parallax * lattice.depth) + at * (lattice.approach * stars.flight);
}

template <typename Read, typename Tint>
[[gnu::always_inline]] static inline auto star_light(const metal_star_parameters stars, const float2 at, const float pixel, const Read read, const Tint tint) -> float3 {
    const metal_scatter_parameters scatter = stars.elements;
    const float finest = 0.6F * pixel;
    const float jitter = 1.0F - scatter.evenness;
    const float2 slopes = float2(scatter.growth, scatter.rise);
    const float2 limits = metal::max(float2(scatter.size.value, scatter.gain.value), 0.0F) * metal::max(float2(scatter.size.least, scatter.gain.least), 1.0F);
    const auto lit = [&](const float3 held, const Scattered star, const float2 offset, const Scatter_lattice lattice, const float2 level_streak, const float k) __attribute__((always_inline)) {
        const float radius = metal::min(star_reach(stars, star.size, star.gain), 2.0F * lattice.cell);
        const float2 smear = level_streak + star.site * k;
        const float length = metal::length(smear);
        const float trail = metal::min(length, 2.0F * lattice.cell - radius);
        const float2 delta = trail > 0.0F ? segment_offset(offset, -smear * (trail / length), float2(0.0F)) : offset;
        const float distance = metal::length_squared(delta);
        const auto shine = [&]() __attribute__((always_inline)) {
            const float squared = distance / (star.size * star.size);
            const float edge = 1.0F - distance / (radius * radius);
            const float fall = 1.0F / (1.0F + 0.25F * squared);
            const auto spikes = [&] {
                const float sector = math_tau / stars.points;
                const float angle = metal::precise::atan2(delta.y, delta.x);
                const float across = metal::fast::sqrt(squared) * metal::sin(angle - sector * metal::rint(angle / sector));
                return stars.spikes * metal::fast::exp(-across * across);
            };
            const auto twinkled = [&] {
                const float3 phase = stars.rate * stars.elements.time + 64.0F * star.draw.y + float3(0.0F, 0.17F, 0.31F);
                const float3 noise = float3(gradient_noise(phase.x, star.key), gradient_noise(phase.y, star.key), gradient_noise(phase.z, star.key));
                return metal::fast::exp2(stars.twinkle * noise);
            };
            const float rays = stars.spikes > 0.0F && stars.points > 0.0F ? spikes() : 0.0F;
            const float glare = fall * (stars.halo * metal::fast::sqrt(fall) + rays);
            const float spread = metal::fast::exp(-0.5F * squared) + star_glare(star.gain) * glare;
            const float light = star.gain * star.share / (1.0F + trail / (star.size * metal::fast::sqrt(math_tau)));
            const float3 color = tint(star.draw.x) * (stars.twinkle == 0.0F ? float3(1.0F) : twinkled());
            return color * (light * edge * edge * spread);
        };
        return distance < radius * radius && star.gain > 0.0F ? held + shine() : held;
    };
    const auto leveled = [&](const auto& self, const float3 held, const int level) __attribute__((always_inline)) -> float3 {
        const Scatter_lattice lattice = scatter_lattice(scatter, level);
        const float bound = 2.0F * lattice.cell;
        const float half_cell = 0.5F * jitter * lattice.cell;
        const float2 most = limits * metal::fast::exp2(slopes * lattice.depth + metal::max(slopes, 0.0F));
        const float max_radius = metal::min(star_reach(stars, metal::max(most.x, finest), most.y), bound);
        const float max_radius2 = max_radius * max_radius * 1.002F;
        const float k = lattice.approach * stars.flight;
        const float s_min = 1.0F - metal::max(0.0F, k);
        const float2 level_streak = float2(stars.streak) * metal::fast::exp2(scatter.parallax * lattice.depth);
        const float2 v = level_streak + at * k;
        const float v_len = metal::length(v);
        const bool tight = s_min > 0.1F;
        const float r_eff = tight ? metal::min(max_radius / s_min, bound) : bound;
        const float bound_pad = k > 0.5F ? (2.0F * k - 1.0F) / s_min * max_radius : 0.0F;
        const float tau_max = tight && v_len > 1e-6F ? metal::min(1.0F / s_min, (bound + bound_pad) / v_len) : 0.0F;
        const float2 sweep = v * tau_max;
        const float sweep_len = v_len * tau_max;
        const float2 dir = sweep_len > 1e-6F ? v / v_len : float2(1.0F, 0.0F);
        const float2 min_reach = tight ? metal::max(metal::min(float2(0.0F), sweep) - r_eff, float2(-bound)) : float2(-bound);
        const float2 max_reach = tight ? metal::min(metal::max(float2(0.0F), sweep) + r_eff, float2(bound)) : float2(bound);
        const float2 point = (at - lattice.origin) / lattice.cell - 0.5F;
        const float2 margin = float2(0.5F * jitter);
        const int2 first = int2(metal::ceil(point + min_reach / lattice.cell - margin));
        const int2 last = int2(metal::floor(point + max_reach / lattice.cell + margin));
        const float box_pad = half_cell * (metal::abs(dir.x) + metal::abs(dir.y));
        const float perp_limit = r_eff + box_pad;
        const bool cull_oriented = tight && sweep_len > 1e-6F;
        const bool x_major = metal::abs(dir.x) >= metal::abs(dir.y);
        const float dm = x_major ? dir.x : dir.y;
        const float dn = x_major ? dir.y : dir.x;
        const float slope = cull_oriented ? dn / dm : 0.0F;
        const float n_half = cull_oriented ? perp_limit / (metal::abs(dm) * lattice.cell) + 1e-4F : 0.0F;
        const float om = x_major ? lattice.origin.x : lattice.origin.y;
        const float on = x_major ? lattice.origin.y : lattice.origin.x;
        const float am = x_major ? at.x : at.y;
        const float an = x_major ? at.y : at.x;
        const int m_first = x_major ? first.x : first.y;
        const int m_last = x_major ? last.x : last.y;
        const int n_first = x_major ? first.y : first.x;
        const int n_last = x_major ? last.y : last.x;
        const auto near_site = [&](const float2 site) __attribute__((always_inline)) {
            const float2 offset = at - site;
            const float2 smear = level_streak + site * k;
            const float len2 = metal::length_squared(smear);
            const auto streaked = [&]() __attribute__((always_inline)) {
                const float scale = metal::min(1.0F, bound * metal::fast::rsqrt(len2));
                const float proj = metal::clamp(metal::dot(offset, -smear) / len2, 0.0F, scale);
                return offset + smear * proj;
            };
            const float2 delta = len2 > 0.0F ? streaked() : offset;
            return metal::length_squared(delta) <= max_radius2;
        };
        const auto band = [&](const int m) __attribute__((always_inline)) -> int2 {
            const float cm = om + lattice.cell * (float(m) + 0.5F);
            const float n_mid = (an + (cm - am) * slope - on) / lattice.cell - 0.5F;
            return cull_oriented ? int2(metal::max(n_first, int(metal::ceil(n_mid - n_half))), metal::min(n_last, int(metal::floor(n_mid + n_half)))) : int2(n_first, n_last);
        };
        const auto visit = [&](const float3 sum, const int2 cell) __attribute__((always_inline)) -> float3 {
            const Scattered element = scatter_element_when(scatter, lattice, cell, finest, read, near_site);
            return element.share > 0.0F ? lit(sum, element, at - element.site, lattice, level_streak, k) : sum;
        };
        const auto walk = [&](const auto& again, const float3 sum, const int m, const int n, const int n_hi) __attribute__((always_inline)) -> float3 {
            const int2 cell = x_major ? int2(m, n) : int2(n, m);
            const float3 next = n <= n_hi ? visit(sum, cell) : sum;
            const bool advance_m = n >= n_hi;
            const int next_m = advance_m ? m + 1 : m;
            const int2 next_band = advance_m ? band(next_m) : int2(n + 1, n_hi);
            if (m == m_last && advance_m) {
                return next;
            }
            [[clang::musttail]] return again(again, next, next_m, next_band.x, next_band.y);
        };
        const auto run = [&]() __attribute__((always_inline)) {
            const int2 start_band = band(m_first);
            return walk(walk, held, m_first, start_band.x, start_band.y);
        };
        const float3 painted = metal::all(first <= last) ? run() : held;
        if (level + 1 == int(scatter.levels)) {
            return painted;
        }
        [[clang::musttail]] return self(self, painted, level + 1);
    };
    const int start = scatter.flying != 0U && metal::fract(scatter.zoom) > 0.0F ? -1 : 0;
    return scatter.levels == 0U || scatter.spacing <= 0.0F || scatter.density.value <= 0.0F ? float3(0.0F) : leveled(leveled, float3(0.0F), start);
}
#endif
