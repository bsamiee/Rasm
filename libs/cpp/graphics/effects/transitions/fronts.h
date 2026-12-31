#pragma once

#ifdef __cplusplus
#include "scene.h"
#endif

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#include "exposure.h"
#include "wipe.h"
#endif

#ifdef __cplusplus

// --- [TYPES] ---------------------------------------------------------------------------

struct Front_span {
    float lag = 0.0F;
    float start = 0.0F;
    float end = 0.0F;

    auto including(const effect_transition_front& front) const -> Front_span {
        const float after = lag + front.lag;
        const float first = front.ahead - after;
        const float last = after + front.duration + front.behind;
        return {after, start > first ? start : first, end > last ? end : last};
    }

    auto crossing() const -> float { return start + end < 1.0F ? 1.0F - (start + end) : 0.0F; }
};

#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FRONTS]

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

    auto stained(const effect_transition_front& front, const float amount) const -> float3 {
        return metal::mix(float3(1.0F), front.stain.rgb, front.stain.a * amount) * (1.0F - light * front.emission.a);
    }

    auto marked(const effect_transition_front& front, const float amount, const float grained, const float4 color, const float coverage, const float clear = 0.0F) const -> float4 {
        const float4 glow = front.emission * (light * coverage);
        return float4(color.rgb * stained(front, amount) + glow.rgb * metal::mix(1.0F, 2.0F * grained * grained, front.breakup), color.a + glow.a * clear);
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

struct Carriage {
    metal::float2x2 moved MEANING("Shares of the frame from a place to where the first and the second picture hold what stands there") = metal::float2x2(0.0F);
    float2 trusted MEANING("Weight of each where the motion follows one of them alone") = float2(1.0F);
};

// --- [SHEETS]

struct Sheet_view {
    float3 normal = float3(0.0F, 0.0F, 1.0F);
    metal::float2x3 ways MEANING("Where the picture's right and down run on the sheet") = metal::float2x3(float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F));
    float3 toward = float3(0.0F, 0.0F, 1.0F);
    float4 coat MEANING("What lies over its print wherever it has one, premultiplied") = float4(0.0F);
    bool reverse = false;
    float opacity = 1.0F;
    float sun = 1.0F;
    float sky = 1.0F;
    float shade = 0.0F;

    static auto ways_along(const float2 heading, const float3 along) -> metal::float2x3 {
        const float3 across(-heading.y, heading.x, 0.0F);
        return metal::float2x3(heading.x * along - heading.y * across, heading.y * along + heading.x * across);
    }
};

struct Sheet_layer {
    float4 color = float4(0.0F);
    float4 passing MEANING("Share of the light from behind it lets through") = float4(1.0F);
    float2 beyond MEANING("Shares of the frame by which what lies behind has moved") = float2(0.0F);
    float left MEANING("Share of the sheet that still stands to cast a shadow") = 1.0F;

    auto open() const -> bool { return metal::any(passing > 0.0F); }

    auto over(const float4 behind) const -> float4 { return color + passing * behind; }

    template <typename Behind>
    [[gnu::always_inline]] auto before(const Behind behind) const -> float4 {
        return open() ? over(behind()) : color;
    }

    auto over(const Sheet_layer behind) const -> Sheet_layer { return {over(behind.color), passing * behind.passing, beyond + behind.beyond, left * behind.left}; }
};

template <typename Pictures>
struct Front_passage {
    struct Held {
        float lag;
        float bend;
        float4 color;
    };

    const effect_transition_scene& scene;
    const Pictures& pictures;
    Fronts fronts;
    Transition_location at;
    uint last;
    float lag;
    float bend;
    Front_state opening;
    Carriage way;

    static auto passed(const effect_transition_scene& scene, const Transition_location at, const Fronts& fronts, const uint count, const float4 color) -> Held {
        return fold(Steps<effect_transition_limit_fronts>(count), Held{0.0F, 0.0F, color}, [&](const uint index, const Held held) {
            const effect_transition_front& front = scene.fronts[index];
            const float delay = held.lag + front.lag;
            const Front_state now = Front_state::at(front, fronts.times(at.progress) - delay, fronts.footprint, float2(scene.timing.ease));
            return Held{delay, held.bend + now.light * front.refraction, now.marked(front, metal::max(now.singed, now.changed), fronts.grained[index], held.color, held.color.a)};
        });
    }

    [[gnu::always_inline]] static auto of(const effect_transition_scene& scene, const Transition_location at, const float2 uv, const metal::float2x2 steps, const Pictures& pictures) -> Front_passage;

    auto moved(const float2 uv, const bool incoming, const float shift) const -> float2;

    template <typename Picture>
    auto refracted(const Picture picture, const float2 uv, const metal::float2x2 steps, const bool incoming, const float shift) const -> float4 {
        const float4 color = picture(moved(uv, incoming, shift), steps);
        return shift != 0.0F ? color * metal::min(1.0F, safe_div(picture(moved(uv, incoming, 0.0F), steps).a, color.a)) : color;
    }

    auto first(const float2 uv, const metal::float2x2 steps, const bool reverse = false) const -> float4 {
        const float4 seen = refracted(pictures.first, uv, steps, false, bend);
        return passed(scene, at, fronts, last, reverse ? backed(seen, scene.stock.back) : seen).color;
    }

    auto second(const float2 uv, const metal::float2x2 steps) const -> float4 {
        return dimmed(refracted(pictures.second, uv, steps, true, opening.light * scene.fronts[last].refraction), rim_shade());
    }

    auto marked(const float4 color, const float coverage, const float clear) const -> float4 { return opening.marked(scene.fronts[last], opening.light, fronts.grained[last], color, coverage, clear); }

    // --- [RELIEF]

    auto raised() const -> bool { return scene.front_count > 0U && scene.fronts[last].relief > 0.0F && opening.bevel > 0.0F; }

    auto normal(const Sheet_view seen) const -> float3 {
        const auto tilted = [&] {
            const float fall = opening.bevel;
            const float slope = scene.fronts[last].relief * fronts.speed / scene.fronts[last].ahead;
            return metal::normalize(seen.normal * (metal::sqrt(metal::saturate(1.0F - fall * fall)) + FLT_EPSILON) - seen.ways * (fronts.heading() * (slope * fall)));
        };
        return raised() ? tilted() : seen.normal;
    }

    auto rim_shade() const -> float {
        const effect_transition_light& light = scene.light;
        const float relief = scene.fronts[last].relief;
        const auto cast = [&] {
            const float beyond = safe_div(metal::dot(fronts.times(at.progress) - lag, float4(1.0F / 4.0F)), fronts.speed, INFINITY);
            const float reach = relief * metal::max(metal::dot(light.direction.xy, fronts.heading()) / light.direction.z, 0.0F);
            return light.shadow * metal::saturate(0.5F + (reach - beyond) / (relief * (light.direction.w + light.ambient) + at.step().y));
        };
        return scene.front_count > 0U && relief > 0.0F ? cast() : 0.0F;
    }

    // --- [LAYER]

    auto layer(const float2 uv, const metal::float2x2 steps, const Sheet_view& seen) const -> Sheet_layer {
        const effect_transition_front& front = scene.fronts[last];
        const float open = opening.changed;
        const float opacity = seen.opacity * (1.0F - faded(scene.camera.dissolve.leaving, at.progress, 0.0F));
        const float4 bare = first(uv, steps, seen.reverse);
        const float4 print = bare.a * seen.coat + (1.0F - seen.coat.a) * bare;
        const float4 body = dimmed(lit(scene, print, normal(seen), seen.toward, seen.sun, seen.sky), seen.shade);
        const float4 opened = open * float4(opening.stained(front, opening.light) * (1.0F - rim_shade()), 1.0F - opening.light * front.emission.a);
        return {
            .color = opacity * marked(body * (1.0F - open), print.a, open),
            .passing = 1.0F - opacity * (1.0F - opened - (1.0F - print.a) * (1.0F - open)),
            .beyond = moved(uv, true, opening.light * front.refraction) - uv,
            .left = 1.0F - opacity * open
        };
    }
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
    const float2 swayed = rotation(flow.angle) * ((flow.turbulence > 0.0F ? flow.turbulence * stirred() : float2(0.0F)) + (flow.gradient > 0.0F ? flow.gradient * graded() : float2(0.0F)));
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

template <typename Pictures>
static inline auto carried_along(const effect_transition_flow& flow, const Transition_location at, const float time, const Pictures& pictures) -> Carriage {
    const auto followed = [&](const bool incoming) {
        const float phase = incoming ? 1.0F - time : time;
        const float3 way = pictures.motion(at.uv, incoming, phase);
        const float2 site = at.uv - phase * way.xy;
        const float2 paired = site + way.xy;
        const auto trusted = [&] {
            const float3 back = pictures.motion(paired, !incoming);
            const float longest = metal::max(metal::length(way.xy), metal::length(back.xy));
            const float agreed = flow.consistency > 0.0F ? 1.0F - metal::smoothstep(flow.consistency, 2.0F * flow.consistency, metal::length(way.xy + back.xy)) : 1.0F;
            const float held = flow.longest > 0.0F ? 1.0F - metal::smoothstep(0.5F * flow.longest, flow.longest, longest) : 1.0F;
            return way.z * back.z * agreed * held * clearance(at.uv, metal::max(metal::abs(way.xy), metal::abs(back.xy)));
        };
        const bool inside = metal::all(site == metal::saturate(site)) && metal::all(paired == metal::saturate(paired));
        return float3(rotation(flow.angle) * (-phase * way.xy * at.meters()), inside && way.z > 0.0F ? trusted() : 0.0F);
    };
    const float3 first = followed(false);
    const float3 second = followed(true);
    const float trust = metal::max(first.z, second.z);
    return {metal::float2x2(at.shares(flow.carried * trust * first.xy), at.shares(flow.carried * trust * second.xy)), 1.0F - trust + float2(first.z, second.z)};
}

// --- [ARRIVAL]

template <typename Pictures>
static inline auto fronts_at(const effect_transition_scene& scene, const Transition_location at, const Pictures& pictures) -> Fronts {
    constexpr metal::array<float2, 4> taps{{float2(-0.125F, -0.375F), float2(0.375F, -0.125F), float2(-0.375F, 0.125F), float2(0.125F, 0.375F)}};
    constexpr float tap_moment = 0.3125F;
    constexpr float gaps_over_kept = 3.0F / 2.0F;
    constexpr uint first_grain = 7U;
    const Steps<effect_transition_limit_fronts> count(scene.front_count);
    const uint seed = scene.frame.seed;
    const Front_span span = fold(count, Front_span{}, [&](const uint index, const Front_span held) { return held.including(scene.fronts[index]); });
    const float whole = span.start + span.end;
    const float hold = span.crossing();
    const auto drawn = [&] {
        const auto field = Wipe_field<Pictures>::of(scene.wipe, seed, at, pictures, scene.timing.seconds * hold);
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

// --- [PASSAGE]

template <typename Pictures>
[[gnu::always_inline]] inline auto Front_passage<Pictures>::of(
    const effect_transition_scene& scene, const Transition_location at, const float2 uv, const metal::float2x2 steps, const Pictures& pictures) -> Front_passage {
    constexpr float narrowest = 0x1p-4F;
    const bool fronted = scene.front_count > 0U;
    const uint last = metal::min(scene.front_count, uint(effect_transition_limit_fronts)) - uint(fronted);
    const effect_transition_front& front = scene.fronts[last];
    const auto seen = [&] {
        const auto axes = metal::transpose(steps);
        const float2 pixel = float2(metal::length(axes[0]), metal::length(axes[1])) * at.extent;
        return with<&Transition_location::uv, &Transition_location::pixel>(at, uv, metal::max(pixel, narrowest));
    };
    const Fronts fronts = fronted ? fronts_at(scene, seen(), pictures) : Fronts{};
    const Held before = passed(scene, at, fronts, last, float4(0.0F));
    const float lag = before.lag + front.lag;
    const auto opened = [&] { return Front_state::at(front, fronts.times(at.progress) - lag, fronts.footprint, float2(scene.timing.ease)); };
    const Front_state opening = fronted ? opened() : Front_state{0.0F, 0.0F, 0.0F, 0.0F};
    const auto carried = [&] { return carried_along(scene.flow, with<&Transition_location::uv>(at, uv), opening.changed, pictures); };
    return {scene, pictures, fronts, at, last, lag, before.bend, opening, fronted && scene.flow.carried != 0.0F ? carried() : Carriage{}};
}

template <typename Pictures>
inline auto Front_passage<Pictures>::moved(const float2 uv, const bool incoming, const float shift) const -> float2 {
    const auto swept = [&] { return flowed(scene.flow, with<&Transition_location::uv>(at, uv), fronts.travel, opening.changed - float(incoming)); };
    return (scene.front_count > 0U ? swept() : uv) + way.moved[int(incoming)] + at.shares(fronts.heading() * shift);
}

template <typename Pictures>
static inline auto sheet_layer(const effect_transition_scene& scene, const Transition_location at, const float2 uv, const metal::float2x2 steps, const Sheet_view& seen, const Pictures& pictures)
    -> Sheet_layer {
    return Front_passage<Pictures>::of(scene, at, uv, steps, pictures).layer(uv, steps, seen);
}

#endif
