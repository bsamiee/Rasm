#pragma once

#ifdef __METAL_VERSION__

#include "coverage.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/lobes.h"
#include "graphics/shading/textures.h"
#include "transitions.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Transition_location {
    float2 uv;
    float2 extent;
    float2 pixel = float2(1.0F);
    float2 lens = float2(0.5F);
    float2 jitter = float2(0.0F);
    float progress = 0.0F;
    float spread = 1.0F;
    float span = 0.0F;

    auto side() const -> float { return metal::min(extent.x, extent.y); }

    auto half_size() const -> float2 { return 0.5F * extent / side(); }

    auto from(const float2 center) const -> float2 { return (uv - center) * extent / side(); }

    auto point() const -> float2 { return from(float2(0.5F)); }

    auto beside(const float2 pixels) const -> Transition_location { return with<&Transition_location::uv>(*this, uv + pixels * pixel / extent); }

    auto frame_uv(const float2 point) const -> float2 { return 0.5F + point * side() / extent; }

    auto step() const -> float2 { return pixel / side(); }

    auto excursion() const -> float { return 4.0F * progress * (1.0F - progress); }

    auto exposed() const -> float2 { return progress + 0.5F * span * float2(-1.0F, 1.0F); }

    auto during(const float2 moments, const float2 iris, const float share, const float2 inside) const -> Transition_location {
        return {uv, extent, pixel, iris, inside, 0.5F * (moments.x + moments.y), share, moments.y - moments.x};
    }
};

static inline auto fitted_scale(const shader_picture_fit fit, const float2 extent, const float2 size) -> float2 {
    const float2 widths = extent / size;
    const float held = fit == shader_picture_fit_contained ? metal::min(widths.x, widths.y) : metal::max(widths.x, widths.y);
    return fit == shader_picture_fit_stretched ? float2(1.0F) : widths / held;
}

[[gnu::noinline]] static auto decoded(const float4 texel, const metal_pixel_encoding stored) -> float4 { return display_decoded(texel, stored); }

struct Picture {
    metal::texture2d<float> image;
    metal_pixel_encoding stored;
    float4 surround;
    float2 scale;
    bool manual;

    static auto fitted(const metal::texture2d<float> image, const metal_pixel_encoding stored, const shader_transition_frame& frame, const float2 extent, const bool manual) -> Picture {
        const float2 size = metal::is_null_texture(image) ? extent : float2(texture_extent(image));
        return {image, stored, frame.surround, fitted_scale(frame.fit, extent, size), manual};
    }

    auto filtered(const float2 at) const -> float4 {
        constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
        const float2 point = at * float2(texture_extent(image)) - 0.5F;
        const float2 base = metal::floor(point);
        const float2 share = point - base;
        return fold(Steps<4U>(metal::any(share > 0.0F) ? 4U : 1U), float4(0.0F), [&](const uint tap, const float4 sum) {
            const uint2 corner(tap & 1U, tap >> 1U);
            const float2 weight = metal::select(1.0F - share, share, bool2(corner));
            return sum + weight.x * weight.y * decoded(image.read(edge, int2(base), int2(corner)), stored);
        });
    }

    auto sampled(const float2 at, const metal::gradient2d footprint) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear, metal::max_anisotropy(8));
        const bool software = manual || stored.encoding.transfer != shading_color_transfer_linear || stored.alpha == metal_pixel_alpha_straight;
        return software && image.get_num_mip_levels() == 1U ? filtered(at) : decoded(image.sample(linear, at, footprint), stored);
    }

    [[gnu::noinline]] auto operator()(const float2 uv, const metal::float2x2 steps = metal::float2x2(0.0F)) const -> float4 {
        const float2 at = metal::fma(metal::saturate(uv) - 0.5F, scale, float2(0.5F));
        const bool missing = metal::is_null_texture(image);
        const bool inside = !missing && present(uv) && metal::all(at == metal::saturate(at));
        return inside ? sampled(at, metal::gradient2d(steps[0] * scale, steps[1] * scale)) : missing ? float4(0.0F) : surround;
    }

    auto value(const float2 uv, const bool smooth = true) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        constexpr metal::sampler nearest(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::nearest);
        constexpr auto clamp = metal_wrap_mode_code_clamp;
        const auto filled = [&] { return manual ? bilinear(image, uv * float2(texture_extent(image)), clamp, clamp) : image.sample(linear, uv); };
        return metal::is_null_texture(image) ? float4(0.0F) : smooth ? filled() : image.sample(nearest, uv);
    }

    auto endpoint(const uint2 at, const float2 extent, const metal_pixel_encoding output) const -> float4 {
        const auto kept = [&] {
            const float4 texel = image.read(at);
            const bool same = stored.encoding == output.encoding && stored.alpha == output.alpha;
            const bool straight = stored.alpha == metal_pixel_alpha_straight && output.alpha == metal_pixel_alpha_straight;
            return same       ? float4(texel.rgb, output.alpha == metal_pixel_alpha_opaque ? 1.0F : texel.a)
                   : straight ? float4(display_encoded(display_decoded(texel.rgb, stored.encoding), output.encoding), texel.a)
                              : display_encoded(display_decoded(texel, stored), output);
        };
        const bool aligned = !metal::is_null_texture(image) && metal::all(float2(texture_extent(image)) == extent);
        return aligned ? kept() : display_encoded((*this)((float2(at) + 0.5F) / extent), output);
    }
};

struct Picture_pair {
    Picture first;
    Picture second;
    Picture field;
    Picture backward;
    Picture confidence;

    auto map(const float2 uv) const -> float4 { return field.value(uv); }

    auto returning(const float2 uv) const -> float4 { return backward.value(uv); }

    auto depth(const float2 uv, const bool incoming) const -> float { return (incoming ? backward : field).value(uv, false).x; }

    auto trust(const float2 uv) const -> float { return metal::is_null_texture(confidence.image) ? 1.0F : confidence.value(uv).r; }

    auto coverage(const shader_coverage mask, const float2 uv) const -> float {
        const float level = metal::saturate(mask.kind == shader_coverage_kind_light ? light_coverage(mask, first(uv)) : map(uv).r);
        return mask.inverted != 0U ? 1.0F - level : level;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Time>
static inline auto ramp(const Time time, const float duration) -> Time {
    return duration > 0.0F ? metal::saturate(time / duration) : Time(time >= 0.0F);
}

static inline auto crossing(const float progress, const float duration) -> float { return ramp(progress - 0.5F * (1.0F - duration), duration); }

static inline auto clearance(const float2 uv, const float2 reach) -> float {
    const float2 inset = safe_div(metal::min(uv, 1.0F - uv), metal::abs(reach), float2(1.0F));
    return metal::saturate(metal::min(inset.x, inset.y));
}

static inline auto dimmed(const float4 color, const float amount) -> float4 { return float4(color.rgb * (1.0F - amount), color.a); }

// --- [LIGHT]

static inline auto lit(const shader_transition_light& light, const float4 color, const float3 normal, const float3 view, const float sun, const float sky) -> float4 {
    const float3 lamp = safe_normalize(light.direction.xyz);
    const float direct = sun * metal::max(metal::dot(normal, lamp), 0.0F) / metal::max(lamp.z, FLT_EPSILON);
    const float around = sky * (0.5F + 0.5F * normal.z);
    const auto glossed = [&] {
        const auto polish = shading::Microfacets::rough(light.roughness, float2(0.0F), 0.25F * light.direction.w * light.direction.w);
        const auto shine = [&](const float3 facing) {
            const metal::float3x3 frame = shading::basis(facing);
            const float3 seen = view * frame;
            const float3 falling = lamp * frame;
            const float3 between = safe_normalize(seen + falling);
            return polish.reflected(seen, falling, between).x * dielectric_fresnel(metal::saturate(metal::dot(seen, between)), light.ior);
        };
        const float highlight = metal::max(sun * shine(normal) - shine(float3(0.0F, 0.0F, 1.0F)), 0.0F);
        const float sheen = dielectric_fresnel(metal::saturate(metal::dot(normal, view)), light.ior) - dielectric_fresnel(1.0F, light.ior);
        return light.color.rgb * (highlight + metal::max(sheen, 0.0F) * (1.0F - light.roughness) * light.ambient * sky);
    };
    const float3 reflected = light.ior > 1.0F ? glossed() : float3(0.0F);
    const float3 tint = light.color.rgb / metal::max(metal::max3(light.color.r, light.color.g, light.color.b), FLT_EPSILON);
    const float3 falling = metal::max(1.0F + (direct - 1.0F) * tint, 0.0F);
    return float4(color.rgb * metal::mix(falling, float3(around), light.ambient) + color.a * reflected, color.a);
}

// --- [EXPOSURE]

static inline auto channel_times(const shader_transition_frame& frame) -> float3 {
    const float3 delay(frame.delay);
    return metal::saturate((frame.progress - delay) / (1.0F - metal::max3(delay.x, delay.y, delay.z)));
}

template <typename Transition>
struct Exposures {
    enum : uint {
        most_taps = shader_transition_limit_taps,
        most_channels = 3U,
        most_reads = uint(shader_transition_limit_visits) / uint(Transition::visits),
        most_samples = most_reads < most_channels ? most_channels
        : most_reads < most_channels * most_taps  ? most_reads
                                                  : most_channels * most_taps
    };

    const shader_transition_frame& frame;
    Transition_location at;
    Sample_sequence draws;
    float3 times;
    uint channels;
    uint taps;

    static auto of(const shader_transition_frame& frame, const Transition_location at, const uint affordable = most_reads) -> Exposures {
        const float3 times = channel_times(frame);
        const uint channels = metal::any(times != times.x) ? uint(most_channels) : 1U;
        const uint taps = metal::min(metal::clamp(frame.taps, uint(Transition::least_taps), uint(most_taps)), metal::max(metal::min(affordable, uint(most_reads)) / channels, 1U));
        return {frame, at, sample_sequence(uint2(at.uv * at.extent / at.pixel), frame.index, frame.seed, taps), times, channels, taps};
    }

    auto count() const -> uint { return channels * taps; }

    auto moments(const float time, const float2 light) const -> float2 {
        const float reach = frame.shutter.reach();
        const auto opened = [&] { return float2(frame.shutter(light.x, at.uv), frame.shutter(light.y, at.uv)) * metal::min(1.0F, metal::min(time, 1.0F - time) / reach); };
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
        constexpr bool swept = Transition::slabs > 0U;
        const uint tap = index / channels;
        const uint slabs = swept ? metal::min(uint(Transition::slabs), taps) : taps;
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
        constexpr uint slabs = Transition::slabs > 0U ? uint(Transition::slabs) : 1U;
        const uint group = (index / channels) / slabs;
        const float measure = 1.0F / float(metal::min(slabs, taps - group * slabs));
        const float4 weight = measure * seen * (1.0F + frame.highlights * metal::max(luminance(color.rgb), 0.0F));
        return metal::float2x4(color * weight, weight);
    }

    template <typename Shown>
    [[gnu::always_inline]] auto gathered(const Shown shown) const -> metal::float2x4 {
        return fold(Steps<most_samples>(count()), metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 sum) { return sum + weighed(index, shown((*this)(index))); });
    }
};

template <typename Transition, typename Pictures>
[[gnu::always_inline]] static inline auto exposed(const Transition& transition, const Exposures<Transition> shots, const Pictures pictures, int) -> decltype(transition.exposed(shots, pictures)) {
    return transition.exposed(shots, pictures);
}

template <typename Transition, typename Pictures>
[[gnu::always_inline]] static inline auto exposed(const Transition& transition, const Exposures<Transition> shots, const Pictures pictures, long) -> metal::float2x4 {
    return shots.gathered([&](const Transition_location at) __attribute__((always_inline)) { return transition(at, pictures); });
}

template <typename Transition, typename Pictures>
[[gnu::always_inline]] static inline auto transitioned(const shader_transition_frame& frame, const Transition& transition, const Transition_location at, const Pictures pictures) -> float4 {
    const metal::float2x4 gathered = exposed(transition, Exposures<Transition>::of(frame, at), pictures, 0);
    return gathered[0] / gathered[1];
}

template <typename Endpoint, typename Apply>
static inline auto pair_transition(const float progress, const Endpoint endpoint, const Apply apply) -> float4 {
    return progress > 0.0F && progress < 1.0F ? apply() : endpoint(progress >= 1.0F);
}

struct Transition_textures {
    metal::texture2d<float, metal::access::write> output [[texture(0)]];
    metal::texture2d<float> first [[texture(1)]];
    metal::texture2d<float> second [[texture(2)]];
    metal::texture2d<float> field [[texture(3)]];
    metal::texture2d<float> backward [[texture(4)]];
    metal::texture2d<float> confidence [[texture(5)]];

    auto extent() const -> float2 { return float2(output.get_width(), output.get_height()); }

    [[gnu::always_inline]] auto pictures(const shader_transition_frame& frame, const bool manual, const float2 size) const -> Picture_pair {
        const auto picture = [&](const metal::texture2d<float> image, const metal_pixel_encoding stored) { return Picture::fitted(image, stored, frame, size, manual); };
        return {picture(first, frame.source), picture(second, frame.destination), picture(field, {}), picture(backward, {}), picture(confidence, {})};
    }

    [[gnu::always_inline]] auto pictures(const shader_transition_frame& frame, const bool manual) const -> Picture_pair { return pictures(frame, manual, extent()); }

    template <typename Transition, typename Pictures>
    [[gnu::always_inline]] auto sampled(const uint2 pixel, const shader_transition_frame& frame, const Transition& transition, const Pictures pictures) const -> float4 {
        const Transition_location at{(float2(pixel) + 0.5F) / extent(), extent()};
        const auto endpoint = [&](const bool incoming) { return (incoming ? pictures.second : pictures.first).endpoint(pixel, extent(), metal_pixel_encoding(frame.output)); };
        return pair_transition(frame.progress, endpoint, [&] { return display_encoded(transitioned(frame, transition, at, pictures), frame.output); });
    }
};

#endif
