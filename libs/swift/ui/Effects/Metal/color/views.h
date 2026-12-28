#pragma once

#include "callable.h"
#include "graphics/effects/color.h"
#include "graphics/imaging/color/luts.h"
#include "graphics/imaging/color/program.h"
#include "graphics/shading/color/spaces.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto encoding_of(const Site at, const shader_color_view view) -> shading_color_encoding {
    switch (view.space) {
    case shader_working_space_signal:
        return shading_color_encoding{};
    case shader_working_space_scene:
        return shading_color_encoding{at.encoding.primaries, shading_color_transfer_linear};
    case shader_working_space_linear:
    case shader_working_space_logarithmic:
        return at.encoding;
    }
}

template <typename Applied>
static inline auto layer_worked(const Site at, const shader_color_view view, const float4 stored, const Applied applied) -> float4 {
    const shading_color_encoding encoding = encoding_of(at, view);
    const float4 light = display_decoded(stored, encoding);
    const float2 point = (at.position - at.bounds.xy) / at.pixel;
    return display_encoded(metal::mix(light, applied(light, point, encoding), view.share), encoding);
}

static inline auto site_of(const Site at) -> Step_site { return {(at.position - at.bounds.xy) / at.pixel, at.bounds.zw / at.pixel}; }

// --- [VIEWS]

template <auto&... Applied>
struct Color_view {
    shader_color_view view;

    auto operator()(const Site at) const -> float4 {
        const shading_color_encoding encoding = encoding_of(at, view);
        const bool logarithmic = view.space == shader_working_space_logarithmic;
        return map_unpremultiplied(at.color, [&](const float3 stored) {
            const float3 light = display_decoded(stored, encoding);
            const float3 entered = logarithmic ? agx_log<false>(light) : light;
            const float3 worked = run<Applied...>(float4(entered, 1.0F), site_of(at), at.payload).rgb;
            return display_encoded(metal::mix(light, logarithmic ? agx_log<true>(worked) : worked, view.share), encoding);
        });
    }
};

template <auto& Applied>
struct Layer_view {
    shader_color_view view;

    auto operator()(const Site at) const -> float4 {
        const bool logarithmic = view.space == shader_working_space_logarithmic;
        return layer_worked(at, view, at.color, [&](const float4 light, const float2 point, const shading_color_encoding) {
            const float4 entered = logarithmic ? map_unpremultiplied(light, [](const float3 rgb) { return agx_log<false>(rgb); }) : light;
            const float4 worked = run<Applied>(entered, {point, site_of(at).extent}, at.payload);
            return logarithmic ? map_unpremultiplied(worked, [](const float3 rgb) { return agx_log<true>(rgb); }) : worked;
        });
    }
};
