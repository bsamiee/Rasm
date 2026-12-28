#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/color.h"
#include "graphics/imaging/camera/vignetting.h"
#include "graphics/imaging/color/channels.h"
#include "graphics/imaging/color/composite.h"
#include "graphics/imaging/color/gamuts.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/keying.h"
#include "graphics/imaging/color/luts.h"
#include "graphics/imaging/color/night_vision.h"
#include "graphics/imaging/color/program.h"
#include "graphics/imaging/color/tone.h"
#include "graphics/imaging/color/transfers.h"
#include "graphics/imaging/film/emulsions.h"
#include "graphics/imaging/filters/edges.h"
#include "views.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto film_from(const float3 color, const Film_parameters, const Table_texels table) -> float3 { return Film_table{table}(color); }

inline auto channels_applied(const float4 color, const float2, const Channels_parameters routes) -> float4 {
    const float4 input = unpremultiply_translucent(color);
    const auto pick = [&](const Channel_source_code route) { return channel_routed(input, float4(0.0F), route); };
    return premultiply_translucent(float4(pick(routes.red), pick(routes.green), pick(routes.blue), pick(routes.alpha)));
}

// --- [VIEWS]

struct Edge_view {
    shader_color_view view;

    [[gnu::always_inline]] auto operator()(const Layer_site at) const -> half4 {
        return layer_worked(at, view, at.center(), [&](const float4, const float2 point, const metal_display_encoding encoding) {
            const auto read = [&](const float2 place) { return display_decoded_premultiplied(float4(at.clamped(metal::fma(place, float2(at.site.pixel), at.site.bounds.xy))), encoding); };
            return edge_matted(read, point, parameters_of<Edge_matte>(at.site.payload));
        });
    }
};

struct Unchanged {
    uint record;

    auto operator()(const Site at) const -> half4 { return at.color; }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_IMAGE_EFFECT("unchanged", half4, Unchanged);

#define INSTANTIATE_STEP_VIEW(name) INSTANTIATE_EFFECT(#name, half4, Color_view<name##_applied>)
#define INSTANTIATE_CURVE_VIEW(name, parameters) INSTANTIATE_EFFECT(#name, half4, Color_view<tone_curve_applied<name##_shown, name##_restored, parameters>>)
#define INSTANTIATE_TONE_VIEW(name, parameters) INSTANTIATE_EFFECT("range_" #name, half4, Color_view<range_applied, tone_curve_applied<name##_shown, name##_restored, parameters>>)

INSTANTIATE_STEP_VIEW(affine);
INSTANTIATE_STEP_VIEW(range);
INSTANTIATE_STEP_VIEW(cdl);
INSTANTIATE_STEP_VIEW(log);
INSTANTIATE_STEP_VIEW(exponent);
INSTANTIATE_STEP_VIEW(transfer_gamma);
INSTANTIATE_STEP_VIEW(transfer_pq);
INSTANTIATE_STEP_VIEW(transfer_hlg);
INSTANTIATE_STEP_VIEW(transfer_aces_cc);
INSTANTIATE_STEP_VIEW(transfer_log);
INSTANTIATE_STEP_VIEW(gamut_compression);
INSTANTIATE_STEP_VIEW(primary);
INSTANTIATE_STEP_VIEW(hue_range);
INSTANTIATE_STEP_VIEW(hue_weight);
INSTANTIATE_STEP_VIEW(wheels);
INSTANTIATE_STEP_VIEW(eetf);
INSTANTIATE_STEP_VIEW(night_sight);
INSTANTIATE_CURVE_VIEW(tone_curve_sigmoid, Tone_curve_sigmoid_parameters);
INSTANTIATE_CURVE_VIEW(tone_curve_segmented, Tone_curve_segmented_parameters);
INSTANTIATE_CURVE_VIEW(tone_curve_drago, Tone_curve_drago_parameters);
INSTANTIATE_CURVE_VIEW(tone_curve_reinhard, Tone_curve_parameters);
INSTANTIATE_CURVE_VIEW(tone_curve_reinhard_extended, Tone_curve_reinhard_extended_parameters);
INSTANTIATE_CURVE_VIEW(tone_curve_hable, Tone_curve_hable_parameters);
INSTANTIATE_CURVE_VIEW(tone_curve_peak, Tone_curve_peak_parameters);
INSTANTIATE_EFFECT("cube", half4, Color_view<cube_from<Table_texels>>);
INSTANTIATE_EFFECT("primary_gamut_compression", half4, Color_view<primary_applied, gamut_compression_applied>);
INSTANTIATE_EFFECT("rgb_curve", half4, Color_view<rgb_curve_from<Table_texels>>);
INSTANTIATE_EFFECT("ramp", half4, Color_view<ramp_from<Table_texels>>);
INSTANTIATE_EFFECT("film", half4, Color_view<film_from>);
INSTANTIATE_EFFECT("range_eetf", half4, Color_view<range_applied, eetf_applied>);
INSTANTIATE_TONE_VIEW(aces_fitted, Tone_curve_parameters);
INSTANTIATE_TONE_VIEW(pbr_neutral, Tone_curve_parameters);
INSTANTIATE_TONE_VIEW(tone_curve_reinhard, Tone_curve_parameters);
INSTANTIATE_TONE_VIEW(tone_curve_hable, Tone_curve_hable_parameters);
INSTANTIATE_EFFECT("channels", half4, Layer_view<channels_applied>);
INSTANTIATE_EFFECT("color_fill", half4, Layer_view<color_fill_applied>);
INSTANTIATE_EFFECT("chroma_key", half4, Layer_view<chroma_key_applied>);
INSTANTIATE_EFFECT("threshold_matte", half4, Layer_view<threshold_matte_applied>);
INSTANTIATE_EFFECT("lens_vignette", half4, Layer_view<lens_vignette_from<Table_texels>>);
INSTANTIATE_EFFECT("edge_matte", SwiftUI::Layer, Edge_view);
