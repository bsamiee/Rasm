#pragma once

#include "graphics/shading/parameter.h"
#ifdef __METAL_VERSION__
#include <metal_curves>

#include "graphics/shading/camera.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct reconstruction_accumulation {
    float interval MEANING("Seconds since the previous frame");
    float half_life MEANING("Seconds in which the weight of a frame halves, 0 to start anew");
    float response MEANING("Seconds in which the short memory halves that tells a change of light from noise");
    float clip MEANING("Deviations history may lie from its neighborhood, infinity for no limit");
    float certainty MEANING("Standard errors that count as a change of light, infinity to keep history through any");
    float separation MEANING("Share of its distance a point may stand off the plane of a surface and still belong to it");
    float turn MEANING("Radians a surface may turn and still be the same one");
    float exposure MEANING("Exposure of this frame over that of the previous one, 1 for light in scene units");
} reconstruction_accumulation;

static_assert(sizeof(reconstruction_accumulation) == 32U && alignof(reconstruction_accumulation) == 4U);

#ifdef __METAL_VERSION__
namespace shading {

// --- [SURFACE_AGREEMENT]

struct Surface {
    float distance;
    float4 normal;

    template <typename Distance>
    static auto lean(const Distance distance, const float here) -> float2 {
        const auto toward = [&](const int2 step) {
            const float next = here / distance(step);
            const float2 slopes(1.0F - next, next - here / distance(2 * step));
            const float bend = metal::abs(slopes.x - slopes.y);
            return float2(slopes.x * metal::saturate(1.0F - safe_div(bend, metal::abs(slopes.x) + metal::abs(slopes.y))), bend);
        };
        const auto along = [&](const int2 axis) {
            const float2 ahead = toward(axis);
            const float2 behind = toward(-axis);
            return ahead.x != 0.0F && (ahead.y <= behind.y || behind.x == 0.0F) ? ahead.x : -behind.x;
        };
        return float2(along(int2(1, 0)), along(int2(0, 1)));
    }

    static auto from(const uint2 stored) -> Surface { return {as_type<float>(stored.x), metal::unpack_snorm10a2_to_float(stored.y)}; }

    auto stored() const -> uint2 { return uint2(as_type<uint>(distance), metal::pack_float_to_snorm10a2(normal)); }

    auto matching(const float2 lean, const reconstruction_accumulation settings) const {
        constexpr float stored_turn = 2.0F / 511.0F;
        const float3 axis = safe_normalize(normal.xyz);
        const bool turning = metal::any(axis != 0.0F) && settings.turn < M_PI_F;
        const float2 limits = metal::cos(metal::max(settings.turn, stored_turn) * float2(1.0F, 0.5F));
        const float shifted = 0.5F * (metal::abs(lean.x) + metal::abs(lean.y));
        const float closeness = 1.0F / metal::max(settings.separation + shifted, FLT_MIN);
        return [=, nearness = 1.0F / distance, covered = is_surface(distance)](const Surface other, const float2 offset) -> float {
            const float cosine = metal::dot(axis, other.normal.xyz) * metal::fast::rsqrt(metal::max(metal::length_squared(other.normal.xyz), FLT_MIN));
            const float facing = metal::select(1.0F, metal::smoothstep(limits.x, limits.y, cosine), turning);
            const float apart = metal::abs(other.distance * nearness * (1.0F - metal::dot(lean, offset)) - 1.0F);
            const float same = metal::min(facing, 1.0F - metal::smoothstep(0.5F, 1.0F, apart * closeness));
            return metal::select(0.0F, metal::select(1.0F, same, covered), covered == is_surface(other.distance));
        };
    }
};

// --- [NEIGHBORHOODS]

template <uint Taps>
struct Neighborhood {
    metal::array<float4, Taps> levels;

    static auto offset(const uint tap) -> int3 { return int3(uint3(tap % 3U, tap / 3U % 3U, tap / 9U)) - int3(1, 1, int(Taps / 27U)); }

    template <typename Value>
    auto sum(const Value value) const {
        return fold(Steps<Taps>(), decltype(value(float4(0.0F), 0.0F))(0.0F), [&](const uint tap, const auto held) {
            const int3 tent = 2 - int3(metal::abs(offset(tap)));
            const float weight = float(tent.x * tent.y * tent.z);
            return present(levels[tap]) ? held + value(levels[tap], weight) * weight : held;
        });
    }
};

// --- [TEMPORAL_HISTORY]

struct History {
    float4 mean;
    float samples;
    float drift;
    float variance;

    static auto from(const float4 mean, const float3 state) -> History { return {mean, state.x, state.y, state.z * state.z}; }

    auto state() const -> float4 { return float4(samples, drift, metal::sqrt(variance), 0.0F); }

    auto exposed(const float exposure) const -> History { return {mean * float4(float3(exposure), 1.0F), samples, drift * exposure, variance * exposure * exposure}; }
};

struct Reprojected_history {
    History history{};
    History around{float4(NAN), 0.0F, 0.0F, 0.0F};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ACCUMULATION]

static inline auto history_decay(const float interval, const float half_life) -> float { return half_life > 0.0F ? metal::exp2(-interval / half_life) : 0.0F; }

static inline auto mean_square(const float3 color) -> float { return metal::length_squared(color) / 3.0F; }

template <uint Taps>
[[gnu::always_inline]] static inline auto accumulated(const reconstruction_accumulation settings, const thread Neighborhood<Taps>& window, const Reprojected_history before) -> History {
    const History prior = before.history.exposed(settings.exposure);
    const History around = before.around.exposed(settings.exposure);
    const float4 center = window.levels[Taps / 2U];
    const bool sampled = present(center);
    const metal::float2x4 sums = window.sum([](const float4 level, const float weight) { return metal::float2x4(level, float4(mean_square(level.rgb), 1.0F, weight, 0.0F)); });
    const float whole = metal::max(sums[1].y, 1.0F);
    const float4 mean = sums[0] / whole;
    const auto blended = [&] {
        const float rounding = metal::length_squared(mean) * (float(HALF_EPSILON) * float(HALF_EPSILON));
        const float lag = 1.0F - history_decay(settings.interval, settings.response);
        const float gain = metal::sqrt(lag * (2.0F - lag));
        const float3 shift = mean.rgb - around.mean.rgb;
        const float drift = metal::fma(1.0F - lag, prior.drift, gain * metal::dot(shift, float3(1.0F / 3.0F)));
        const float averaged = sums[1].z / (whole * whole);
        const float scatter = metal::max(sums[1].x / whole - mean_square(mean.rgb), prior.variance);
        const float alone = metal::max(metal::abs(drift), gain * metal::sqrt(mean_square(shift))) / metal::sqrt(metal::fma(scatter, averaged, rounding) + FLT_MIN);
        const float faint = 0x1p-12F * around.samples * around.samples * mean_square(mean.rgb);
        const float together = metal::abs(around.drift) / metal::sqrt(averaged * around.variance + faint + FLT_MIN);
        const float steady = 1.0F - metal::smoothstep(1.0F, 1.5F, metal::max(alone, together) / metal::max(settings.certainty, FLT_MIN));
        const float4 toward = sampled ? center - mean : float4(0.0F);
        const float4 anchor = metal::fma(toward, float4(metal::saturate(safe_div(metal::dot(prior.mean - mean, toward), metal::length_squared(toward)))), mean);
        const float4 offset = prior.mean - anchor;
        const float distance = metal::length(offset);
        const float4 direction = offset / metal::max(distance, FLT_MIN);
        const float departure = window.sum([&](const float4 level, const float) {
            const float along = metal::dot(level - mean, direction);
            return along * along;
        });
        const float spread = departure / whole + 3.0F * prior.variance + rounding;
        const float kept = metal::min(settings.clip * metal::sqrt(spread + FLT_MIN) / metal::max(distance, FLT_MIN), 1.0F);
        const float4 past = metal::fma(offset, float4(kept), anchor);
        const float held = prior.samples * steady * kept;
        const float fresh = sampled ? metal::max(1.0F / (held + 1.0F), 1.0F - history_decay(settings.interval, settings.half_life)) : 0.0F;
        const float4 change = sampled ? center - past : float4(0.0F);
        const float variance = (1.0F - fresh) * metal::fma(fresh, mean_square(change.rgb), prior.variance);
        return History{metal::fma(change, float4(fresh), past), sampled ? 1.0F / fresh : held, drift * steady, variance};
    };
    const bool gathered = settings.half_life > 0.0F && prior.samples > 0.0F && present(around.mean.rgb);
    return !gathered ? History{sampled ? center : mean, float(sampled), 0.0F, 0.0F} : sums[1].y > 0.0F ? blended() : prior;
}

// --- [HISTORY_REPROJECTION]

template <typename Agreement>
[[gnu::always_inline]] static inline auto reproject_history(
    const metal::texture2d<float> mean, const metal::texture2d<float> state, const float2 at, const Agreement agreement, const float confidence, const bool sparse) -> Reprojected_history {
    struct History_taps {
        metal::float4x4 sums = metal::float4x4(0.0F);
        float4 low = float4(INFINITY);
        float4 high = float4(-INFINITY);
        bool complete = true;
    };

    const float2 foot = at - 0.5F;
    const int2 first = int2(metal::floor(foot));
    const float2 phase = foot - float2(first);
    const uint2 extent = texture_extent(mean);
    const auto statistics = [&](const uint2 texel) {
        const float3 stored = metal::all(texel < extent) ? read_or(state, texel, float4(float(HALF_MAX), 0.0F, 0.0F, 0.0F)).xyz : float3(0.0F);
        return present(stored) ? stored : float3(0.0F);
    };
    const auto joined = [&](const History_taps held, const uint2 texel, const float central, const float broad, const float cubic) __attribute__((always_inline)) {
        const float trust = metal::all(texel < extent) && (broad > 0.0F || cubic != 0.0F) ? confidence * agreement(texel) : 0.0F;
        const float4 stored = trust > 0.0F ? mean.read(texel) : float4(NAN);
        const float agreed = present(stored) ? trust : 0.0F;
        const float4 level = agreed > 0.0F ? stored : float4(0.0F);
        const float3 known = agreed * central > 0.0F ? statistics(texel) : float3(1.0F, 0.0F, 0.0F);
        const float samples = metal::saturate(known.x);
        const float share = agreed * central * samples;
        return History_taps{
            held.sums + metal::float4x4(share * level, share * float4(known, 1.0F), cubic * level, (agreed * broad * samples) * float4(level.rgb, 1.0F)),
            cubic != 0.0F ? metal::min(held.low, level) : held.low,
            cubic != 0.0F ? metal::max(held.high, level) : held.high,
            held.complete && (cubic == 0.0F || (agreed > 0.5F && samples > 0.0F))
        };
    };

    // --- [FOOTPRINT]

    const auto spline = [unit = metal::float4x4(1.0F)](const float share) { return metal::catmull_rom(share, unit[0], unit[1], unit[2], unit[3]); };
    const float4 across = spline(phase.x);
    const float4 down = spline(phase.y);
    const auto tent = [](const float2 offset) { return metal::max(1.0F - metal::abs(offset), 0.0F); };
    const History_taps footprint = fold(Steps<16U>(), History_taps{}, [&](const uint tap, const History_taps held) {
        const int2 cell(int(tap & 3U), int(tap >> 2U));
        const float2 apart = float2(cell - 1) - phase;
        const float2 central = tent(apart);
        const float2 broad = 0.5F * (tent(apart - 0.5F) + tent(apart + 0.5F));
        return joined(held, as_type<uint2>(first + cell - 1), central.x * central.y, broad.x * broad.y, held.complete ? across[cell.x] * down[cell.y] : 0.0F);
    });
    const bool found = footprint.sums[1].w > 0.0F;

    // --- [SURROUNDINGS]

    const int2 nearest = int2(metal::round(foot));
    const auto ring = [&](const uint tap, const int reach) { return as_type<uint2>(nearest + Neighborhood<9U>::offset(tap + (tap >> 2U)).xy * reach); };
    const auto widened = [&](const uint round, const History_taps wider) {
        return fold(Steps<8U>(), wider, [&](const uint tap, const History_taps held) { return joined(held, ring(tap, 2 << round), 1.0F, 1.0F, 0.0F); });
    };
    const History_taps taps = found || !sparse ? footprint : fold(Steps<3U>(), History_taps{}, widened, [](const History_taps held) { return held.sums[1].w == 0.0F; });
    const auto gathered = [&] {
        const metal::float4x4 sums = taps.sums;
        const float4 level = found && taps.complete ? metal::clamp(sums[2], taps.low, taps.high) : sums[0] / sums[1].w;
        const History own = History::from(level, float3(found ? sums[1].x : 1.0F, sums[1].yz / sums[1].w));
        const History start{float4(sums[3].rgb / sums[3].w, 1.0F), 1.0F, own.drift, own.variance};
        const History around = fold(Steps<16U>(), start, [&](const uint tap, const History held) {
            const History other = History::from(held.mean, statistics(ring(tap & 7U, 3 << (tap >> 3U))));
            return other.samples > 0.0F ? History{held.mean, held.samples + 1.0F, held.drift + other.drift, held.variance + other.variance} : held;
        });
        return Reprojected_history{own, around};
    };
    return taps.sums[1].w > 0.0F ? gathered() : Reprojected_history{};
}

template <typename Window, typename Agreement>
static inline auto accumulated(const reconstruction_accumulation settings,
    const float4 center,
    const Window window,
    const metal::texture2d<float> mean,
    const metal::texture2d<float> state,
    const float2 at,
    const Agreement agreement,
    const float confidence) -> History {
    const bool sampled = present(center);
    const bool reached = settings.half_life > 0.0F && confidence > 0.0F && !metal::is_null_texture(mean) && inside_extent(at, texture_extent(mean));
    const Reprojected_history prior = reached ? reproject_history(mean, state, at, agreement, metal::saturate(confidence), !sampled) : Reprojected_history{};
    return prior.history.samples > 0.0F || !sampled ? accumulated(settings, window(), prior) : History{center, 1.0F, 0.0F, 0.0F};
}

template <typename Agreement>
static inline auto accumulated(const reconstruction_accumulation settings,
    const metal::texture2d<float, metal::access::read> current,
    const metal::texture2d<float> mean,
    const metal::texture2d<float> state,
    const uint2 id,
    const float2 at,
    const Agreement agreement,
    const float confidence = 1.0F) -> History {
    const float4 center = current.read(id);
    return accumulated(settings, center, [&] { return Neighborhood<9U>{clamped_window(current, int2(id), center)}; }, mean, state, at, agreement, confidence);
}

}
#endif
