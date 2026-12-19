#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "blur/blur.h"
#include "effect.h"
#include "graphics/effects/light.h"
#include "graphics/imaging/optics/flares.h"
#include "graphics/imaging/procedural/patterns.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"
#include "surface.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant metal::float2x2 eighth_turn(float2(M_SQRT1_2_F), float2(-M_SQRT1_2_F, M_SQRT1_2_F));

// --- [MODELS] --------------------------------------------------------------------------

static inline auto exposed(const float4 light, const shader_light_source source, const float coverage) -> float3 {
    const float peak = metal::max3(light.r, light.g, light.b);
    const float share = peak > 0.0F ? soft_knee(peak, source.threshold * light.a, source.knee * light.a) / peak : 0.0F;
    return light.rgb * (coverage * share);
}

static inline auto emitted(const float4 base, const float3 light) -> float4 {
    const float opacity = metal::saturate(metal::max3(light.r, light.g, light.b));
    return float4(base.rgb + light, metal::fma(1.0F - base.a, opacity, base.a));
}

static inline auto spread_source(const Layer_site at, const shader_light_source source, const float2 position) -> float3 {
    const half4 tap = at.clamped(position);
    const Coverage_place site{at.site.bounds, position, at.site.pixel, at.site.encoding, at.site.image};
    const float weight = covered(source.coverage, site, [&] { return tap; });
    return exposed(at.site.linear(tap), source, weight);
}

struct Bloom {
    shader_bloom record;

    auto operator()(const Layer_site at) const -> half4 {
        const float inv_taps = 1.0F / record.taps;
        const auto gather = [&](const float2 heading, const float index) {
            const float unit_r = metal::fast::sqrt((index + 0.5F) * inv_taps);
            const float3 tap = spread_source(at, record.source, at.site.position + heading * (record.radius * unit_r));
            return float4(tap, 1.0F) * metal::fast::exp(-record.falloff * unit_r);
        };
        const auto glow = [&] {
            const float4 bloom = radial_sum(float4(0.0F), dithered_bearing(at.site.position), math_golden_angle, record.taps, gather);
            const float3 local = spread_source(at, record.source, at.site.position);
            const float3 color = at.site.linear(at.site.colors[0U]).rgb;
            const float4 base = at.site.linear(at.center());
            const float3 halo = (bloom.rgb / metal::max(bloom.a, FLT_MIN) * color - local) / (1.0F + record.core);
            return at.site.shown(float4(base.rgb + halo * record.intensity, base.a));
        };
        return record.intensity > 0.0F && record.radius > 0.0F ? glow() : at.center();
    }
};

struct Halation {
    shader_halation record;

    auto operator()(const Layer_site at) const -> half4 {
        const auto layer = [&](const uint channel) {
            const float share = record.layers[channel];
            const float radius = record.radius * share;
            const auto tap = [&](const float2 point, const float weight) { return metal::float2x4(float4(spread_source(at, record.source, point)[channel] * weight), float4(weight)); };
            return radius > 0.0F ? blur_spiral(tap, Blur_footprint{at.site.position, radius, record.taps, 1.0F / 3.0F, 1.0F}).x * share : 0.0F;
        };
        const auto illuminated = [&] {
            const float3 color = at.site.linear(at.site.colors[0U]).rgb;
            return at.site.shown(emitted(at.site.linear(at.center()), float3(layer(0U), layer(1U), layer(2U)) * color * record.strength));
        };
        return record.strength > 0.0F && record.radius > 0.0F ? illuminated() : at.center();
    }
};

struct Flare_colors {
    const device float4* colors;

    auto read(const uint2 index) const -> float4 { return colors[index.x]; }
};

struct Lens_flare {
    shader_lens_flare record;

    auto operator()(const Site at) const -> half4 {
        const float2 extent = at.extent() / at.pixel;
        const float side = metal::min(extent.x, extent.y);
        const float unit = 1.0F / side;
        const metal_noise_source_parameters streaks{1.0F, 1.0F, 0.0F, 0.0F, 0.0F, {2.0F, 0.563F, 2.0F}, 0.0F, 3, metal_noise_basis_code_perlin, {metal_fractal_code_fbm, 0.0F, 1.0F}, {}, {}, {}, {}};
        const Flare_layer lens{
            {{}, {}, packed_float2(record.origin * extent), 0U},
            streaks,
            record.iris,
            {as_type<int>(record.seed), 0U, metal_seed_stream_lens_flare},
            {as_type<int>(record.seed), 1U, metal_seed_stream_lens_flare},
            {{packed_float2(unit, 0.0F), packed_float2(0.0F, -unit), packed_float2(-0.5F * extent.x * unit, 0.5F * extent.y * unit)}},
            record.spectra,
            record.hotspot_gain,
            record.hotspot_radius,
            metal::max(record.hotspot_radius * side * record.hotspot_softness, 1.0F),
            record.starburst_gain,
            record.starburst_length,
            record.starburst_density,
            record.starburst_sharpness,
            record.shimmer,
            record.bar_gain,
            record.bar_length,
            record.bar_width * side,
            packed_float2(record.bar_direction),
            record.ring_gain,
            record.ring_radius,
            record.ring_width,
            metal::max(record.ring_width * side, 1.0F),
            record.ring_magnification,
            record.ghost_gain,
            record.ghost_radius * side,
            record.ghost_span.x,
            record.ghost_span.y,
            record.ghost_variation,
            record.ghost_softness,
            record.ghosts,
            record.fringe,
            record.bar_falloff,
            record.ghost_spacing
        };
        const float4 primary = unpremultiply(at.linear(at.colors[0U]));
        const float4 ghost_tint = unpremultiply(at.linear(at.colors[1U]));
        const Flare_colors colors{at.items<float4>()};
        const auto spectrum = [&](const Flare_ramp ramp, const float t) -> float4 {
            const float4 tint = ramp.first == record.spectra.ghosts.first ? ghost_tint : primary;
            const float4 light = ramp_sample(colors, ramp.first, ramp.count, ramp.offset, t);
            return float4(light.rgb * tint.rgb, tint.a);
        };
        const float3 lit = flare_light(lens, float3(at.uv() * extent, side), spectrum).rgb * record.intensity;
        return at.shown(emitted(at.linear(at.color), lit));
    }
};

template <typename Tap>
static inline auto shaft_light(const shader_god_rays record, const float4 viewport, const Tap tap) -> float3 {
    const float2 start = viewport.xy;
    const float2 origin = metal::mix(start, record.origin * viewport.zw, record.density);
    const uint steps = record.steps > 0U ? metal::max(record.steps, 32U) : 0U;
    const Ray_march ray{
        {{}, {}, packed_float2(origin), 0U}, {0, 0U, metal_seed_stream_light_rays}, metal::fast::length(origin - start), 0.0F, record.weight, record.falloff - metal::fast::log2(record.decay), steps
    };
    return ray_light(ray, start, tap).rgb;
}

struct God_rays {
    shader_god_rays record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 extent = at.site.extent() / at.site.pixel;
        const float2 start = at.site.uv() * extent;
        const auto lit = [&] {
            const auto tap = [&](const float2 position) {
                const float2 point = at.site.bounds.xy + position * at.site.pixel;
                return swiftui_contains(point, at.site.bounds) ? spread_source(at, record.source, point) : float3(0.0F);
            };
            const float3 gathered = shaft_light(record, float4(start, extent), tap);
            const float3 color = at.site.linear(at.site.colors[0U]).rgb;
            return at.site.shown(emitted(at.site.linear(at.center()), color * gathered));
        };
        return record.weight > 0.0F ? lit() : at.center();
    }
};

struct Rim_light {
    shader_rim_light record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 center = at.center();
        const auto rimmed = [&] {
            const auto alpha = [&](const float2 offset) { return float(at.tap(offset).a); };
            const float2 grad = -central_difference(alpha, float2(0.0F), record.width);
            const float edge = metal::saturate(metal::fast::length(grad));
            const float facing = metal::saturate(metal::dot(safe_normalize(grad), record.facing));
            const float rim = metal::saturate(0.5F + 0.5F * erfinv(metal::clamp(metal::fma(edge, 1.9F, -0.95F), -0.98F, 0.98F))) * facing;
            return screen_surface(center, half3(at.site.straight(0U).rgb) * half(rim * record.intensity));
        };
        return center.a < 1e-4H ? center : rimmed();
    }
};

struct Layer_styles {
    shader_layer_styles record;

    auto enabled(const shader_layer_effect_flags flags) const -> bool { return (record.flags & flags) != 0U; }

    auto operator()(const Layer_site at) const -> half4 {
        const half4 center = at.center();
        const half inside = center.a;
        const auto alpha = [&](const float2 offset) { return at.tap(offset).a; };
        const auto ring = [&](const float2 offset, const float radius) {
            const float2 x = float2(radius, 0.0F);
            return half4(alpha(offset + x.xy), alpha(offset - x.xy), alpha(offset + x.yx), alpha(offset - x.yx));
        };
        const auto coverage = [&](const float2 offset, const float radius) {
            const auto tap = [&](const float2 point, const float weight) { return metal::float2x4(float4(float(at.sample(point).a) * weight), float4(weight)); };
            return radius > 0.0F ? half(blur_spiral(tap, Blur_footprint{at.site.position + offset, radius, 12.0F, 1.0F / 3.0F, 1.0F}).x) : alpha(offset);
        };
        const auto edge = [&](const float radius) {
            const half4 samples = ring(float2(0.0F), radius);
            return half2(metal::max(metal::max(samples.x, samples.y), metal::max(samples.z, samples.w)), metal::min(metal::min(samples.x, samples.y), metal::min(samples.z, samples.w)));
        };
        const auto profile = [](const half amount, const float falloff) { return half(layer_coverage_falloff(float(amount), falloff)); };
        const half4 drop = enabled(shader_layer_effect_flags_drop_shadow) && inside < 1.0H
                               ? at.site.colors[0] * profile(coverage(-record.drop_shadow_offset, record.drop_shadow_radius), record.drop_shadow_falloff)
                               : half4(0.0H);
        const half4 outer = enabled(shader_layer_effect_flags_outer_glow) && inside < 1.0H
                                ? at.site.colors[2] * profile(metal::saturate(2.0H * (coverage(float2(0.0F), record.outer_glow_radius) - inside)), record.outer_glow_falloff)
                                : half4(0.0H);
        const auto details = [&] {
            const bool has_inner_shadow = enabled(shader_layer_effect_flags_inner_shadow);
            const bool has_satin = enabled(shader_layer_effect_flags_satin);
            const half shifted = has_inner_shadow || has_satin ? coverage(-record.inner_shadow_offset, record.inner_shadow_radius) : 0.0H;
            const half4 inset = has_inner_shadow ? at.site.colors[1] * profile(1.0H - shifted, record.inner_shadow_falloff) : half4(0.0H);
            const half4 satin =
                has_satin ? at.site.colors[1] * profile(metal::abs(shifted - coverage(record.inner_shadow_offset, record.inner_shadow_radius)), record.inner_shadow_falloff) : half4(0.0H);
            const half4 glow = enabled(shader_layer_effect_flags_inner_glow)
                                   ? at.site.colors[3] * profile(metal::saturate(2.0H * (inside - coverage(float2(0.0F), record.inner_glow_radius))), record.inner_glow_falloff)
                                   : half4(0.0H);
            const auto raised = [&] {
                const float2 axis = record.bevel_depth * record.facing;
                const half lighting = alpha(-axis) - alpha(axis);
                return at.site.colors[lighting >= 0.0H ? 5U : 6U] * profile(metal::abs(lighting), record.bevel_falloff);
            };
            const half4 bevel = enabled(shader_layer_effect_flags_bevel) ? raised() : half4(0.0H);
            const half4 lit = blend_normal_premul(blend_normal_premul(blend_normal_premul(inset, glow), satin), bevel);
            return half4(lit.rgb * inside + center.rgb * (1.0H - lit.a), inside);
        };
        const auto outline = [&] {
            const half2 reach = edge(record.stroke_width * (record.stroke_position == shader_stroke_position_center ? 0.5F : 1.0F));
            const half outer_stroke = record.stroke_position == shader_stroke_position_inside ? 0.0H : metal::max(reach.x - inside, 0.0H);
            const half inner_stroke = record.stroke_position == shader_stroke_position_outside ? 0.0H : metal::max(inside - reach.y, 0.0H);
            return at.site.colors[4] * metal::saturate(outer_stroke + inner_stroke);
        };
        const half4 styled = blend_normal_premul(blend_normal_premul(drop, outer), inside > 0.0H ? details() : center);
        return enabled(shader_layer_effect_flags_stroke) ? blend_normal_premul(styled, outline()) : styled;
    }
};

struct Backlit_tile {
    shader_backlit_tile record;

    auto operator()(const Site at) const -> half4 {
        const float2 half_size = at.half_size();
        const float radius = metal::max(record.radius, metal::min(half_size.x, half_size.y) * record.rounding);
        const float2 point = at.centered();
        const auto shape = [&](const float2 site) { return sdf_continuous_squircle(site, half_size * record.fill, radius); };
        const float d = shape(point);
        const float proximity = metal::max(d, 0.0F) / record.falloff;
        const float glow = metal::fast::exp(-0.5F * proximity * proximity) * record.strength;
        const float bevel = metal::saturate(0.5F + 0.5F * metal::dot(safe_normalize(central_difference(shape, point, at.pixel)), record.facing));
        const half4 tile = at.colors[1] * half(sdf_aa_fill(d, at.pixel));
        const half4 lit = screen_emission(tile, at.colors[0].rgb * half(glow + sdf_aa_stroke(d, at.pixel, at.pixel) * bevel));
        return blend_normal_premul(lit, at.color);
    }
};

struct Ambient_wash {
    shader_ambient_wash record;

    auto operator()(const Site at) const -> half4 {
        const auto site = [&](const uint i) { return i == 0U ? record.first : record.second; };
        const auto lab = [&](const uint i) {
            const float4 linear = unpremultiply(at.linear(at.colors[i]));
            return float4(rgb_to_oklab(linear.rgb), linear.a);
        };
        const float4 first = lab(0U);
        const float4 second = lab(1U);
        const auto polar = [](const float4 light) { return float4(light.x, metal::fast::length(light.yz), metal::precise::atan2(light.z, light.y), light.a); };
        const float4 primary = polar(first);
        const float4 alternate = polar(second);
        const auto color = [&](const uint i) {
            const float turn = alternate.z - primary.z;
            return i == 0U ? float4(primary.xy, 0.0F, primary.w) : float4(alternate.xy, turn - math_tau * metal::rint(turn / math_tau), alternate.w);
        };
        const float2 aspect = at.extent() / metal::min(at.extent().x, at.extent().y);
        const float4 wash = color_field_shade(at.uv(), aspect, record.falloff, primary.z, 0.0F, 2U, site, color);
        return at.shown(blend_normal_premul(at.linear(at.color), premultiply(wash, record.opacity)));
    }
};

struct Radiance {
    shader_radiance record;

    auto operator()(const Layer_site at) const -> half4 {
        const auto marched = [&](const auto& self, const float2 ray, const uint step) -> float3 {
            constexpr uint steps = 4U;
            const float dist = float(step) / float(steps) * record.reach;
            const half4 tap = at.tap(ray * dist);
            const float excess = float(rec709_luma(tap.rgb)) - record.threshold;
            const bool lit = excess > 0.0F && tap.a > 0.05H;
            const float3 light = lit ? float3(tap.rgb) * (excess * metal::fast::exp(-record.falloff * dist)) : float3(0.0F);
            return lit || step == steps ? light : self(self, ray, step + 1U);
        };
        const auto traced = [&](const float2 ray, const float) { return marched(marched, ray, 1U); };
        const float count = float(record.rays);
        const float3 gathered = radial_sum(float3(0.0F), dithered_bearing(at.site.position), math_tau / count, count, traced) / count;
        return screen_emission(at.center(), half3(gathered * record.intensity));
    }
};

struct Indirect_light {
    shader_indirect_light record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 base = at.center();
        const float base_luma = float(rec709_luma(base.rgb));
        const float2 heading = dithered_bearing(at.site.position) * record.radius;
        const float falloff = metal::fast::exp(-record.falloff * record.radius);
        const auto traced = [&](const float2 ray) {
            const half4 tap = at.tap(ray);
            const float rise = float(rec709_luma(tap.rgb)) - base_luma;
            return float4(float3(tap.rgb) * metal::max(rise, 0.0F) * falloff, metal::saturate(float(tap.a) - float(base.a) - rise * 0.5F));
        };
        const auto gathered = [&](const auto... axis) { return (... + (traced(axis) + traced(-axis))) / float(2U * sizeof...(axis)); };
        const float2 tilted = eighth_turn * heading;
        const float4 light = gathered(heading, tilted, float2(-heading.y, heading.x), float2(-tilted.y, tilted.x));
        const half4 occluded = half4(base.rgb * half(metal::saturate(1.0F - light.a * record.occlusion)), base.a);
        return screen_surface(occluded, half3(light.rgb * record.bounce));
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void lighting_source(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    const metal::texture2d<half> mask [[texture(2)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant shader_light_source& source [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height()) * frame.pixel;
    const float4 stored = picture.read(pixel);
    const float weight = covered(source.coverage, {float4(0.0F, 0.0F, extent), (float2(pixel) + 0.5F) * frame.pixel, frame.pixel, frame.encoding, mask}, [&] { return stored; });
    const float3 light = exposed(display_decoded_premultiplied(stored, frame.encoding), source, weight);
    const float opacity = source.opacity * metal::saturate(metal::max3(light.r, light.g, light.b));
    output.write(float4(light, opacity), pixel);
}

[[kernel]] void lighting_join(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    const metal::texture2d<float, metal::access::read> glow [[texture(2)]],
    const metal::texture2d<float, metal::access::read> core [[texture(3)]],
    const metal::texture2d<float, metal::access::read> green [[texture(4)]],
    const metal::texture2d<float, metal::access::read> blue [[texture(5)]],
    constant shader_light_join& join [[buffer(0)]],
    constant float4& tint [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const float4 base = display_decoded_premultiplied(picture.read(pixel), join.source);
    const float4 spread = glow.read(pixel);
    const float3 layers(spread.r, metal::is_null_texture(green) ? spread.g : green.read(pixel).g, metal::is_null_texture(blue) ? spread.b : blue.read(pixel).b);
    const bool redistributes = join.core > 0.0F;
    const float3 light = redistributes ? layers - join.core * core.read(pixel).rgb : metal::max(layers, 0.0F);
    const float occlusion = metal::saturate(1.0F - spread.a * join.occlusion);
    const float3 response = light * tint.rgb * (tint.a * join.intensity);
    const float4 lit = redistributes ? float4(base.rgb + response, base.a) : emitted(float4(base.rgb * occlusion, base.a), response);
    output.write(display_encoded_premultiplied(lit, join.destination), pixel);
}

[[kernel]] void lighting_shafts(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    const metal::texture2d<float, metal::access::sample> source [[texture(2)]],
    constant shader_god_rays& record [[buffer(0)]],
    constant metal_display_encoding& source_encoding [[buffer(1)]],
    constant metal_display_encoding& output_encoding [[buffer(2)]],
    constant float4& tint [[buffer(3)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler light(metal::coord::pixel, metal::address::clamp_to_zero, metal::filter::linear);
    const float4 base = display_decoded_premultiplied(picture.read(pixel), source_encoding);
    const float2 extent = float2(output.get_width(), output.get_height());
    const auto tap = [&](const float2 point) { return source.sample(light, point).rgb; };
    const float3 rays = shaft_light(record, float4(float2(pixel) + 0.5F, extent), tap);
    output.write(display_encoded_premultiplied(emitted(base, rays * tint.rgb * tint.a), output_encoding), pixel);
}

INSTANTIATE_EFFECT("bloom", layer_effect, Bloom);
INSTANTIATE_KERNEL("image_bloom", image_effect, Bloom);
INSTANTIATE_EFFECT("halation", layer_effect, Halation);
INSTANTIATE_KERNEL("image_halation", image_effect, Halation);
INSTANTIATE_EFFECT("lens_flare", color_effect, Lens_flare);
INSTANTIATE_KERNEL("image_lens_flare", image_effect, Lens_flare);
INSTANTIATE_EFFECT("god_rays", layer_effect, God_rays);
INSTANTIATE_KERNEL("image_god_rays", image_effect, God_rays);
INSTANTIATE_EFFECT("rim_light", layer_effect, Rim_light);
INSTANTIATE_KERNEL("image_rim_light", image_effect, Rim_light);
INSTANTIATE_EFFECT("layer_styles", layer_effect, Layer_styles);
INSTANTIATE_EFFECT("backlit_tile", color_effect, Backlit_tile);
INSTANTIATE_KERNEL("image_backlit_tile", image_effect, Backlit_tile);
INSTANTIATE_EFFECT("ambient_wash", color_effect, Ambient_wash);
INSTANTIATE_KERNEL("image_ambient_wash", image_effect, Ambient_wash);
INSTANTIATE_EFFECT("radiance", layer_effect, Radiance);
INSTANTIATE_KERNEL("image_radiance", image_effect, Radiance);
INSTANTIATE_EFFECT("indirect_light", layer_effect, Indirect_light);
INSTANTIATE_KERNEL("image_indirect_light", image_effect, Indirect_light);
