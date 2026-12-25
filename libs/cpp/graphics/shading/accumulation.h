#pragma once

#include "parameter.h"
#ifdef __METAL_VERSION__
#include "primitives.h"
#include "color.h"
#include "projections.h"
#include "sampling.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_accumulation {
    float interval MEANING("Seconds since the previous frame");
    float half_life MEANING("Seconds in which the weight of a frame halves, 0 to start anew");
    float response MEANING("Seconds in which the short memory halves that tells a change of light from noise");
    float clip MEANING("Deviations history may lie from its neighborhood, infinity for no limit");
    float certainty MEANING("Standard errors that count as a change of light, infinity to keep history through any");
    float separation MEANING("Share of its distance a surface may be off and still be the same one");
    float turn MEANING("Radians a surface may turn and still be the same one");
} metal_accumulation;

static_assert(sizeof(metal_accumulation) == 28U && alignof(metal_accumulation) == 4U);

#ifdef __METAL_VERSION__
namespace shading {

struct Surface {
    float distance;
    float4 normal;

    static auto from(const uint2 stored) -> Surface { return {as_type<float>(stored.x), metal::unpack_snorm10a2_to_float(stored.y)}; }

    auto stored() const -> uint2 { return uint2(as_type<uint>(distance), metal::pack_float_to_snorm10a2(normal)); }

    auto agreement(const Surface other, const float slope, const metal_accumulation settings) const -> float {
        const float apart = metal::abs(other.distance - distance) / metal::max(settings.separation * distance + slope, FLT_MIN);
        const float angle = metal::any(normal.xyz != 0.0F) ? metal::acos(metal::clamp(metal::dot(safe_normalize(normal.xyz), safe_normalize(other.normal.xyz)), -1.0F, 1.0F)) : 0.0F;
        const float same = 1.0F - metal::smoothstep(0.5F, 1.0F, metal::max(apart, angle / metal::max(settings.turn, FLT_MIN)));
        return surface_depth(distance) ? surface_depth(other.distance) ? same : 0.0F : float(!surface_depth(other.distance));
    }
};

struct History {
    float4 mean;
    float samples;
    float drift;
    float variance;

    static auto from(const float4 mean, const float3 state) -> History { return {mean, state.x, state.y, state.z * state.z}; }

    auto state() const -> float4 { return float4(samples, drift, metal::sqrt(variance), 0.0F); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto remembered(const float interval, const float half_life) -> float { return half_life > 0.0F ? metal::exp2(-interval / half_life) : 0.0F; }

static inline auto accumulated(const metal_accumulation settings, const metal::array<float4, 9> window, const History prior, const float blurred) -> History {
    const auto weighed = [&](const uint tap) {
        const bool given = present(window[tap]);
        const uint2 tent = 2U - metal::absdiff(uint2(tap % 3U, tap / 3U), uint2(1U));
        const float share = given ? float(tent.x * tent.y) : 0.0F;
        const float4 level = given ? window[tap] : float4(0.0F);
        return metal::float3x4(level, level * level, float4(1.0F, share, 0.0F, 0.0F)) * share;
    };
    const auto summed = [&](const auto... tap) { return (... + weighed(tap)); };
    const metal::float3x4 sums = summed(0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U, 8U);
    const float whole = metal::max(sums[2].x, 1.0F);
    const float4 mean = sums[0] / whole;
    const bool sampled = present(window[4]);
    const auto blended = [&] {
        const float4 rounding = mean * mean * (float(HALF_EPSILON) * float(HALF_EPSILON));
        const float4 variance = metal::max(sums[1] / whole - mean * mean, rounding) + prior.variance;
        const float lag = 1.0F - remembered(settings.interval, settings.response);
        const float drift = metal::fma(1.0F - lag, prior.drift, metal::sqrt(lag * (2.0F - lag)) * (rec709_luma(mean.rgb) - blurred));
        const float error = metal::sqrt(rec709_luma(metal::fma(variance, float4(sums[2].y / (whole * whole)), rounding).rgb) + FLT_MIN);
        const float steady = 1.0F - metal::smoothstep(1.0F, 2.0F, metal::abs(drift) / metal::max(settings.certainty * error, FLT_MIN));
        const float4 offset = prior.mean - mean;
        const float kept = 1.0F / metal::max(metal::length(offset / metal::max(settings.clip * metal::sqrt(variance + FLT_MIN), FLT_MIN)), 1.0F);
        const float4 past = metal::fma(offset, float4(kept), mean);
        const float held = prior.samples * steady * kept;
        const float fresh = sampled ? metal::max(1.0F / (held + 1.0F), 1.0F - remembered(settings.interval, settings.half_life)) : 0.0F;
        const float4 change = sampled ? window[4] - past : float4(0.0F);
        const float level = rec709_luma(change.rgb);
        return History{metal::fma(change, float4(fresh), past), sampled ? 1.0F / fresh : held, drift * steady, (1.0F - fresh) * metal::fma(fresh, level * level, prior.variance)};
    };
    return settings.half_life > 0.0F && prior.samples > 0.0F && present(blurred) ? sums[2].x > 0.0F ? blended() : prior : History{sampled ? window[4] : mean, float(sampled), 0.0F, 0.0F};
}

static inline auto catmull_rom(const float t) -> float4 {
    return float4(t * (t * (1.0F - 0.5F * t) - 0.5F), 1.0F + t * t * (1.5F * t - 2.5F), t * (0.5F + t * (2.0F - 1.5F * t)), t * t * (0.5F * t - 0.5F));
}

template <typename Agreement>
static inline auto recalled(const metal::texture2d<float> mean, const metal::texture2d<float> state, const float2 at, const Agreement agreement) -> History {
    constexpr uint headings = 8U;
    constexpr uint rings = 3U;
    constexpr uint surrounding = 12U;
    constexpr float same = 0.5F;
    const float2 foot = at - 0.5F;
    const int2 first = int2(metal::floor(foot));
    const float2 phase = foot - float2(first);
    const uint2 extent = texture_extent(mean);
    const auto trust = [&](const uint2 texel, const float4 level) { return present(level) ? agreement(texel) : 0.0F; };
    const auto taken = [&](const int2 place, const float share) {
        const uint2 texel = uint2(place);
        const auto held = [&] {
            const float4 level = mean.read(texel);
            const float3 stored = metal::is_null_texture(state) ? float3(float(HALF_MAX), 0.0F, 0.0F) : state.read(texel).xyz;
            const float weight = present(stored) ? trust(texel, level) * metal::min(stored.x, 1.0F) : 0.0F;
            return weight > 0.0F ? metal::float2x4(level, float4(stored, weight)) : metal::float2x4(0.0F);
        };
        return share > 0.0F && metal::all(texel < extent) ? held() : metal::float2x4(0.0F);
    };
    const auto weighed = [](const metal::float2x4 texel, const float share) { return metal::float2x4(texel[0], float4(texel[1].xyz, 1.0F)) * (texel[1].w * share); };
    const float4 shares((1.0F - phase.x) * (1.0F - phase.y), phase.x * (1.0F - phase.y), (1.0F - phase.x) * phase.y, phase.x * phase.y);
    const metal::array<metal::float2x4, 4> corners{{taken(first, shares.x), taken(first + int2(1, 0), shares.y), taken(first + int2(0, 1), shares.z), taken(first + 1, shares.w)}};
    const metal::float2x4 here = weighed(corners[0], shares.x) + weighed(corners[1], shares.y) + weighed(corners[2], shares.z) + weighed(corners[3], shares.w);
    const History smooth = History::from(here[0] / here[1].w, here[1].xyz / float3(1.0F, here[1].ww));
    const auto sharp = [&] {
        struct Sum {
            float4 level;
            float4 low;
            float4 high;
            bool whole;
        };

        const float4 across = catmull_rom(phase.x);
        const float4 down = catmull_rom(phase.y);
        const auto joined = [&](const Sum held, const uint2 cell, const auto fetch) {
            const float share = across[int(cell.x)] * down[int(cell.y)];
            const auto added = [&] {
                const metal::float2x4 texel = fetch(cell);
                return Sum{metal::fma(texel[0], float4(share), held.level), metal::min(held.low, texel[0]), metal::max(held.high, texel[0]), held.whole && texel[1].w > same};
            };
            return share != 0.0F ? added() : held;
        };
        const auto inner = [&](const uint2 cell) { return corners[(cell.y - 1U) * 2U + cell.x - 1U]; };
        const auto outer = [&](const uint2 cell) {
            const uint2 texel = uint2(first + int2(cell) - 1);
            const auto held = [&] {
                const float4 level = mean.read(texel);
                return metal::float2x4(level, float4(trust(texel, level)));
            };
            return metal::all(texel < extent) ? held() : metal::float2x4(0.0F);
        };
        const Sum middle = fold(Steps<4U>(), Sum{float4(0.0F), float4(INFINITY), float4(-INFINITY), true},
            [&](const uint index, const Sum held) { return joined(held, uint2(index & 1U, index >> 1U) + 1U, inner); });
        const auto ring = [&](const uint index, const Sum held) {
            const uint tap = index + 2U * uint(index > 4U) + 2U * uint(index > 6U);
            return joined(held, uint2(tap % 4U, tap / 4U), outer);
        };
        const Sum sum = fold(Steps<surrounding>(), middle, ring, [](const Sum held) { return held.whole; });
        return History{sum.whole ? metal::clamp(sum.level, sum.low, sum.high) : smooth.mean, smooth.samples, smooth.drift, smooth.variance};
    };
    const auto beside = [&] {
        const metal::float2x4 around = fold(Steps<headings * rings>(), metal::float2x4(0.0F), [&](const uint tap, const metal::float2x4 held) {
            const float2 heading = bearing(math_tau * float(tap % headings) / float(headings));
            return held + weighed(taken(int2(metal::round(foot)) + int2(metal::round(heading)) * int(2U << (tap / headings)), 1.0F), 1.0F);
        });
        return around[1].w > 0.0F ? History::from(around[0] / around[1].w, float3(1.0F, 0.0F, around[1].z / around[1].w)) : History{};
    };
    return here[1].w > 0.0F ? (metal::any(phase > 0.0F) ? sharp() : smooth) : beside();
}

template <typename Agreement>
static inline auto accumulated(const metal_accumulation settings,
    const metal::texture2d<float, metal::access::read> current,
    const metal::texture2d<float> mean,
    const metal::texture2d<float> state,
    const uint2 id,
    const float2 at,
    const Agreement agreement) -> History {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const auto level = [&](const auto... corner) { return (... + rec709_luma(mean.sample(linear, at + float2(corner & 1, corner >> 1) - 0.5F).rgb)) * 0.25F; };
    return accumulated(settings, clamped_window(current, int2(id), current.read(id)), recalled(mean, state, at, agreement), level(0, 1, 2, 3));
}

}
#endif
