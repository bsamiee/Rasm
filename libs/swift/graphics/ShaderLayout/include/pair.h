#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/sampling.h"
#include "transitions.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Pair_location {
    float2 uv;
    float2 extent;
    float2 from_extent;
    float2 to_extent;
};

template <typename From, typename To, typename Field>
struct Pair_sources {
    From from;
    To to;
    Field field;
};

template <typename From, typename To, typename Field>
Pair_sources(From, To, Field) -> Pair_sources<From, To, Field>;

struct Pair_pixel_format {
    uint encoding;
    uint alpha;

    explicit Pair_pixel_format(const uint stored)
        : encoding(stored & 3U), alpha(stored & ~3U) {}

    auto needs_linear_filtering() const -> bool { return encoding >= 2U || alpha == shader_paired_transition_alpha_straight; }

    auto decode(const float4 pixel) const -> float4 {
        const bool associated = alpha == shader_paired_transition_alpha_premultiplied;
        const float3 rgb = associated && encoding >= 2U ? unpremultiply(pixel).rgb : pixel.rgb;
        const float coverage = alpha == shader_paired_transition_alpha_opaque ? 1.0F : pixel.a;
        const float weight = associated && encoding < 2U ? 1.0F : coverage;
        return float4(display_decoded(rgb, encoding) * weight, coverage);
    }

    auto encode(const float4 pixel) const -> float4 {
        const bool associated = alpha == shader_paired_transition_alpha_premultiplied;
        const bool opaque = alpha == shader_paired_transition_alpha_opaque;
        const bool straighten = alpha == shader_paired_transition_alpha_straight || (associated && encoding >= 2U);
        const float3 rgb = display_encoded(straighten ? unpremultiply(pixel).rgb : pixel.rgb, encoding);
        return float4(rgb * (associated && straighten ? pixel.a : 1.0F), opaque ? 1.0F : pixel.a);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto pair_texture_extent(const metal::texture2d<float> texture) -> float2 { return metal::is_null_texture(texture) ? float2(0.0F) : float2(texture.get_width(), texture.get_height()); }

static inline auto pair_texture_sample(const metal::texture2d<float> texture, const float2 uv, const Pair_pixel_format format = Pair_pixel_format(0U), const bool manual_filter = false) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const auto filtered = [&] {
        const float2 extent = pair_texture_extent(texture);
        const float2 position = metal::clamp(uv * extent - 0.5F, 0.0F, extent - 1.0F);
        const uint2 origin = uint2(position);
        const uint2 next = metal::min(origin + 1U, uint2(extent) - 1U);
        const float2 fraction = metal::fract(position);
        const auto texel = [&](const uint2 at) { return format.decode(texture.read(at)); };
        const float4 upper = metal::mix(texel(origin), texel(uint2(next.x, origin.y)), fraction.x);
        const float4 lower = metal::mix(texel(uint2(origin.x, next.y)), texel(next), fraction.x);
        return metal::mix(upper, lower, fraction.y);
    };
    return metal::is_null_texture(texture) ? float4(0.0F) : manual_filter || format.needs_linear_filtering() ? filtered() : format.decode(texture.sample(linear, uv));
}

static inline auto pair_texture_endpoint(const metal::texture2d<float> image, const float2 extent, const uint2 at, const uint input_layout, const uint output_layout, const bool manual_filter = false)
    -> float4 {
    const Pair_pixel_format input(input_layout);
    const Pair_pixel_format output(output_layout);
    const auto aligned = [&] {
        const float4 texel = image.read(at);
        const bool preserve = input_layout == output_layout && output.alpha != shader_paired_transition_alpha_opaque;
        return preserve ? texel : output.encode(input.decode(texel));
    };
    return metal::all(pair_texture_extent(image) == extent) ? aligned() : output.encode(pair_texture_sample(image, (float2(at) + 0.5F) / extent, input, manual_filter));
}

static inline auto pair_linearize(const float4 pixel, const bool encoded) -> float4 { return Pair_pixel_format(encoded ? 3U : 0U).decode(pixel); }

static inline auto pair_encode_srgb(const float4 pixel, const bool encoded) -> float4 { return Pair_pixel_format(encoded ? 3U : 0U).encode(pixel); }

static inline auto pair_encoded_working_space(const half4 midgray) -> bool { return midgray.r > 0.625H; }

static inline auto pair_over(const float4 source, const float4 background) -> float4 { return source + background * (1.0F - source.a); }

static inline auto pair_edge_envelope(const float2 uv, const float2 reach) -> float {
    const float2 inset = metal::min(uv, 1.0F - uv);
    return metal::saturate(metal::min(inset.x / metal::max(reach.x, 1e-5F), inset.y / metal::max(reach.y, 1e-5F)));
}

static inline auto pair_aspect_fill(const float2 uv, const float2 source, const float2 destination) -> float2 {
    const float2 fit = destination / metal::max(source, 1e-5F);
    return 0.5F + (uv - 0.5F) * (fit / metal::max(metal::max(fit.x, fit.y), 1e-5F));
}

static inline auto pair_field_angle(const float2 local, const float angle) -> float { return metal::fract(metal::precise::atan2(local.y, local.x) / math_tau - angle / math_tau + 1.0F); }

template <typename Field>
static inline auto pair_map(const shader_paired_transition_uniforms uniforms, const float2 uv, const Field field) -> float {
    const float2 origin = uniforms.timing.yz;
    const float2 centered = uv - origin;
    const float2 direction = bearing(uniforms.timing.x);
    const float line = 0.5F + metal::dot(uv - 0.5F, direction) / metal::dot(metal::abs(direction), float2(1.0F));
    const float count = metal::max(uniforms.timing.w, 1.0F);
    const float largest_radius = metal::length(metal::max(origin, 1.0F - origin));
    const float value = [&] {
        switch (uniforms.field) {
        case shader_paired_transition_field_direction:
            return line;
        case shader_paired_transition_field_radial:
            return metal::length(centered) / metal::max(largest_radius, 1e-5F);
        case shader_paired_transition_field_clock:
            return pair_field_angle(centered, uniforms.timing.x);
        case shader_paired_transition_field_blinds:
            return metal::fract(line * count);
        case shader_paired_transition_field_grid:
            return 2.0F * metal::length(metal::fract(uv * count) - 0.5F) * M_SQRT1_2_F;
        case shader_paired_transition_field_noise:
            return 0.5F + 0.5F * gradient_noise(2, float4(uv * count, 0.0F, 0.0F), uniforms.seed, gradient_shift(uniforms.seed));
        case shader_paired_transition_field_samples:
        case shader_paired_transition_field_texture:
        case shader_paired_transition_field_luminance:
        case shader_paired_transition_field_vector_noise:
            return field(uv).x;
        }
        return line;
    }();
    return metal::saturate(uniforms.invert == 0U ? value : 1.0F - value);
}

template <typename Sources>
inline auto pair_linear_crossfade(const Pair_location location, const shader_paired_transition_uniforms uniforms, const Sources sources) -> float4 {
    const float4 from = sources.from(location.uv);
    const float4 to = sources.to(location.uv);
    const float p = uniforms.progress;
    const float highlights = metal::saturate(rec709_luma(unpremultiply(from).rgb));
    const float speed = 1.0F + 3.0F * metal::saturate(uniforms.parameters.x) * highlights;
    return metal::mix(from, to, metal::fast::powr(p, speed));
}

template <typename Sources>
inline auto pair_map_wipe(const Pair_location location, const shader_paired_transition_uniforms uniforms, const Sources sources) -> float4 {
    const float value = pair_map(uniforms, location.uv, sources.field);
    const float softness = metal::max(uniforms.parameters.x, 0.0F);
    const float edge = metal::max(uniforms.parameters.y, 0.0F);
    const float span = metal::max(softness, edge);
    const float lead = metal::mix(-span, 1.0F + span, uniforms.progress);
    const float d = lead - value;
    const float alpha = softness > 0.0F ? metal::smoothstep(-softness, softness, d) : float(d >= 0.0F);
    const float rim = edge > 0.0F ? 1.0F - metal::smoothstep(0.0F, edge, metal::abs(d)) : 0.0F;
    const float4 gradient = metal::mix(uniforms.tint, uniforms.ground, edge > 0.0F ? metal::saturate(d / (2.0F * edge) + 0.5F) : 0.5F);
    return pair_over(premultiply(gradient, rim), metal::mix(sources.from(location.uv), sources.to(location.uv), alpha));
}

template <typename Sources>
inline auto pair_container_morph(const Pair_location location, const shader_paired_transition_uniforms uniforms, const Sources sources) -> float4 {
    const float p = uniforms.progress;
    const float4 rectangle = metal::mix(uniforms.from_rect, uniforms.to_rect, p);
    const float2 extent = metal::max(rectangle.zw * location.extent, 1e-4F);
    const float2 local = (location.uv - rectangle.xy) * location.extent;
    const float radius = metal::mix(uniforms.parameters.x, uniforms.parameters.y, p);
    const float distance = sdf_continuous_squircle(local - 0.5F * extent, 0.5F * extent, radius);
    const float coverage = sdf_aa_fill(distance, metal::max(uniforms.parameters.w, 0.25F));
    const float feather = uniforms.timing.w;
    const float shadow = feather > 0.0F ? sdf_analytic_shadow(distance, feather) * (location.to_extent.x == 0.0F ? 1.0F - p : 1.0F) : 0.0F;
    const float2 uv = metal::saturate(local / extent);
    const float overlap = metal::max(0.002F, uniforms.parameters.z);
    const float mix = metal::smoothstep(0.5F - 0.5F * overlap, 0.5F + 0.5F * overlap, p);
    const float4 color = metal::mix(sources.from(pair_aspect_fill(uv, location.from_extent, extent)), sources.to(pair_aspect_fill(uv, location.to_extent, extent)), mix);
    return pair_over(color * coverage, premultiply(uniforms.tint, shadow));
}

template <typename Sources>
inline auto pair_displace_crossfade(const Pair_location location, const shader_paired_transition_uniforms uniforms, const Sources sources) -> float4 {
    const float2 uv = location.uv;
    const float radius = metal::max(uniforms.parameters.z, 1.0F) / metal::min(location.extent.x, location.extent.y);
    const auto luma = [&](const float2 at) {
        const float4 both = metal::mix(sources.from(metal::saturate(at)), sources.to(metal::saturate(at)), 0.5F);
        return rec709_luma(unpremultiply(both).rgb);
    };
    const auto blurred = [&] {
        const float2 dx = float2(radius, 0.0F);
        const float2 dy = dx.yx;
        return float2(luma(uv + dx) - luma(uv - dx), luma(uv + dy) - luma(uv - dy));
    };
    const auto noise = [&] {
        const float4 coordinate = float4(uv * uniforms.timing.w, 0.0F, 0.0F);
        return float2(gradient_noise(2, coordinate, uniforms.seed, gradient_shift(uniforms.seed)), gradient_noise(2, coordinate + 9.7F, uniforms.seed + 1U, gradient_shift(uniforms.seed + 1U)));
    };
    const float2 vector = uniforms.field == shader_paired_transition_field_luminance ? blurred() : uniforms.field == shader_paired_transition_field_vector_noise ? noise() : sources.field(uv).xy;
    const float2 reach = float2(uniforms.parameters.x) / location.extent;
    const float2 offset = rotation(uniforms.parameters.y) * metal::clamp(vector, -1.0F, 1.0F) * reach * pair_edge_envelope(uv, reach);
    return metal::mix(sources.from(uv + offset * uniforms.progress), sources.to(uv - offset * (1.0F - uniforms.progress)), uniforms.progress);
}

template <typename Step>
static inline auto pair_tap_average(const uint taps, const float phase, const Step sample) -> float4 {
    const auto gather = [&](const auto& self, const uint i, const float4 sum)
                            __attribute__((always_inline)) -> float4 { return i < taps ? self(self, i + 1U, sum + sample((float(i) + phase) / float(taps) - 0.5F)) : sum; };
    return gather(gather, 0U, float4(0.0F)) / float(taps);
}

static inline auto pair_sample_phase(const Pair_location location, const uint seed) -> float { return unit_draws(pcg(uint3(uint2(metal::floor(location.uv * location.extent)), seed))).x; }

template <typename Sources>
inline auto pair_cross_zoom(const Pair_location location, const shader_paired_transition_uniforms uniforms, const Sources sources) -> float4 {
    const float p = uniforms.progress;
    const float strength = uniforms.parameters.x;
    const float2 center = uniforms.timing.yz;
    const float2 delta = location.uv - center;
    const float envelope = metal::sinpi(p);
    const float zoom = 1.0F / (1.0F + strength * envelope);
    const float blur = (1.0F - zoom) * envelope;
    return pair_tap_average(metal::max(uniforms.taps, 1U), pair_sample_phase(location, uniforms.seed), [&](const float phase) {
        const float2 from = center + delta * (zoom + blur * phase);
        const float2 to = center + delta * (zoom - blur * phase);
        return metal::mix(sources.from(from), sources.to(to), p * p * (3.0F - 2.0F * p));
    });
}

static inline auto pair_mirror(const float2 uv) -> float2 { return 1.0F - metal::abs(2.0F * metal::fract(uv * 0.5F) - 1.0F); }

template <typename Sources>
inline auto pair_whip_pan(const Pair_location location, const shader_paired_transition_uniforms uniforms, const Sources sources) -> float4 {
    const float p = uniforms.progress;
    const float eased = p * p * (3.0F - 2.0F * p);
    const float velocity = 6.0F * p * (1.0F - p);
    const float2 travel = bearing(uniforms.parameters.y) * uniforms.parameters.x / location.extent;
    const float blur = velocity * uniforms.parameters.z;
    return pair_tap_average(metal::max(uniforms.taps, 1U), pair_sample_phase(location, uniforms.seed), [&](const float phase) {
        const float2 uv = location.uv + phase * blur * travel;
        return metal::mix(sources.from(pair_mirror(uv + travel * eased)), sources.to(pair_mirror(uv - travel * (1.0F - eased))), eased);
    });
}

template <typename Sources>
inline auto pair_page_curl(const Pair_location location, const shader_paired_transition_uniforms uniforms, const Sources sources) -> float4 {
    const float2 point = location.uv * location.extent;
    const float2 corner = uniforms.timing.yz * location.extent;
    const float2 diagonal = metal::mix(location.extent, -location.extent, uniforms.timing.yz);
    const float2 normal = diagonal * metal::fast::rsqrt(metal::max(metal::dot(diagonal, diagonal), 1e-5F));
    const float span = metal::dot(metal::abs(normal), location.extent);
    const float radius = metal::min(metal::max(uniforms.parameters.x, 0.5F), span * 0.5F);
    const float fold = metal::mix(-radius, span + M_PI_F * radius, uniforms.progress);
    const float along = metal::dot(point - corner, normal);
    const float d = fold - along;
    const float turn = metal::asin(metal::clamp(d / radius, 0.0F, 1.0F));
    const float2 front_uv = (point - normal * metal::max(radius * turn - d, 0.0F)) / location.extent;
    const float2 back_uv = (point - normal * (radius * (M_PI_F - turn) - d)) / location.extent;
    const bool back = d > 0.0F && d < radius && metal::all(back_uv == metal::saturate(back_uv));
    const bool front = d < radius && metal::all(front_uv == metal::saturate(front_uv));
    const float4 background = sources.to(location.uv);
    const float shadow = 2.0F * uniforms.parameters.y * sdf_analytic_shadow(metal::abs(d - radius), 0.25F * radius);
    const float4 under = background * float4(float3(1.0F - shadow), 1.0F);
    const float4 paper = [&] {
        const float4 sample = sources.from(back_uv);
        const float4 tinted = pair_over(premultiply(uniforms.tint, sample.a), sample);
        return tinted * float4(float3(0.56F + 0.44F * metal::sin(turn)), 1.0F);
    }();
    return back ? pair_over(paper, under) : front ? pair_over(sources.from(front_uv), under) : under;
}

template <typename Sources>
inline auto pair_tile_flip(const Pair_location location, const shader_paired_transition_uniforms uniforms, const Sources sources) -> float4 {
    const float2 count = metal::max(uniforms.parameters.xy, 1.0F);
    const float2 slot = metal::min(metal::floor(location.uv * count), count - 1.0F);
    const float2 center = (slot + 0.5F) / count;
    const float delay = uniforms.from_rect.w;
    const float p = metal::saturate((uniforms.progress - delay * pair_map(uniforms, center, sources.field)) / (1.0F - delay));
    const float2 direction = bearing(uniforms.parameters.z);
    const float2 local = (location.uv - center) * count;
    const float along = metal::dot(local, direction);
    const float facing = metal::cospi(p);
    const float depth = uniforms.parameters.w * metal::sinpi(p);
    const float divisor = metal::abs(facing) - along * depth;
    const float projected = along / metal::max(divisor, 1e-5F);
    const float2 unprojected = local * (1.0F + depth * projected) + direction * (projected - along * (1.0F + depth * projected));
    const float2 uv = center + metal::clamp(unprojected, -0.5F, 0.5F) / count;
    const bool visible = divisor > 0.0F && metal::all(metal::abs(unprojected) < 0.5F);
    const float shade = 0.65F + 0.35F * metal::abs(facing);
    const float4 color = (facing >= 0.0F ? sources.from(uv) : sources.to(uv)) * float4(float3(shade), 1.0F);
    return visible ? pair_over(color, premultiply(uniforms.ground)) : premultiply(uniforms.ground);
}

template <typename Sources>
inline auto pair_panel_fold(const Pair_location location, const shader_paired_transition_uniforms uniforms, const Sources sources) -> float4 {
    const float2 axis = metal::abs(bearing(uniforms.parameters.y));
    const float reach = metal::dot(axis, float2(1.0F));
    const float along = metal::dot(location.uv, axis) / reach;
    const float folds = metal::max(uniforms.parameters.x, 1.0F);
    const float p = uniforms.progress;
    const float facing = metal::cospi(0.5F * p);
    const float depth = uniforms.parameters.z * metal::sinpi(0.5F * p);
    const float center = (metal::min(metal::floor(along * folds), folds - 1.0F) + 0.5F) / folds;
    const float local = (along - center) * folds;
    const float alternating = metal::select(-1.0F, 1.0F, metal::fract(center * folds * 0.5F) < 0.5F);
    const float projection = facing - depth * alternating * local;
    const float unfolded = local / metal::max(projection, 1e-5F);
    const float2 uv = metal::saturate(location.uv + axis * ((metal::clamp(unfolded, -0.5F, 0.5F) - local) * reach / folds));
    const float shade = 1.0F - uniforms.parameters.w * (1.0F - facing) * (0.75F + 0.25F * alternating);
    const float4 target = sources.to(location.uv);
    const float4 panel = sources.from(uv) * float4(float3(shade), 1.0F) * (1.0F - p);
    return metal::abs(unfolded) < 0.5F && projection > 0.0F ? pair_over(panel, target * p) : target;
}

template <typename Endpoint, typename Apply>
static inline auto pair_transition(const float progress, const Endpoint endpoint, const Apply apply) -> float4 {
    return progress <= 0.0F ? endpoint(false) : progress >= 1.0F ? endpoint(true) : apply();
}

#endif
