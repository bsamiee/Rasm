#pragma once

#include "parameter.h"
#ifdef __METAL_VERSION__
#include "color.h"
#include "primitives.h"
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

constexpr constant float stored_turn = 2.0F / 511.0F;

struct Surface {
    float distance;
    float4 normal;

    static auto from(const uint2 stored) -> Surface { return {as_type<float>(stored.x), metal::unpack_snorm10a2_to_float(stored.y)}; }

    auto stored() const -> uint2 { return uint2(as_type<uint>(distance), metal::pack_float_to_snorm10a2(normal)); }

    auto matching(const float slope, const metal_accumulation settings) const {
        const float3 axis = safe_normalize(normal.xyz);
        const bool turning = metal::any(axis != 0.0F) && settings.turn < M_PI_F;
        const float2 limits = metal::cos(metal::max(settings.turn, stored_turn) * float2(1.0F, 0.5F));
        const float closeness = 1.0F / metal::max(settings.separation * distance + slope, FLT_MIN);
        return [=, near = distance, covered = surface_depth(distance)](const Surface other) -> float {
            const float cosine = metal::dot(axis, other.normal.xyz) * metal::fast::rsqrt(metal::max(metal::length_squared(other.normal.xyz), FLT_MIN));
            const float facing = metal::select(1.0F, metal::smoothstep(limits.x, limits.y, cosine), turning);
            const float same = metal::min(facing, 1.0F - metal::smoothstep(0.5F, 1.0F, metal::abs(other.distance - near) * closeness));
            return metal::select(0.0F, metal::select(1.0F, same, covered), covered == surface_depth(other.distance));
        };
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

[[gnu::always_inline]] static inline auto accumulated(const metal_accumulation settings, const thread metal::array<float4, 9>& window, const History prior, const float blurred) -> History {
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
static inline auto recalled(const metal::texture2d<float> mean, const metal::texture2d<float> state, const float2 at, const Agreement agreement, const float confidence) -> History {
    struct Texel {
        float4 level;
        float3 state;
        float trust;

        auto weighed(const float share) const -> metal::float2x4 { return metal::float2x4(level, float4(state, 1.0F)) * (trust * share); }
    };

    struct Sum {
        float4 level;
        float4 low;
        float4 high;
        bool whole;
    };

    constexpr uint headings = 8U;
    constexpr uint rings = 3U;
    constexpr uint surrounding = 12U;
    constexpr float same = 0.5F;
    const float2 foot = at - 0.5F;
    const int2 first = int2(metal::floor(foot));
    const float2 phase = foot - float2(first);
    const uint2 extent = texture_extent(mean);
    const auto trust = [&](const uint2 texel) { return metal::all(texel < extent) ? confidence * agreement(texel) : 0.0F; };
    const auto taken = [&](const int2 place, const float share) {
        const uint2 texel = uint2(place);
        const float agreed = share > 0.0F ? trust(texel) : 0.0F;
        const auto held = [&] {
            const float4 level = mean.read(texel);
            const float3 stored = metal::is_null_texture(state) ? float3(float(HALF_MAX), 0.0F, 0.0F) : state.read(texel).xyz;
            return present(level) && present(stored) && stored.x > 0.0F ? Texel{level, stored, agreed * metal::min(stored.x, 1.0F)} : Texel{};
        };
        return agreed > 0.0F ? held() : Texel{};
    };
    const float4 shares((1.0F - phase.x) * (1.0F - phase.y), phase.x * (1.0F - phase.y), (1.0F - phase.x) * phase.y, phase.x * phase.y);
    const metal::array<Texel, 4> corners{{taken(first, shares.x), taken(first + int2(1, 0), shares.y), taken(first + int2(0, 1), shares.z), taken(first + 1, shares.w)}};
    const metal::float2x4 here = corners[0].weighed(shares.x) + corners[1].weighed(shares.y) + corners[2].weighed(shares.z) + corners[3].weighed(shares.w);
    const auto smooth = [&] { return History::from(here[0] / here[1].w, here[1].xyz / float3(1.0F, here[1].ww)); };
    const auto sharp = [&] {
        const float4 across = catmull_rom(phase.x);
        const float4 down = catmull_rom(phase.y);
        const auto joined = [&](const Sum held, const uint2 cell, const auto fetch) {
            const float share = across[int(cell.x)] * down[int(cell.y)];
            const auto added = [&] {
                const Texel texel = fetch(cell);
                return Sum{metal::fma(texel.level, float4(share), held.level), metal::min(held.low, texel.level), metal::max(held.high, texel.level), held.whole && texel.trust > same};
            };
            return share != 0.0F ? added() : held;
        };
        const auto inner = [&](const uint2 cell) { return corners[(cell.y - 1U) * 2U + cell.x - 1U]; };
        const auto outer = [&](const uint2 cell) {
            const uint2 texel = uint2(first + int2(cell) - 1);
            const float agreed = trust(texel);
            const float4 level = agreed > same ? mean.read(texel) : float4(NAN);
            return Texel{level, float3(0.0F), present(level) ? agreed : 0.0F};
        };
        const Sum middle =
            fold(Steps<4U>(), Sum{float4(0.0F), float4(INFINITY), float4(-INFINITY), true}, [&](const uint index, const Sum held) { return joined(held, uint2(index & 1U, index >> 1U) + 1U, inner); });
        const auto ring = [&](const uint index, const Sum held) {
            const uint tap = index + 2U * uint(index > 4U) + 2U * uint(index > 6U);
            return joined(held, uint2(tap % 4U, tap / 4U), outer);
        };
        const Sum sum = fold(Steps<surrounding>(), middle, ring, [](const Sum held) { return held.whole; });
        const History mixed = smooth();
        return History{sum.whole ? metal::clamp(sum.level, sum.low, sum.high) : mixed.mean, mixed.samples, mixed.drift, mixed.variance};
    };
    const auto beside = [&] {
        const metal::float2x4 around = fold(Steps<headings * rings>(), metal::float2x4(0.0F), [&](const uint tap, const metal::float2x4 held) {
            const int cell = int(tap % headings) + int(tap % headings >= headings / 2U);
            return held + taken(int2(metal::round(foot)) + (int2(cell % 3, cell / 3) - 1) * int(2U << (tap / headings)), 1.0F).weighed(1.0F);
        });
        return around[1].w > 0.0F ? History::from(around[0] / around[1].w, float3(1.0F, 0.0F, around[1].z / around[1].w)) : History{};
    };
    return here[1].w > 0.0F ? (metal::any(phase > 0.0F) ? sharp() : smooth()) : beside();
}

template <typename Agreement>
static inline auto accumulated(const metal_accumulation settings,
    const metal::texture2d<float, metal::access::read> current,
    const metal::texture2d<float> mean,
    const metal::texture2d<float> state,
    const uint2 id,
    const float2 at,
    const Agreement agreement,
    const float confidence = 1.0F) -> History {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const float4 center = current.read(id);
    const History prior = settings.half_life > 0.0F && confidence > 0.0F ? recalled(mean, state, at, agreement, confidence) : History{};
    const bool known = prior.samples > 0.0F;
    const auto level = [&](const auto... corner) { return (... + rec709_luma(mean.sample(linear, at + float2(corner & 1, corner >> 1) - 0.5F).rgb)) * 0.25F; };
    const auto joined = [&] { return accumulated(settings, clamped_window(current, int2(id), center), prior, known ? level(0, 1, 2, 3) : NAN); };
    return known || !present(center) ? joined() : History{center, 1.0F, 0.0F, 0.0F};
}

}
#endif
