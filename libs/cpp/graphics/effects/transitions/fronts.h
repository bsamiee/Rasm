#pragma once

#ifdef __METAL_VERSION__

#include "exposure.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "scene.h"
#include "wipe.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Front_state {
    float changed;
    float singed;
    float light;
    float bevel;

    static auto at(const effect_transition_front& front, const float4 times, const float footprint, const float2 ease) -> Front_state {
        const auto mean = [](const float4 taps) { return metal::dot(taps, float4(1.0F / 4.0F)); };
        const bool4 early = times < 0.0F;
        const float4 rise = ramp(-times, front.ahead);
        const float4 near = 1.0F - metal::select(ramp(times - front.duration, front.behind), rise, early);
        const float width = metal::max(front.duration, footprint);
        const float changed = mean(metal::saturate(eased(ramp(times + 0.5F * (width - front.duration), width), ease)));
        return {changed, mean(metal::select(float4(1.0F), near * near, early)), mean(near * near), mean(metal::select(float4(0.0F), 1.0F - rise, early))};
    }

    auto marked(const effect_transition_front& front, const float amount, const float grained, const float4 color) const -> float4 {
        const float3 stained = color.rgb * metal::mix(float3(1.0F), front.stain.rgb, front.stain.a * amount) * (1.0F - light * front.emission.a);
        return float4(stained + front.emission.rgb * (light * color.a * metal::mix(1.0F, 2.0F * grained * grained, front.breakup)), color.a);
    }
};

struct Fronts {
    float4 arrivals = float4(0.0F);
    float4 grained = float4(1.0F);
    float2 slope = float2(0.0F);
    float2 travel = float2(0.0F);
    float footprint = 0.0F;
    float start = 0.0F;
    float whole = 0.0F;
    float hold = 0.0F;
    float speed = 0.0F;

    auto times(const float progress) const -> float4 { return progress * metal::max(whole, 1.0F) - arrivals * hold - start; }

    auto heading() const -> float2 { return safe_normalize(slope); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FLOWS]

static inline auto clearance(const float2 uv, const float2 reach) -> float {
    const float2 inset = safe_div(metal::min(uv, 1.0F - uv), metal::abs(reach), float2(1.0F));
    return metal::saturate(metal::min(inset.x, inset.y));
}

template <typename Pictures>
static inline auto travel_of(const effect_transition_flow& flow, const uint seed, const Transition_location at, const float2 heading, const Pictures& pictures) -> float2 {
    const auto streaked = [&] {
        const float2 along = metal::normalize(flow.drift);
        const float streak = flow.streak > 0.0F ? metal::floor(metal::dot(at.point(), float2(-along.y, along.x)) / flow.streak) : 0.0F;
        return flow.drift * metal::mix(1.0F, unit_draws(int4(int(streak), 0, 0, 0), branch(seed, 4U)).x, flow.unevenness);
    };
    const auto stirred = [&] {
        const float2 place = at.point() / metal::max(flow.eddy, at.step().y);
        return metal::clamp(float2(perlin_noise(place, branch(seed, 5U)), perlin_noise(place, branch(seed, 6U))), -1.0F, 1.0F);
    };
    const auto graded = [&] {
        const auto level = [&](const float2 offset) {
            const float2 place = at.uv + at.shares(offset);
            return luminance(0.5F * (pictures.first(place) + pictures.second(place)));
        };
        return metal::clamp(central_difference(level, float2(0.0F), flow.gradient_width), -1.0F, 1.0F);
    };
    const auto carried = [&] {
        const float3 moved = pictures.motion(at.uv);
        return flow.carried * moved.z * moved.xy * at.meters();
    };
    const float2 swayed = rotation(flow.angle)
                          * ((flow.turbulence > 0.0F ? flow.turbulence * stirred() : float2(0.0F)) + (flow.gradient > 0.0F ? flow.gradient * graded() : float2(0.0F))
                              + (flow.carried != 0.0F ? carried() : float2(0.0F)));
    return (metal::any(flow.drift != 0.0F) ? streaked() : float2(0.0F)) - flow.advance * heading + swayed * clearance(at.uv, at.shares(swayed));
}

static inline auto flowed(const effect_transition_flow& flow, const Transition_location at, const float2 travel, const float time) -> float2 {
    const auto swirled = [&] {
        const float2 arm = at.from(flow.center);
        const float share = metal::saturate(1.0F - safe_div(metal::length(arm), flow.radius, 1.0F));
        return flow.center + at.shares(rotation(time * flow.turn * metal::powr(share, flow.falloff)) * arm);
    };
    return (flow.turn != 0.0F ? swirled() : at.uv) + at.shares(travel * time);
}

// --- [ARRIVAL]

template <typename Pictures>
static inline auto fronts_at(const effect_transition_scene& scene, const Transition_location at, const Pictures& pictures) -> Fronts {
    struct Span {
        float lag;
        float start;
        float end;
    };

    constexpr metal::array<float2, 4> taps{{float2(-0.125F, -0.375F), float2(0.375F, -0.125F), float2(-0.375F, 0.125F), float2(0.125F, 0.375F)}};
    constexpr float tap_moment = 0.3125F;
    constexpr float gaps_over_kept = 3.0F / 2.0F;
    constexpr uint first_grain = 7U;
    const Steps<effect_transition_limit_fronts> count(scene.front_count);
    const uint seed = scene.frame.seed;
    const Span span = fold(count, Span{0.0F, 0.0F, 0.0F}, [&](const uint index, const Span held) {
        const effect_transition_front& front = scene.fronts[index];
        const float lag = held.lag + front.lag;
        return Span{lag, metal::max(held.start, front.ahead - lag), metal::max(held.end, lag + front.duration + front.behind)};
    });
    const float whole = span.start + span.end;
    const float hold = metal::max(1.0F - whole, 0.0F);
    const auto drawn = [&] {
        const auto field = Wipe_field<Pictures>::of(scene.wipe, seed, at, pictures);
        return fold(Steps<4U>(), float4(0.0F), [&](const uint tap, const float4 held) { return metal::select(held, float4(field(at.beside(taps[tap]))), uint4(0U, 1U, 2U, 3U) == tap); });
    };
    const float4 arrivals = hold > 0.0F ? drawn() : float4(0.0F);
    const float4 low = metal::min(arrivals, arrivals.yxwz);
    const float4 high = metal::max(arrivals, arrivals.yxwz);
    const float2 inner(metal::max(low.x, low.z), metal::min(high.x, high.z));
    const float2 middle(metal::min(inner.x, inner.y), metal::max(inner.x, inner.y));
    const float3 gaps(middle.x - metal::min(low.x, low.z), middle.y - middle.x, metal::max(high.x, high.z) - middle.y);
    const float2 slope = (arrivals.x * taps[0] + arrivals.y * taps[1] + arrivals.z * taps[2] + arrivals.w * taps[3]) / tap_moment;
    const float4 grained = fold(count, float4(1.0F), [&](const uint index, const float4 held) {
        const effect_transition_front& front = scene.fronts[index];
        const auto noise = [&] { return Even_noise{.frequency = 1.0F / metal::max(front.grain, at.step().y), .smoothness = 0.0F, .step = at.step().y}(at.point(), branch(seed, first_grain + index)); };
        return front.breakup > 0.0F ? metal::select(held, float4(noise()), uint4(0U, 1U, 2U, 3U) == index) : held;
    });
    return {
        .arrivals = arrivals,
        .grained = grained,
        .slope = slope,
        .travel = travel_of(scene.flow, seed, at, safe_normalize(slope), pictures),
        .footprint = gaps_over_kept * hold * (gaps.x + gaps.y + gaps.z - metal::max3(gaps.x, gaps.y, gaps.z)),
        .start = span.start,
        .whole = whole,
        .hold = hold,
        .speed = hold * metal::length(slope) / at.step().y
    };
}

#endif
