#pragma once

#include "graphics/shading/parameter.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/camera.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace shading {

constexpr constant float stored_turn = 2.0F / 511.0F;
constexpr constant float color_channels = 3.0F;
constexpr constant metal::array<int2, 8> ring_directions{{int2(-1, -1), int2(0, -1), int2(1, -1), int2(-1, 0), int2(1, 0), int2(-1, 1), int2(0, 1), int2(1, 1)}};

}
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_accumulation {
    float interval MEANING("Seconds since the previous frame");
    float half_life MEANING("Seconds in which the weight of a frame halves, 0 to start anew");
    float response MEANING("Seconds in which the short memory halves that tells a change of light from noise");
    float clip MEANING("Deviations history may lie from its neighborhood, infinity for no limit");
    float certainty MEANING("Standard errors that count as a change of light, infinity to keep history through any");
    float separation MEANING("Share of its distance a point may stand off the plane of a surface and still belong to it");
    float turn MEANING("Radians a surface may turn and still be the same one");
    float exposure MEANING("Exposure of this frame over that of the previous one, 1 for light in scene units");
} metal_accumulation;

static_assert(sizeof(metal_accumulation) == 32U && alignof(metal_accumulation) == 4U);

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

    auto matching(const float2 lean, const metal_accumulation settings) const {
        const float3 axis = safe_normalize(normal.xyz);
        const bool turning = metal::any(axis != 0.0F) && settings.turn < M_PI_F;
        const float2 limits = metal::cos(metal::max(settings.turn, stored_turn) * float2(1.0F, 0.5F));
        const float shifted = 0.5F * (metal::abs(lean.x) + metal::abs(lean.y));
        const float closeness = 1.0F / metal::max(settings.separation + shifted, FLT_MIN);
        return [=, nearness = 1.0F / distance, covered = surface_depth(distance)](const Surface other, const float2 offset) -> float {
            const float cosine = metal::dot(axis, other.normal.xyz) * metal::fast::rsqrt(metal::max(metal::length_squared(other.normal.xyz), FLT_MIN));
            const float facing = metal::select(1.0F, metal::smoothstep(limits.x, limits.y, cosine), turning);
            const float apart = metal::abs(other.distance * nearness * (1.0F - metal::dot(lean, offset)) - 1.0F);
            const float same = metal::min(facing, 1.0F - metal::smoothstep(0.5F, 1.0F, apart * closeness));
            return metal::select(0.0F, metal::select(1.0F, same, covered), covered == surface_depth(other.distance));
        };
    }
};

// --- [NEIGHBORHOODS]

template <uint Taps>
struct Neighborhood {
    metal::array<float4, Taps> levels;

    static auto offset(const uint tap) -> int3 { return int3(uint3(tap % 3U, tap / 3U % 3U, tap / 9U)) - int3(1, 1, int(Taps / 27U)); }

    auto center() const -> float4 { return levels[Taps / 2U]; }

    auto share(const uint tap) const -> float {
        const int3 tent = 2 - int3(metal::abs(offset(tap)));
        return present(levels[tap]) ? float(tent.x * tent.y * tent.z) : 0.0F;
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
    float3 surroundings = float3(NAN);
    float drift = 0.0F;
    float variance = 0.0F;
    float neighbors = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ACCUMULATION]

static inline auto history_decay(const float interval, const float half_life) -> float { return half_life > 0.0F ? metal::exp2(-interval / half_life) : 0.0F; }

static inline auto mean_square(const float3 color) -> float { return metal::length_squared(color) / color_channels; }

template <uint Taps>
[[gnu::always_inline]] static inline auto accumulated(const metal_accumulation settings, const thread Neighborhood<Taps>& window, const Reprojected_history before) -> History {
    const History prior = before.history.exposed(settings.exposure);
    const float3 reference = before.surroundings * settings.exposure;
    const float4 center = window.center();
    const metal::float2x4 sums = fold(Steps<Taps>(), metal::float2x4(0.0F), [&](const uint tap, const metal::float2x4 held) {
        const float weight = window.share(tap);
        const float4 level = weight > 0.0F ? window.levels[tap] : float4(0.0F);
        return held + metal::float2x4(level, float4(mean_square(level.rgb), 1.0F, weight, 0.0F)) * weight;
    });
    const float whole = metal::max(sums[1].y, 1.0F);
    const float4 mean = sums[0] / whole;
    const bool sampled = present(center);
    const auto blended = [&] {
        const float rounding = metal::length_squared(mean) * (float(HALF_EPSILON) * float(HALF_EPSILON));
        const float lag = 1.0F - history_decay(settings.interval, settings.response);
        const float gain = metal::sqrt(lag * (2.0F - lag));
        const float3 shift = mean.rgb - reference;
        const float drift = metal::fma(1.0F - lag, prior.drift, gain * metal::dot(shift, float3(1.0F / color_channels)));
        const float averaged = sums[1].z / (whole * whole);
        const float scatter = metal::max(sums[1].x / whole - mean_square(mean.rgb), prior.variance);
        const float alone = metal::max(metal::abs(drift), gain * metal::sqrt(mean_square(shift))) / metal::sqrt(metal::fma(scatter, averaged, rounding) + FLT_MIN);
        const float faint = 0x1p-12F * before.neighbors * before.neighbors * mean_square(mean.rgb);
        const float together = metal::abs(before.drift) * settings.exposure / metal::sqrt(averaged * before.variance * settings.exposure * settings.exposure + faint + FLT_MIN);
        const float steady = 1.0F - metal::smoothstep(1.0F, 1.5F, metal::max(alone, together) / metal::max(settings.certainty, FLT_MIN));
        const float4 toward = sampled ? center - mean : float4(0.0F);
        const float4 anchor = metal::fma(toward, float4(metal::saturate(safe_div(metal::dot(prior.mean - mean, toward), metal::length_squared(toward)))), mean);
        const float4 offset = prior.mean - anchor;
        const float distance = metal::length(offset);
        const float4 direction = offset / metal::max(distance, FLT_MIN);
        const float departure = fold(Steps<Taps>(), 0.0F, [&](const uint tap, const float held) {
            const float weight = window.share(tap);
            const float along = weight > 0.0F ? metal::dot(window.levels[tap] - mean, direction) : 0.0F;
            return held + weight * along * along;
        });
        const float spread = departure / whole + color_channels * prior.variance + rounding;
        const float kept = metal::min(settings.clip * metal::sqrt(spread + FLT_MIN) / metal::max(distance, FLT_MIN), 1.0F);
        const float4 past = metal::fma(offset, float4(kept), anchor);
        const float held = prior.samples * steady * kept;
        const float fresh = sampled ? metal::max(1.0F / (held + 1.0F), 1.0F - history_decay(settings.interval, settings.half_life)) : 0.0F;
        const float4 change = sampled ? center - past : float4(0.0F);
        const float variance = (1.0F - fresh) * metal::fma(fresh, mean_square(change.rgb), prior.variance);
        return History{metal::fma(change, float4(fresh), past), sampled ? 1.0F / fresh : held, drift * steady, variance};
    };
    return settings.half_life > 0.0F && prior.samples > 0.0F && present(reference) ? sums[1].y > 0.0F ? blended() : prior : History{sampled ? center : mean, float(sampled), 0.0F, 0.0F};
}

// --- [HISTORY_REPROJECTION]

static inline auto catmull_rom(const float t) -> float4 {
    return float4(t * (t * (1.0F - 0.5F * t) - 0.5F), 1.0F + t * t * (1.5F * t - 2.5F), t * (0.5F + t * (2.0F - 1.5F * t)), t * t * (0.5F * t - 0.5F));
}

template <typename Agreement>
static inline auto reproject_history(const metal::texture2d<float> mean, const metal::texture2d<float> state, const float2 at, const Agreement agreement, const float confidence, const bool sparse)
    -> Reprojected_history {
    struct History_taps {
        float4 level = float4(0.0F);
        float4 state = float4(0.0F);
        float4 bicubic = float4(0.0F);
        float4 low = float4(INFINITY);
        float4 high = float4(-INFINITY);
        float4 surroundings = float4(0.0F);
        bool complete = true;
    };

    constexpr float cubic_agreement_threshold = 0.5F;
    const float2 foot = at - 0.5F;
    const int2 first = int2(metal::floor(foot));
    const float2 phase = foot - float2(first);
    const uint2 extent = texture_extent(mean);
    const auto trust = [&](const uint2 texel) { return metal::all(texel < extent) ? confidence * agreement(texel) : 0.0F; };
    const auto statistics = [&](const uint2 texel) { return metal::is_null_texture(state) ? float3(float(HALF_MAX), 0.0F, 0.0F) : state.read(texel).xyz; };
    const float4 across = catmull_rom(phase.x);
    const float4 down = catmull_rom(phase.y);
    const auto tent = [](const float2 offset) { return metal::max(1.0F - metal::abs(offset), 0.0F); };
    const History_taps sum = fold(Steps<16U>(), History_taps{}, [&](const uint index, const History_taps held) {
        const uint2 cell(index & 3U, index >> 2U);
        const int2 offset = int2(cell) - 1;
        const float2 distance = float2(offset) - phase;
        const float2 center_weight = tent(distance);
        const float2 filtered = 0.5F * (tent(distance - 0.5F) + tent(distance + 0.5F));
        const float central = center_weight.x * center_weight.y;
        const float broad = filtered.x * filtered.y;
        const float cubic = held.complete ? across[cell.x] * down[cell.y] : 0.0F;
        const uint2 texel = as_type<uint2>(first + offset);
        const float agreed = broad > 0.0F || cubic != 0.0F ? trust(texel) : 0.0F;
        const float4 level = agreed > 0.0F ? mean.read(texel) : float4(NAN);
        const bool available = present(level);
        const auto included = [&] {
            const float3 stored = central > 0.0F ? statistics(texel) : float3(0.0F);
            const float samples = present(stored) ? metal::clamp(stored.x, 0.0F, 1.0F) : 0.0F;
            const float share = agreed * central * samples;
            const bool complete = held.complete && (cubic == 0.0F || (agreed > cubic_agreement_threshold && (central == 0.0F || samples > 0.0F)));
            return History_taps{
                held.level + share * level,
                share > 0.0F ? held.state + share * float4(stored, 1.0F) : held.state,
                held.bicubic + cubic * level,
                cubic != 0.0F ? metal::min(held.low, level) : held.low,
                cubic != 0.0F ? metal::max(held.high, level) : held.high,
                held.surroundings + (agreed * broad) * float4(level.rgb, 1.0F),
                complete
            };
        };
        return available ? included() : with<&History_taps::complete>(held, held.complete && cubic == 0.0F);
    });
    const int2 nearest = int2(metal::round(foot));
    const auto gathered_drift = [&] {
        constexpr uint rings = 2U;
        return fold(Steps<8U * rings>(), float3(0.0F), [&](const uint tap, const float3 held) {
            const uint2 texel = as_type<uint2>(nearest + ring_directions[tap & 7U] * int(3U * (1U + (tap >> 3U))));
            const float3 stored = metal::all(texel < extent) ? state.read(texel).xyz : float3(0.0F);
            return stored.x > 0.0F && present(stored) ? held + float3(stored.y, stored.z * stored.z, 1.0F) : held;
        });
    };
    const auto interpolate = [&] {
        const float4 level = sum.complete ? metal::clamp(sum.bicubic, sum.low, sum.high) : sum.level / sum.state.w;
        const History own = History::from(level, sum.state.xyz / float3(1.0F, sum.state.ww));
        const float3 around = metal::is_null_texture(state) ? float3(0.0F) : gathered_drift() + float3(own.drift, own.variance, 1.0F);
        return Reprojected_history{own, sum.surroundings.rgb / sum.surroundings.w, around.x, around.y, around.z};
    };
    const auto sample_neighbor_rings = [&] {
        const metal::float2x4 around = fold(
            Steps<3U>(),
            metal::float2x4(0.0F),
            [&](const uint ring, const metal::float2x4) {
                return fold(Steps<8U>(), metal::float2x4(0.0F), [&](const uint tap, const metal::float2x4 held) {
                    const uint2 texel = as_type<uint2>(nearest + ring_directions[tap] * int(2U << ring));
                    const float agreed = trust(texel);
                    const auto joined = [&] {
                        const float4 level = mean.read(texel);
                        const float3 stored = statistics(texel);
                        const float share = agreed * metal::saturate(stored.x);
                        return present(level) && present(stored) && share > 0.0F ? held + metal::float2x4(level, float4(stored, 1.0F)) * share : held;
                    };
                    return agreed > 0.0F ? joined() : held;
                });
            },
            [](const metal::float2x4 held) { return held[1].w == 0.0F; });
        const auto filled = [&] {
            const float4 level = around[0] / around[1].w;
            return Reprojected_history{History::from(level, float3(1.0F, 0.0F, around[1].z / around[1].w)), level.rgb};
        };
        return around[1].w > 0.0F ? filled() : Reprojected_history{};
    };
    return sum.state.w > 0.0F ? interpolate() : sparse ? sample_neighbor_rings() : Reprojected_history{};
}

template <typename Window, typename Agreement>
static inline auto accumulated(const metal_accumulation settings,
    const float4 center,
    const Window window,
    const metal::texture2d<float> mean,
    const metal::texture2d<float> state,
    const float2 at,
    const Agreement agreement,
    const float confidence) -> History {
    const bool sampled = present(center);
    const auto previous = [&] {
        const bool inside = metal::all(at >= 0.0F && at < float2(texture_extent(mean)));
        return inside ? reproject_history(mean, state, at, agreement, metal::saturate(confidence), !sampled) : Reprojected_history{};
    };
    const Reprojected_history prior = settings.half_life > 0.0F && confidence > 0.0F && !metal::is_null_texture(mean) ? previous() : Reprojected_history{};
    return prior.history.samples > 0.0F || !sampled ? accumulated(settings, window(), prior) : History{center, 1.0F, 0.0F, 0.0F};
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
    const float4 center = current.read(id);
    return accumulated(settings, center, [&] { return Neighborhood<9U>{clamped_window(current, int2(id), center)}; }, mean, state, at, agreement, confidence);
}

}
#endif
