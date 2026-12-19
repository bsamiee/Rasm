#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/color.h"
#include "graphics/imaging/color/gamuts.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/luts.h"
#include "graphics/imaging/color/tone.h"
#include "graphics/imaging/optics/vignette.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Grade>
static inline auto graded(const Site at, const bool linear, const Grade grade) -> half4 {
    const auto encoding = linear && transferred(at.encoding) ? (wide_gamut(at.encoding) ? metal_display_encoding_linear_display_p3 : metal_display_encoding_linear_srgb) : at.encoding;
    return map_straight(at.color, [&](const half3 rgb) { return display_encoded(grade(display_decoded(float3(rgb), encoding)), encoding); });
}

template <typename Step>
static inline auto in_grade_space(const Site at, const shader_cdl_space space, const Step step) -> half4 {
    switch (space) {
    case shader_cdl_space_agx_log:
        return graded(at, false, [&](const float3 rgb) { return agx_log<true>(step(agx_log<false>(rgb))); });
    case shader_cdl_space_linear:
        return graded(at, false, step);
    case shader_cdl_space_signal:
        return map_straight(at.color, [&](const half3 rgb) { return step(float3(rgb)); });
    }
}

static inline auto linear_hsy_style() -> Grading_style_parameters { return {.saturation_scale = 1.4F, .style = grading_style_code_linear, .encoding = {}}; }

static inline auto hue_window(const float hue, const float width, const float softness, const Grading_style_parameters style) -> Hue_weight_parameters {
    constexpr float unbounded = metal::numeric_limits<float>::infinity();
    return {packed_float3(hue, 0.0F, 0.0F), packed_float3(width, unbounded, unbounded), packed_float3(softness, 0.0F, 0.0F), style, packed_float3(rec709_luma_weights)};
}

static inline auto tint_mixed(const float3 from, const float3 to, const float amount, const bool wide) -> float3 {
    const auto unclamped = [&] {
        const float3 start = rgb_to_oklab(from);
        const float3 end = rgb_to_oklab(to);
        const float2 chroma = metal::fast::sqrt(float2(metal::length_squared(start.yz), metal::length_squared(end.yz)));
        const float reach = metal::mix(chroma.x, chroma.y, amount);
        const auto hue = [&] {
            const float sweep = metal::precise::atan2(start.y * end.z - start.z * end.y, metal::dot(start.yz, end.yz));
            return rotation(sweep * safe_div(amount * chroma.y, reach)) * (start.yz / chroma.x);
        };
        const float2 axis = chroma.x == 0.0F ? safe_normalize(end.yz) : chroma.y == 0.0F ? start.yz / chroma.x : hue();
        return oklab_to_rgb(float3(metal::mix(start.x, end.x, amount), reach * axis));
    };
    return amount == 0.0F ? from : amount == 1.0F ? to : wide ? unclamped() : perceptual_mix(float4(from, 1.0F), float4(to, 1.0F), amount).rgb;
}

// --- [MODELS] --------------------------------------------------------------------------

struct Color_matrix {
    shader_color_matrix record;

    auto operator()(const Site at) const -> half4 {
        return graded(at, false, [&](const float3 rgb) {
            const float4 light(rgb, 1.0F);
            return float3(metal::dot(record.red, light), metal::dot(record.green, light), metal::dot(record.blue, light));
        });
    }
};

struct Gamut_grade {
    shader_gamut_grade record;

    auto operator()(const Site at) const -> half4 {
        return graded(at, false, [&](const float3 rgb) {
            const float3 gained = metal::copysign(metal::powr(metal::abs(rgb), record.gamma), rgb) * record.gain.rgb;
            const float threshold = metal::mix(1.0F, record.onset, record.compression);
            return record.compression == 0.0F ? gained
                                              : gamut_compression_applied(gained, {.threshold = packed_float3(threshold), .scale = packed_float3(1.0F - threshold), .power = 2.0F, .inverted = 0U});
        });
    }
};

struct Primary_grade {
    shader_primary_grade record;

    auto operator()(const Site at) const -> half4 {
        const auto corrected = [&](const float3 rgb) {
            return cdl_applied(rgb,
                {.forward = 1U,
                    .clamps = 0U,
                    .slope = packed_float3(record.slope.rgb),
                    .offset = packed_float3(record.offset.rgb),
                    .power = packed_float3(record.power.rgb),
                    .saturation = record.saturation,
                    .luma = packed_float3(rec709_luma_weights)});
        };
        return in_grade_space(at, record.space, corrected);
    }
};

struct Cube_grade {
    shader_cube_grade record;

    auto operator()(const Site at) const -> half4 {
        const device float4* const values = at.items<float4>();
        return in_grade_space(at, record.space, [&](const float3 rgb) { return cube_sampled(rgb, record, [values](const uint index) { return values[index].rgb; }); });
    }
};

struct Color_mixer {
    shader_color_mixer record;

    auto operator()(const Site at) const -> half4 {
        const Grading_style_parameters style = linear_hsy_style();
        const auto window = hue_window(record.hue + 1.0F / 6.0F, record.width, record.softness, style);
        return graded(at, record.linear != 0U, [&](const float3 rgb) {
            const float3 hsy = to_hsy(rgb, rec709_luma_weights, style);
            const float share = hue_weight(hsy, window) * smooth_edge(record.chroma.x, record.chroma.y, hsy.y);
            const float3 saturated = record.saturation == 0.0F ? rgb : from_hsy(float3(hsy.x, hsy.y * (1.0F + record.saturation), hsy.z), rec709_luma_weights, style);
            const float3 prepared = saturated * metal::fast::exp2(record.luminance);
            const float4 tint = at.straight(0U);
            const float3 linear = display_decoded(tint.rgb, at.encoding);
            const float3 adjusted = record.tint == 0.0F ? prepared : tint_mixed(prepared, linear, record.tint * tint.a, wide_gamut(at.encoding));
            return metal::mix(rgb, adjusted, share);
        });
    }
};

struct Tone_shape {
    shader_tone_shape record;

    auto operator()(const Site at) const -> half4 {
        return graded(at, false, [&](const float3 input) {
            const float3 below = 1.0F - metal::saturate(input);
            const float3 lifted = input + record.lift * below * below;
            const float3 curved = metal::copysign(metal::powr(metal::abs(lifted), record.gamma), lifted) * record.gain;
            return record.hue_kept == 0.0F ? curved : preserve_hue(input, curved, record.hue_kept);
        });
    }
};

struct Rgb_curves {
    shader_rgb_curves record;

    auto operator()(const Site at) const -> half4 {
        const device float4* const table = at.items<float4>();
        const auto lanes = [&](const uint3 rows) {
            return [table, rows](const uint3 at_column) {
                const uint3 index = rows + at_column;
                return metal::transpose(metal::float3x4(table[index.x], table[index.y], table[index.z]));
            };
        };
        const Grading_style_parameters style = {.saturation_scale = 1.0F, .style = grading_style_code_video, .encoding = {}};
        return graded(at, false, [&](const float3 rgb) { return rgb_curved(rgb, style, record.preserve, lanes(record.rows.xyz), lanes(uint3(record.rows.w))); });
    }
};

struct Tone_map {
    shader_tone_map record;

    auto operator()(const Site at) const -> half4 {
        const auto toned = [&](const float3 light) {
            switch (record.curve) {
            case shader_tone_curve_aces:
                return aces_fitted_applied(light);
            case shader_tone_curve_pbr_neutral:
                return pbr_neutral_applied(metal::max(light, 0.0F));
            case shader_tone_curve_reinhard:
                return tone_curve_reinhard_applied(light, *at.items<Tone_curve_parameters>());
            case shader_tone_curve_filmic:
                return tone_curve_hable_applied(metal::max(light, 0.0F), *at.items<Tone_curve_hable_parameters>());
            case shader_tone_curve_bt2390:
                return eetf_applied(light, *at.items<Eetf_parameters>());
            }
        };
        return graded(at, record.linear != 0U, [&](const float3 light) { return metal::mix(light, toned(light * record.exposure + record.bias), record.amount); });
    }
};

struct Film_stock {
    Film_parameters record;

    auto operator()(const Site at) const -> half4 {
        return graded(at, false, [&](const float3 light) { return film_applied(light, record); });
    }
};

struct Clarity {
    shader_clarity record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 center = at.center();
        const auto clarified = [&] {
            const float4 base = at.site.linear(center);
            const float3 rgb = base.rgb / base.a;
            const float center_luma = metal::max(rec709_luma(rgb), 1e-4F);
            const float center_log = metal::fast::log2(center_luma);
            const float spatial_scale = -0.5F / (record.spatial_sigma * record.spatial_sigma);
            const float range_scale = -0.5F / (record.range_sigma * record.range_sigma);
            const auto pair = [&](const float2 offset, const float spatial) __attribute__((always_inline)) {
                const auto one = [&](const float2 delta) __attribute__((always_inline)) {
                    const float4 tap = at.site.linear(at.clamped(at.site.position + delta));
                    const float alpha = metal::saturate(tap.a / base.a);
                    const float3 straight = tap.a > 1e-4F ? tap.rgb / tap.a : rgb;
                    const float log_luma = metal::fast::log2(metal::max(rec709_luma(straight), 1e-4F));
                    const float diff = log_luma - center_log;
                    const float weight = alpha * spatial * metal::fast::exp(range_scale * diff * diff);
                    return float2(weight * log_luma, weight);
                };
                return one(offset) + one(-offset);
            };
            const auto ring = [&](const float reach, const auto... axis) __attribute__((always_inline)) {
                const float spatial = metal::fast::exp(spatial_scale * reach * reach);
                return (... + pair(record.radius * reach * axis, spatial));
            };
            const float2 inner = ring(0.5F, float2(1.0F, 0.0F), float2(0.0F, 1.0F), float2(M_SQRT1_2_F), float2(M_SQRT1_2_F, -M_SQRT1_2_F));
            const float2 outer = ring(1.0F, float2(1.0F, 0.0F), float2(0.0F, 1.0F), float2(M_SQRT1_2_F), float2(M_SQRT1_2_F, -M_SQRT1_2_F));
            const float2 total = float2(center_log, 1.0F) + inner + outer;
            const float detail = center_log - total.x / total.y;
            const auto eased = [&](const float2 band) {
                return band.x < band.y && metal::all(metal::isfinite(band)) ? metal::smoothstep(band.x, band.y, center_log) : metal::step(metal::isfinite(band.x) ? band.x : band.y, center_log);
            };
            const float midtone = eased(record.tone.xy) * (1.0F - eased(record.tone.zw));
            const float shaped = detail / (1.0F + metal::abs(detail));
            const float gain = metal::fast::exp2(record.amount * midtone * shaped);
            return at.site.shown(float4(base.rgb * gain, base.a));
        };
        return center.a > 1e-4H && record.amount != 0.0F && record.radius > 0.0F ? clarified() : center;
    }
};

// --- [COMPOSITION]

struct Color_blend {
    shader_color_blend record;

    auto operator()(const Site at) const -> half4 {
        const half4 source = at.colors[0];
        const auto dissolved = [&] { return cell_draws(at.position, record.seed).x < float(source.a) ? half4(unpremultiply(source).rgb, 1.0H) : half4(0.0H); };
        return blend_premultiplied(at.color, record.mode == blending_mode_code_dissolve ? dissolved() : source, record.mode);
    }
};

struct Gradient_grade {
    shader_gradient_grade record;

    auto operator()(const Site at) const -> half4 {
        const device float4* const ramp = at.items<float4>();
        const device float* const stops = reinterpret_cast<const device float*>(ramp + record.stops);
        return graded(at, false, [&](const float3 rgb) {
            return ramp_mapped(rgb, rec709_luma_weights, [&](const float lightness) {
                const float position = (lightness - record.lightness.x) / (record.lightness.y - record.lightness.x);
                const uint index = partition_point(0U, record.stops, [&](const uint i) { return stops[i] <= position; });
                const auto interpolated = [&] {
                    const float left = stops[index - 1U];
                    return metal::mix(ramp[index - 1U], ramp[index], (position - left) / (stops[index] - left));
                };
                const float4 color = unpremultiply(index == 0U ? ramp[0U] : index == record.stops ? ramp[index - 1U] : interpolated());
                return float4(color.rgb, color.a * record.amount);
            });
        });
    }
};

struct Chroma_key {
    shader_chroma_key record;

    auto operator()(const Site at) const -> half4 {
        const float4 key = at.straight(0U);
        const float3 screen = display_decoded(key.rgb, at.encoding);
        const float3 neutral = screen - rec709_luma(screen);
        const float extent = metal::max3(metal::abs(screen.r), metal::abs(screen.g), metal::abs(screen.b));
        const auto removed = [&]() __attribute__((always_inline)) {
            const float4 source = unpremultiply(float4(at.color));
            const float3 rgb = display_decoded(source.rgb, at.encoding);
            const Grading_style_parameters style = linear_hsy_style();
            const float3 hsy = to_hsy(rgb, rec709_luma_weights, style);
            const float hue = to_hsy(screen, rec709_luma_weights, style).x;
            const float chroma = smooth_edge(record.chroma.x, record.chroma.y, hsy.y) * metal::saturate(key.a);
            const float keyed = chroma * hue_weight(hsy, hue_window(hue, record.tolerance, record.softness, style));
            const auto cleaned = [&]() __attribute__((always_inline)) {
                const auto window = hue_window(hue, record.tolerance + record.softness + record.spill_width, record.softness + record.spill_softness, style);
                const float spill = record.spill * chroma * hue_weight(hsy, window);
                const float3 axis = safe_normalize(neutral);
                const float along = metal::max(0.0F, metal::dot(rgb - hsy.z, axis));
                return metal::max(rgb - spill * along * axis, metal::min(rgb, 0.0F));
            };
            return half4(premultiply(float4(display_encoded(record.spill > 0.0F ? cleaned() : rgb, at.encoding), (1.0F - keyed) * source.a)));
        };
        return key.a > 0.0F && at.color.a > 0.0H && metal::fast::length(neutral) > 8.0F * FLT_EPSILON * extent ? removed() : at.color;
    }
};

struct Vignette {
    shader_vignette record;

    auto operator()(const Site at) const -> half4 {
        const float2 center = at.bounds.xy + at.extent() * float2(record.center);
        const float radius = metal::fast::length(at.half_size());
        const float2 offset = (at.position - center) * float2(1.0F, record.roundness) / radius;
        const float pull = vignette_natural(float3(offset, 1.0F), record.reach) * record.strength;
        const float4 light = at.linear(at.color);
        const float4 tint = at.straight(0U);
        const float3 target = display_decoded(tint.rgb, at.encoding);
        return at.shown(vignette_pull(light, float4(target, pull * tint.a), record.highlights));
    }
};

struct Threshold_matte {
    shader_matte record;

    auto operator()(const Site at) const -> half4 {
        const half coverage = half(smooth_edge(record.threshold - record.softness, record.threshold + record.softness, float(straight_luma(at.color))));
        return metal::mix(clamp_premultiplied(at.colors[1]), clamp_premultiplied(at.colors[0]), coverage) * at.color.a;
    }
};

struct Contour_matte {
    shader_matte record;

    auto operator()(const Layer_site at) const -> half4 {
        const auto scharr = [&]() __attribute__((always_inline)) {
            const float step = at.site.pixel * record.contour_radius;
            const auto luma = [&](const float2 point) __attribute__((always_inline)) { return straight_luma(float4(at.clamped(point))); };
            const auto span = [&](const float2 axis) __attribute__((always_inline)) {
                const float2 tap = step * axis;
                return luma(at.site.position + tap) - luma(at.site.position - tap);
            };
            const float2 direct(span(float2(1.0F, 0.0F)), span(float2(0.0F, 1.0F)));
            const float down = span(float2(1.0F, 1.0F));
            const float up = span(float2(1.0F, -1.0F));
            return metal::fast::length(10.0F * direct + 3.0F * float2(down + up, down - up)) * (1.0F / 16.0F);
        };
        const float edge = record.contour_radius > 0.0F ? scharr() : 0.0F;
        const half coverage = half(smooth_edge(record.threshold - record.softness, record.threshold + record.softness, edge));
        const half4 ink = clamp_premultiplied(at.site.colors[0]);
        return record.has_background != 0U ? metal::mix(clamp_premultiplied(at.site.colors[1]), ink, coverage) * at.center().a : ink * coverage;
    }
};

struct Unchanged {
    uint record;

    auto operator()(const Site at) const -> half4 { return at.color; }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

#define INSTANTIATE_GRADE(NAME, FORM, TYPE) \
    INSTANTIATE_EFFECT(NAME, FORM, TYPE); \
    INSTANTIATE_KERNEL("image_" NAME, image_effect, TYPE)

INSTANTIATE_GRADE("unchanged", color_effect, Unchanged);
INSTANTIATE_GRADE("color_matrix", color_effect, Color_matrix);
INSTANTIATE_GRADE("gamut_grade", color_effect, Gamut_grade);
INSTANTIATE_GRADE("primary_grade", color_effect, Primary_grade);
INSTANTIATE_GRADE("cube_grade", color_effect, Cube_grade);
INSTANTIATE_GRADE("color_mixer", color_effect, Color_mixer);
INSTANTIATE_GRADE("tone_shape", color_effect, Tone_shape);
INSTANTIATE_GRADE("rgb_curves", color_effect, Rgb_curves);
INSTANTIATE_GRADE("tone_map", color_effect, Tone_map);
INSTANTIATE_GRADE("film_stock", color_effect, Film_stock);
INSTANTIATE_GRADE("clarity", layer_effect, Clarity);
INSTANTIATE_GRADE("solid_color", color_effect, Color_blend);
INSTANTIATE_GRADE("gradient_grade", color_effect, Gradient_grade);
INSTANTIATE_GRADE("chroma_key", color_effect, Chroma_key);
INSTANTIATE_GRADE("vignette", color_effect, Vignette);
INSTANTIATE_GRADE("threshold_matte", color_effect, Threshold_matte);
INSTANTIATE_GRADE("contour_matte", layer_effect, Contour_matte);

#undef INSTANTIATE_GRADE
