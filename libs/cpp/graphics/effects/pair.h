#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/blend.h"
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PIXELS]

static inline auto pair_decoded(const float4 pixel, const shader_transition_pixels stored) -> float4 {
    const float4 covered = float4(pixel.rgb, stored.alpha == shader_transition_alpha_opaque ? 1.0F : pixel.a);
    return stored.alpha == shader_transition_alpha_premultiplied ? display_decoded_premultiplied(covered, stored.encoding)
                                                                 : premultiply(float4(display_decoded(covered.rgb, stored.encoding), covered.a));
}

static inline auto pair_encoded(const float4 pixel, const shader_transition_pixels stored) -> float4 {
    const bool opaque = stored.alpha == shader_transition_alpha_opaque;
    return stored.alpha == shader_transition_alpha_premultiplied ? display_encoded_premultiplied(pixel, stored.encoding)
                                                                 : float4(display_encoded(opaque ? pixel.rgb : unpremultiply(pixel).rgb, stored.encoding), opaque ? 1.0F : pixel.a);
}

static inline auto pair_texture_extent(const metal::texture2d<float> texture) -> float2 { return metal::is_null_texture(texture) ? float2(0.0F) : float2(texture_extent(texture)); }

static inline auto pair_texture_sample(const metal::texture2d<float> texture, const float2 uv, const shader_transition_pixels stored = {}, const bool manual_filter = false) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const bool nonlinear = transferred(stored.encoding) || stored.alpha == shader_transition_alpha_straight;
    const auto decoded = [stored](const float4 pixel) { return pair_decoded(pixel, stored); };
    return metal::is_null_texture(texture) ? float4(0.0F)
           : manual_filter || nonlinear    ? bilinear(texture, uv * pair_texture_extent(texture), rasm_metal_wrap_mode_code_clamp, rasm_metal_wrap_mode_code_clamp, float2(0.0F), decoded)
                                           : decoded(texture.sample(linear, uv));
}

static inline auto pair_texture_endpoint(
    const metal::texture2d<float> image, const float2 extent, const uint2 at, const shader_transition_pixels input, const shader_transition_pixels output, const bool manual_filter = false) -> float4 {
    const auto aligned = [&] {
        const float4 texel = image.read(at);
        const bool preserve = input.encoding == output.encoding && input.alpha == output.alpha && output.alpha != shader_transition_alpha_opaque;
        return preserve ? texel : pair_encoded(pair_decoded(texel, input), output);
    };
    return metal::all(pair_texture_extent(image) == extent) ? aligned() : pair_encoded(pair_texture_sample(image, (float2(at) + 0.5F) / extent, input, manual_filter), output);
}

// --- [GEOMETRY]

static inline auto pair_edge_envelope(const float2 uv, const float2 reach) -> float {
    const float2 inset = metal::min(uv, 1.0F - uv);
    return metal::saturate(metal::min(inset.x / metal::max(reach.x, 1e-5F), inset.y / metal::max(reach.y, 1e-5F)));
}

static inline auto pair_aspect_fill(const float2 uv, const float2 source, const float2 destination) -> float2 {
    const float2 fit = destination / metal::max(source, 1e-5F);
    return 0.5F + (uv - 0.5F) * (fit / metal::max(metal::max(fit.x, fit.y), 1e-5F));
}

static inline auto pair_field_angle(const float2 local, const float angle) -> float { return metal::fract(metal::precise::atan2(local.y, local.x) / math_tau - angle / math_tau + 1.0F); }

template <typename Sources>
static inline auto pair_map(const shader_transition_map map, const float2 uv, const Sources sources) -> float {
    const auto line = [&]() __attribute__((always_inline)) {
        const float2 direction = bearing(map.angle);
        return 0.5F + metal::dot(uv - 0.5F, direction) / metal::dot(metal::abs(direction), float2(1.0F));
    };
    const auto value = [&]() __attribute__((always_inline)) -> float {
        switch (map.kind) {
        case shader_transition_map_kind_direction:
            return line();
        case shader_transition_map_kind_radial:
            return metal::fast::length(uv - map.origin) / metal::max(metal::length(metal::max(map.origin, 1.0F - map.origin)), 1e-5F);
        case shader_transition_map_kind_clock:
            return pair_field_angle(uv - map.origin, map.angle);
        case shader_transition_map_kind_blinds:
            return metal::fract(line() * map.frequency);
        case shader_transition_map_kind_grid:
            return 2.0F * metal::fast::length(metal::fract(uv * map.frequency) - 0.5F) * M_SQRT1_2_F;
        case shader_transition_map_kind_noise:
            return 0.5F + 0.5F * gradient_noise(uv * map.frequency, map.seed);
        case shader_transition_map_kind_sampled:
            return sources.field(uv).x;
        }
    };
    return metal::saturate(value());
}

template <typename Sources>
static inline auto pair_mix(const thread Sources& sources, const float2 from, const float2 to, const float weight) -> float4 {
    return metal::mix(weight < 1.0F ? sources.from(from) : float4(0.0F), weight > 0.0F ? sources.to(to) : float4(0.0F), weight);
}

template <typename Sources>
static inline auto paired(const shader_linear_crossfade fade, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float4 from = sources.from(location.uv);
    const float4 to = sources.to(location.uv);
    const float highlights = metal::saturate(straight_luma(from));
    const float speed = 1.0F + 3.0F * fade.highlight_weight * highlights;
    return metal::mix(from, to, metal::fast::powr(progress, speed));
}

template <typename Sources>
static inline auto paired(const shader_map_wipe wipe, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float value = pair_map(wipe.map, location.uv, sources);
    const float span = metal::max(wipe.softness, wipe.edge);
    const float lead = metal::mix(-span, 1.0F + span, progress);
    const float d = lead - (wipe.inverted == 0U ? value : 1.0F - value);
    const float alpha = wipe.softness > 0.0F ? metal::smoothstep(-wipe.softness, wipe.softness, d) : float(d >= 0.0F);
    const float rim = wipe.edge > 0.0F ? 1.0F - metal::smoothstep(0.0F, wipe.edge, metal::abs(d)) : 0.0F;
    const float4 gradient = metal::mix(wipe.leading, wipe.trailing, wipe.edge > 0.0F ? metal::saturate(d / (2.0F * wipe.edge) + 0.5F) : 0.5F);
    return blend_normal_premul(pair_mix(sources, location.uv, location.uv, alpha), premultiply(gradient, rim));
}

template <typename Sources>
static inline auto paired(const shader_container_morph morph, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float4 rectangle = metal::mix(morph.from_rect, morph.to_rect, progress);
    const float2 extent = metal::max(rectangle.zw * location.extent, 1e-4F);
    const float2 local = (location.uv - rectangle.xy) * location.extent;
    const float radius = metal::mix(morph.from_radius, morph.to_radius, progress);
    const float distance = sdf_continuous_squircle(local - 0.5F * extent, 0.5F * extent, radius);
    const float coverage = sdf_aa_fill(distance, metal::max(morph.pixel_length, 0.25F));
    const float shadow = morph.shadow_feather > 0.0F ? sdf_analytic_shadow(distance, morph.shadow_feather) * (location.to_extent.x == 0.0F ? 1.0F - progress : 1.0F) : 0.0F;
    const float2 uv = metal::saturate(local / extent);
    const float overlap = metal::max(0.002F, morph.overlap);
    const float weight = metal::smoothstep(0.5F - 0.5F * overlap, 0.5F + 0.5F * overlap, progress);
    const float4 color = coverage > 0.0F ? pair_mix(sources, pair_aspect_fill(uv, location.from_extent, extent), pair_aspect_fill(uv, location.to_extent, extent), weight) * coverage : float4(0.0F);
    return blend_normal_premul(premultiply(morph.shadow, shadow), color);
}

template <typename Sources>
static inline auto paired(const shader_displace_crossfade fade, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float2 uv = location.uv;
    const float radius = fade.blur_radius / metal::min(location.extent.x, location.extent.y);
    const auto luma = [&](const float2 at) { return straight_luma(metal::mix(sources.from(metal::saturate(at)), sources.to(metal::saturate(at)), 0.5F)); };
    const auto blurred = [&] {
        const float2 dx = float2(radius, 0.0F);
        const float2 dy = dx.yx;
        return float2(luma(uv + dx) - luma(uv - dx), luma(uv + dy) - luma(uv - dy));
    };
    const auto noise = [&] {
        const float2 coordinate = uv * fade.frequency;
        return float2(gradient_noise(coordinate, fade.seed), gradient_noise(coordinate + 9.7F, fade.seed + 1U));
    };
    const auto vector = [&]() __attribute__((always_inline)) -> float2 {
        switch (fade.displacement) {
        case shader_transition_displacement_noise:
            return noise();
        case shader_transition_displacement_luminance:
            return blurred();
        case shader_transition_displacement_sampled:
            return sources.field(uv).xy;
        }
    };
    const float2 reach = float2(fade.reach) / location.extent;
    const float2 offset = rotation(fade.angle) * metal::clamp(vector(), -1.0F, 1.0F) * reach * pair_edge_envelope(uv, reach);
    return pair_mix(sources, uv + offset * progress, uv - offset * (1.0F - progress), progress);
}

template <typename Step>
static inline auto pair_tap_average(const uint taps, const float phase, const Step sample) -> float4 {
    const auto gather = [&](const auto& self, const uint i, const float4 sum)
                            __attribute__((always_inline)) -> float4 { return i < taps ? self(self, i + 1U, sum + sample((float(i) + phase) / float(taps) - 0.5F)) : sum; };
    return gather(gather, 0U, float4(0.0F)) / float(taps);
}

static inline auto pair_sample_phase(const Pair_location location, const uint seed) -> float { return unit_draws(pcg(uint3(uint2(metal::floor(location.uv * location.extent)), seed))).x; }

template <typename Sources>
static inline auto paired(const shader_cross_zoom zoom, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float eased = metal::smoothstep(0.0F, 1.0F, progress);
    const float2 delta = location.uv - zoom.center;
    const float envelope = metal::sinpi(progress);
    const float scale = 1.0F / (1.0F + zoom.strength * envelope);
    const float blur = (1.0F - scale) * envelope;
    return pair_tap_average(zoom.taps, pair_sample_phase(location, zoom.seed), [&](const float phase) {
        return pair_mix(sources, zoom.center + delta * (scale + blur * phase), zoom.center + delta * (scale - blur * phase), eased);
    });
}

static inline auto pair_mirror(const float2 uv) -> float2 { return 1.0F - metal::abs(2.0F * metal::fract(uv * 0.5F) - 1.0F); }

template <typename Sources>
static inline auto paired(const shader_whip_pan pan, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float eased = metal::smoothstep(0.0F, 1.0F, progress);
    const float2 travel = bearing(pan.angle) * pan.distance / location.extent;
    const float blur = 6.0F * progress * (1.0F - progress) * pan.blur;
    return pair_tap_average(pan.taps, pair_sample_phase(location, pan.seed), [&](const float phase) {
        const float2 uv = location.uv + phase * blur * travel;
        return pair_mix(sources, pair_mirror(uv + travel * eased), pair_mirror(uv - travel * (1.0F - eased)), eased);
    });
}

template <typename Sources>
static inline auto paired(const shader_page_curl page, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float2 point = location.uv * location.extent;
    const float2 corner = page.corner * location.extent;
    const float2 diagonal = metal::mix(location.extent, -location.extent, page.corner);
    const float2 normal = diagonal * metal::fast::rsqrt(metal::max(metal::dot(diagonal, diagonal), 1e-5F));
    const float span = metal::dot(metal::abs(normal), location.extent);
    const float radius = metal::min(page.radius, span * 0.5F);
    const float fold = metal::mix(-radius, span + M_PI_F * radius, progress);
    const float along = metal::dot(point - corner, normal);
    const float d = fold - along;
    const float turn = metal::asin(metal::clamp(d / radius, 0.0F, 1.0F));
    const float2 front_uv = (point - normal * metal::max(radius * turn - d, 0.0F)) / location.extent;
    const float2 back_uv = (point - normal * (radius * (M_PI_F - turn) - d)) / location.extent;
    const bool back = d > 0.0F && d < radius && metal::all(back_uv == metal::saturate(back_uv));
    const bool front = d < radius && metal::all(front_uv == metal::saturate(front_uv));
    const float shadow = 2.0F * page.shadow * sdf_analytic_shadow(metal::abs(d - radius), 0.25F * radius);
    const float4 under = sources.to(location.uv) * float4(float3(1.0F - shadow), 1.0F);
    const float4 sheet = back || front ? sources.from(back ? back_uv : front_uv) : float4(0.0F);
    const float4 paper = blend_normal_premul(sheet, premultiply(page.back, sheet.a)) * float4(float3(0.56F + 0.44F * metal::saturate(d / radius)), 1.0F);
    return blend_normal_premul(under, back ? paper : sheet);
}

template <typename Sources>
static inline auto paired(const shader_tile_flip flip, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float2 slot = metal::min(metal::floor(location.uv * flip.count), flip.count - 1.0F);
    const float2 center = (slot + 0.5F) / flip.count;
    const float p = metal::saturate((progress - flip.delay * pair_map(flip.map, center, sources)) / (1.0F - flip.delay));
    const float2 direction = bearing(flip.angle);
    const float2 local = (location.uv - center) * flip.count;
    const float along = metal::dot(local, direction);
    const float facing = metal::cospi(p);
    const float depth = flip.perspective * metal::sinpi(p);
    const float divisor = metal::abs(facing) - along * depth;
    const float projected = along / metal::max(divisor, 1e-5F);
    const float2 unprojected = local * (1.0F + depth * projected) + direction * (projected - along * (1.0F + depth * projected));
    const float2 uv = center + metal::clamp(unprojected, -0.5F, 0.5F) / flip.count;
    const bool visible = divisor > 0.0F && metal::all(metal::abs(unprojected) < 0.5F);
    const float4 tile = !visible ? float4(0.0F) : facing >= 0.0F ? sources.from(uv) : sources.to(uv);
    return blend_normal_premul(premultiply(flip.ground), tile * float4(float3(0.65F + 0.35F * metal::abs(facing)), 1.0F));
}

template <typename Sources>
static inline auto paired(const shader_panel_fold fold, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float2 axis = metal::abs(bearing(fold.angle));
    const float reach = metal::dot(axis, float2(1.0F));
    const float along = metal::dot(location.uv, axis) / reach;
    const float facing = metal::cospi(0.5F * progress);
    const float depth = fold.depth * metal::sinpi(0.5F * progress);
    const float center = (metal::min(metal::floor(along * fold.folds), fold.folds - 1.0F) + 0.5F) / fold.folds;
    const float local = (along - center) * fold.folds;
    const float alternating = metal::select(-1.0F, 1.0F, metal::fract(center * fold.folds * 0.5F) < 0.5F);
    const float projection = facing - depth * alternating * local;
    const float unfolded = local / metal::max(projection, 1e-5F);
    const float2 uv = metal::saturate(location.uv + axis * ((metal::clamp(unfolded, -0.5F, 0.5F) - local) * reach / fold.folds));
    const float shade = 1.0F - fold.shade * (1.0F - facing) * (0.75F + 0.25F * alternating);
    const float4 target = sources.to(location.uv);
    const bool covered = metal::abs(unfolded) < 0.5F && projection > 0.0F;
    return covered ? blend_normal_premul(target * progress, sources.from(uv) * float4(float3(shade), 1.0F) * (1.0F - progress)) : target;
}

template <typename Endpoint, typename Apply>
static inline auto pair_transition(const float progress, const Endpoint endpoint, const Apply apply) -> float4 {
    return progress <= 0.0F ? endpoint(false) : progress >= 1.0F ? endpoint(true) : apply();
}

#endif
