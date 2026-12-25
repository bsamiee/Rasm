#pragma once

#include "../effect.h"
#include "graphics/effects/color.h"
#include "graphics/imaging/color/luts.h"
#include "graphics/imaging/color/steps.h"
#include "graphics/shading/color.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto encoding_of(const Site at, const shader_color_view view) -> metal_display_encoding {
    switch (view.space) {
    case shader_working_space_signal:
        return metal_display_encoding_linear_srgb;
    case shader_working_space_scene:
        return wide_gamut(at.encoding) ? metal_display_encoding_linear_display_p3 : metal_display_encoding_linear_srgb;
    case shader_working_space_linear:
    case shader_working_space_logarithmic:
        return at.encoding;
    }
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
