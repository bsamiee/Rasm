#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/color.h"
#include "graphics/imaging/color/composite.h"
#include "graphics/imaging/color/gamuts.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/keying.h"
#include "graphics/imaging/color/luts.h"
#include "graphics/imaging/color/steps.h"
#include "graphics/imaging/color/tone.h"
#include "graphics/imaging/filters/edges.h"
#include "graphics/imaging/lens/vignetting.h"
#include "graphics/imaging/media/emulsions.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto film_from(const float3 color, const Film_parameters, const Table_texels table) -> float3 { return Film_table{table}(color); }

static inline auto encoding_of(const Site at, const shader_color_view view) -> metal_display_encoding {
    const metal_display_encoding light = wide_gamut(at.encoding) ? metal_display_encoding_linear_display_p3 : metal_display_encoding_linear_srgb;
    return view.space == shader_working_space_signal ? metal_display_encoding_linear_srgb : view.space == shader_working_space_scene ? light : at.encoding;
}

template <typename Applied>
static inline auto layer_worked(const Site at, const shader_color_view view, const half4 stored, const Applied applied) -> half4 {
    const metal_display_encoding encoding = encoding_of(at, view);
    const float4 light = display_decoded_premultiplied(float4(stored), encoding);
    const float2 point = (at.position - at.bounds.xy) / at.pixel;
    return half4(display_encoded_premultiplied(metal::mix(light, applied(light, point, encoding), view.share), encoding));
}

// --- [VIEWS]

template <auto&... Applied>
struct Color_view {
    shader_color_view view;

    auto operator()(const Site at) const -> half4 {
        const metal_display_encoding encoding = encoding_of(at, view);
        const bool logarithmic = view.space == shader_working_space_logarithmic;
        return map_straight(at.color, [&](const half3 stored) {
            const float3 light = display_decoded(float3(stored), encoding);
            const float3 entered = logarithmic ? agx_log<false>(light) : light;
            const float3 worked = metal::mix(entered, run<Applied...>(float4(entered, 1.0F), float2(0.0F), at.payload).rgb, view.share);
            return display_encoded(logarithmic ? agx_log<true>(worked) : worked, encoding);
        });
    }
};

template <auto& Applied>
struct Layer_view {
    shader_color_view view;

    auto operator()(const Site at) const -> half4 {
        return layer_worked(at, view, at.color, [&](const float4 light, const float2 point, const metal_display_encoding) { return run<Applied>(light, point, at.payload); });
    }
};

struct Edge_view {
    shader_color_view view;

    auto operator()(const Layer_site at) const -> half4 {
        return layer_worked(at, view, at.center(), [&](const float4, const float2 point, const metal_display_encoding encoding) {
            const auto read = [&](const float2 place) { return display_decoded_premultiplied(float4(at.clamped(metal::fma(place, float2(at.site.pixel), at.site.bounds.xy))), encoding); };
            return edge_matted(read, point, parameters_of<Edge_matte>(at.site.payload));
        });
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
            const auto measured = [&](const float reach) { return ring(reach, float2(1.0F, 0.0F), float2(0.0F, 1.0F), float2(M_SQRT1_2_F), float2(M_SQRT1_2_F, -M_SQRT1_2_F)); };
            const float2 total = float2(center_log, 1.0F) + measured(0.5F) + measured(1.0F);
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

struct Unchanged {
    uint record;

    auto operator()(const Site at) const -> half4 { return at.color; }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_IMAGE_EFFECT("unchanged", half4, Unchanged);
INSTANTIATE_IMAGE_EFFECT("clarity", SwiftUI::Layer, Clarity);

#define INSTANTIATE_TONE_VIEW(name, parameters) \
    INSTANTIATE_EFFECT("range_" #name, half4, Color_view<range_applied, tone_curve_applied<name##_shown, name##_restored, parameters>>)

INSTANTIATE_EFFECT("affine", half4, Color_view<affine_applied>);
INSTANTIATE_EFFECT("cdl", half4, Color_view<cdl_applied>);
INSTANTIATE_EFFECT("cube", half4, Color_view<cube_from<Table_texels>>);
INSTANTIATE_EFFECT("primary", half4, Color_view<primary_applied>);
INSTANTIATE_EFFECT("primary_gamut_compression", half4, Color_view<primary_applied, gamut_compression_applied>);
INSTANTIATE_EFFECT("hue_range", half4, Color_view<hue_range_applied>);
INSTANTIATE_EFFECT("rgb_curve", half4, Color_view<rgb_curve_from<Table_texels>>);
INSTANTIATE_EFFECT("ramp", half4, Color_view<ramp_from<Table_texels>>);
INSTANTIATE_EFFECT("film", half4, Color_view<film_from>);
INSTANTIATE_EFFECT("range_eetf", half4, Color_view<range_applied, eetf_applied>);
INSTANTIATE_TONE_VIEW(aces_fitted, Tone_curve_parameters);
INSTANTIATE_TONE_VIEW(pbr_neutral, Tone_curve_parameters);
INSTANTIATE_TONE_VIEW(tone_curve_reinhard, Tone_curve_parameters);
INSTANTIATE_TONE_VIEW(tone_curve_hable, Tone_curve_hable_parameters);
INSTANTIATE_EFFECT("color_fill", half4, Layer_view<color_fill_applied>);
INSTANTIATE_EFFECT("chroma_key", half4, Layer_view<chroma_key_applied>);
INSTANTIATE_EFFECT("threshold_matte", half4, Layer_view<threshold_matte_applied>);
INSTANTIATE_EFFECT("lens_vignette", half4, Layer_view<lens_vignette_from<Table_texels>>);
INSTANTIATE_EFFECT("edge_matte", SwiftUI::Layer, Edge_view);
