#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/light/optics.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/lobes.h"
#include "scene.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Transition_location {
    float2 uv;
    float2 extent;
    float side = 1.0F;
    float2 pixel = float2(1.0F);
    float2 lens = float2(0.5F);
    float2 jitter = float2(0.0F);
    float progress = 0.0F;
    float spread = 1.0F;
    float span = 0.0F;

    auto meters() const -> float2 { return extent * (side / metal::min(extent.x, extent.y)); }

    auto half_size() const -> float2 { return 0.5F * meters(); }

    auto from(const float2 center) const -> float2 { return (uv - center) * meters(); }

    auto point() const -> float2 { return from(float2(0.5F)); }

    auto shares(const float2 offset) const -> float2 { return offset / meters(); }

    auto frame_uv(const float2 point) const -> float2 { return 0.5F + shares(point); }

    auto step() const -> float2 { return pixel * (side / metal::min(extent.x, extent.y)); }

    auto steps() const -> metal::float2x2 { return metal::float2x2(float2(pixel.x / extent.x, 0.0F), float2(0.0F, pixel.y / extent.y)); }

    auto beside(const float2 pixels) const -> Transition_location { return with<&Transition_location::uv>(*this, uv + pixels * pixel / extent); }

    auto excursion() const -> float { return 4.0F * progress * (1.0F - progress); }

    auto exposed() const -> float2 { return progress + 0.5F * span * float2(-1.0F, 1.0F); }

    auto during(const float2 moments, const float2 iris, const float share, const float2 inside) const -> Transition_location {
        return {uv, extent, side, pixel, iris, inside, 0.5F * (moments.x + moments.y), share, moments.y - moments.x};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TIMING]

template <typename Time>
static inline auto ramp(const Time time, const float duration) -> Time {
    return duration > 0.0F ? metal::saturate(time / duration) : Time(time >= 0.0F);
}

template <typename Time>
static inline auto eased(const Time time, const float2 ease) -> Time {
    const float2 speed = 1.0F - ease;
    return time * (speed.x + time * (3.0F - 2.0F * speed.x - speed.y + time * (speed.x + speed.y - 2.0F)));
}

static inline auto left(const effect_transition_dissolve& dissolve, const float time) -> float {
    return dissolve.leaving[1] > 0.0F ? ramp(time - dissolve.leaving[0], dissolve.leaving[1] - dissolve.leaving[0]) : 0.0F;
}

static inline auto arrived(const effect_transition_dissolve& dissolve, const float time, const float otherwise) -> float {
    return dissolve.arriving[1] > 0.0F ? ramp(time - dissolve.arriving[0], dissolve.arriving[1] - dissolve.arriving[0]) : otherwise;
}

static inline auto channel_times(const effect_transition_timing& timing) -> float3 {
    const float3 delay(timing.delay);
    return metal::saturate((timing.progress - delay) / (1.0F - metal::max3(delay.x, delay.y, delay.z)));
}

static inline auto exposed_reach(const effect_transition_timing& timing) -> float {
    const packed_float2 span = imaging_shutter_span(timing.shutter, packed_float2(0.0F, 1.0F));
    const float open = metal::max(-span.x, span.y) * metal::abs(timing.rate);
    return open > 0.0F ? open : 0.0F;
}

// --- [PICTURES]

static inline auto dimmed(const float4 color, const float amount) -> float4 { return float4(color.rgb * (1.0F - amount), color.a); }

static inline auto backed(const float4 color, const float4 back) -> float4 { return float4(metal::mix(color.rgb, back.rgb * color.a, back.a), color.a); }

static inline auto bared(const effect_transition_scene& scene, const Transition_location at, const float4 color, const float shade) -> float4 {
    return dimmed(color, 1.0F - (1.0F - shade) * arrived(scene.camera.dissolve, at.progress, 1.0F));
}

static inline auto framed(const float2 uv, const float2 pixels) -> float {
    const float2 inside = metal::saturate(0.5F + metal::min(uv, 1.0F - uv) * pixels);
    return inside.x * inside.y;
}

static inline auto short_side(const effect_transition_scene& scene) -> float { return scene.frame.side > 0.0F ? scene.frame.side : 1.0F; }

static inline auto located(const effect_transition_scene& scene, const Transition_location at) -> Transition_location { return with<&Transition_location::side>(at, short_side(scene)); }

// --- [LIGHT]

static inline auto lit(const effect_transition_scene& scene, const float4 color, const float3 normal, const float3 view, const float sun, const float sky) -> float4 {
    const effect_transition_light& light = scene.light;
    const effect_transition_stock& stock = scene.stock;
    const float3 lamp = safe_normalize(light.direction.xyz);
    const float direct = sun * metal::max(metal::dot(normal, lamp), 0.0F) / metal::max(lamp.z, FLT_EPSILON);
    const float around = sky * (0.5F + 0.5F * normal.z);
    const auto glossed = [&] {
        const auto polish = shading::Microfacets::rough(stock.roughness, float2(0.0F), 0.25F * light.direction.w * light.direction.w);
        const auto shine = [&](const float3 facing) {
            const metal::float3x3 frame = shading::basis(facing);
            const float3 seen = view * frame;
            const float3 falling = lamp * frame;
            const float3 between = safe_normalize(seen + falling);
            return polish.reflected(seen, falling, between).x * dielectric_fresnel(metal::saturate(metal::dot(seen, between)), stock.ior);
        };
        const float highlight = metal::max(sun * shine(normal) - shine(float3(0.0F, 0.0F, 1.0F)), 0.0F);
        const float sheen = dielectric_fresnel(metal::saturate(metal::dot(normal, view)), stock.ior) - dielectric_fresnel(1.0F, stock.ior);
        return light.color.rgb * (highlight + metal::max(sheen, 0.0F) * (1.0F - stock.roughness) * light.ambient * sky);
    };
    const float3 reflected = stock.ior > 1.0F ? glossed() : float3(0.0F);
    const float3 tint = light.color.rgb / metal::max(metal::max3(light.color.r, light.color.g, light.color.b), FLT_EPSILON);
    const float3 falling = metal::max(1.0F + (direct - 1.0F) * tint, 0.0F);
    return float4(color.rgb * metal::mix(falling, float3(around), light.ambient) + color.a * reflected, color.a);
}

// --- [EXPOSURE]

template <typename Geometry>
struct Exposures {
    enum : uint {
        most_taps = effect_transition_limit_taps,
        most_channels = 3U,
        most_reads = uint(effect_transition_limit_visits) / uint(Geometry::visits),
        most_samples = most_reads < most_channels ? most_channels
        : most_reads < most_channels * most_taps  ? most_reads
                                                  : most_channels * most_taps
    };

    const effect_transition_scene& scene;
    Transition_location at;
    Sample_sequence draws;
    float3 times;
    uint channels;
    uint taps;

    static auto of(const effect_transition_scene& scene, const Transition_location at, const uint affordable = most_reads) -> Exposures {
        const float3 times = channel_times(scene.timing);
        const uint channels = metal::any(times != times.x) ? uint(most_channels) : 1U;
        const uint taps = metal::min(metal::clamp(scene.frame.taps, uint(Geometry::least_taps), uint(most_taps)), metal::max(metal::min(affordable, uint(most_reads)) / channels, 1U));
        return {scene, at, sample_sequence(uint2(at.uv * at.extent / at.pixel), scene.frame.index, scene.frame.seed, taps), times, channels, taps};
    }

    auto count() const -> uint { return channels * taps; }

    auto moments(const float time, const float2 light) const -> float2 {
        const effect_transition_timing& timing = scene.timing;
        const float reach = exposed_reach(timing);
        const auto opened = [&] {
            const float2 ends = float2(imaging_shutter_moment(timing.shutter, light.x, packed_float2(at.uv)), imaging_shutter_moment(timing.shutter, light.y, packed_float2(at.uv)))
                                * (timing.rate * metal::min(1.0F, metal::min(time, 1.0F - time) / reach));
            return float2(metal::min(ends.x, ends.y), metal::max(ends.x, ends.y));
        };
        return time + (reach > 0.0F ? opened() : float2(0.0F));
    }

    auto span() const -> float2 {
        const float2 ends(metal::min3(times.x, times.y, times.z), metal::max3(times.x, times.y, times.z));
        const float2 first = moments(ends.x, float2(0.0F, 1.0F));
        const float2 last = moments(ends.y, float2(0.0F, 1.0F));
        const float2 middle = moments(metal::clamp(0.5F, ends.x, ends.y), float2(0.0F, 1.0F));
        return float2(metal::min3(first.x, last.x, middle.x), metal::max3(first.y, last.y, middle.y));
    }

    auto operator()(const uint index) const -> Transition_location {
        constexpr bool swept = Geometry::slabs > 0U;
        const uint tap = index / channels;
        const uint slabs = swept ? metal::min(uint(Geometry::slabs), taps) : taps;
        const uint place = swept ? tap / slabs : tap;
        const uint count = swept ? metal::min(slabs, taps - place * slabs) : taps;
        const float phase = !swept && taps > 1U ? draws(0U, 1U).square.x - 0.5F : 0.0F;
        const float2 light = metal::saturate((float(tap % slabs) + phase + float2(0.0F, 1.0F)) / float(count));
        const float2 lens = taps > 1U ? draws(place).square : float2(0.5F, 0.0F);
        const float2 inside = taps > 1U ? draws(place, 2U).square - 0.5F : float2(0.0F);
        return at.during(moments(times[index % channels], light), lens, metal::rsqrt(float(taps)), inside);
    }

    auto weighed(const uint index, const float4 color) const -> metal::float2x4 {
        const float4 seen = channels == 1U ? float4(1.0F) : float4(float3(uint3(0U, 1U, 2U) == index % channels), 1.0F);
        constexpr uint slabs = Geometry::slabs > 0U ? uint(Geometry::slabs) : 1U;
        const uint group = (index / channels) / slabs;
        const float measure = 1.0F / float(metal::min(slabs, taps - group * slabs));
        const float4 weight = measure * seen * (1.0F + scene.frame.highlights * metal::max(luminance(color.rgb), 0.0F));
        return metal::float2x4(color * weight, weight);
    }

    template <typename Shown>
    [[gnu::always_inline]] auto gathered(const Shown shown) const -> metal::float2x4 {
        return fold(Steps<most_samples>(count()), metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 sum) { return sum + weighed(index, shown((*this)(index))); });
    }
};

template <typename Geometry, typename Pictures>
[[gnu::always_inline]] static inline auto gathered(const effect_transition_scene& scene, const Geometry& geometry, const Exposures<Geometry> shots, const Pictures pictures, int)
    -> decltype(exposed(scene, geometry, shots, pictures)) {
    return exposed(scene, geometry, shots, pictures);
}

template <typename Geometry, typename Pictures>
[[gnu::always_inline]] static inline auto gathered(const effect_transition_scene& scene, const Geometry& geometry, const Exposures<Geometry> shots, const Pictures pictures, long) -> metal::float2x4 {
    return shots.gathered([&](const Transition_location at) __attribute__((always_inline)) { return drawn(scene, geometry, at, pictures); });
}

template <typename Geometry, typename Pictures>
[[gnu::always_inline]] static inline auto transition_drawn(const effect_transition_scene& scene, const Geometry& geometry, const Transition_location at, const Pictures pictures) -> float4 {
    const uint reads = uint(Geometry::visits) + (scene.front_count > 0U ? uint(effect_transition_scene::visits) : 0U);
    const metal::float2x4 light = gathered(scene, geometry, Exposures<Geometry>::of(scene, located(scene, at), uint(effect_transition_limit_visits) / reads), pictures, 0);
    return light[0] / light[1];
}

template <typename Endpoint, typename Apply>
static inline auto transition_between(const float progress, const Endpoint endpoint, const Apply apply) -> float4 {
    return progress > 0.0F && progress < 1.0F ? apply() : endpoint(progress >= 1.0F);
}

#endif
