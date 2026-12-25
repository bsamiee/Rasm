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
#include "views.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto film_from(const float3 color, const Film_parameters, const Table_texels table) -> float3 { return Film_table{table}(color); }

// --- [VIEWS]

struct Edge_view {
    shader_color_view view;

    auto operator()(const Layer_site at) const -> half4 {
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

#define INSTANTIATE_TONE_VIEW(name, parameters) INSTANTIATE_EFFECT("range_" #name, half4, Color_view<range_applied, tone_curve_applied<name##_shown, name##_restored, parameters>>)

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
