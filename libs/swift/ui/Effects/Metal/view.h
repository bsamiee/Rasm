#pragma once

#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "graphics/effects/effect.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct View_layer {
    SwiftUI::Layer layer;
    float2 first;
    float2 last;

    auto sample(const float2 at) const -> float4 { return metal::all(at > first && at < last) ? float4(layer.sample(at)) : float4(0.0F); }
};

struct View_picture {
    Effect_picture image;
    shading_color_encoding encoding;

    auto get_width(const uint level = 0U) const -> uint { return image.get_width(level); }

    auto get_height(const uint level = 0U) const -> uint { return image.get_height(level); }

    auto get_num_mip_levels() const -> uint { return image.get_num_mip_levels(); }

    auto read(const uint2 texel, const uint level = 0U) const -> float4 {
        const float4 stored = image.read(texel, level);
        return image.numbers() ? stored : display_decoded(stored, encoding);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto swiftui_pixel_width(const float2 position) -> float {
    const float area = metal::abs(wedge(metal::dfdx(position), metal::dfdy(position)));
    return area > 0.0F ? metal::sqrt(area) : 1.0F;
}

static inline auto swiftui_display_encoding(const half4 gray, const half4 red) -> shading_color_encoding {
    const float midpoint = 0.5F * (gamut_conversion(rec709_gamut, display_p3_gamut)[0].r + gamut_conversion(rec709_gamut, rec2020_gamut)[0].r);
    const auto transfer = gray.r > 0.4H ? shading_color_transfer_srgb : shading_color_transfer_linear;
    const bool widest = transfer == shading_color_transfer_linear && float(red.r) < midpoint;
    return {widest ? shading_color_primaries_rec2020 : red.g > 0.01H ? shading_color_primaries_display_p3 : shading_color_primaries_rec709, transfer};
}

auto view_input(Site at) -> half4;

auto view_input(Layer_site<View_layer> at) -> SwiftUI::Layer;

static inline auto view_content(const half4 color, const float2) -> float4 { return float4(color); }

static inline auto view_content(const SwiftUI::Layer layer, const float2 position) -> float4 { return float4(layer.sample(position)); }

static inline auto view_site(const Site site, const half4 color, const thread effect_placement&) -> Site { return with<&Site::color>(site, float4(color)); }

[[gnu::always_inline]] static inline auto view_site(const Site site, const SwiftUI::Layer layer, const thread effect_placement& placed) -> Layer_site<View_layer> {
    const float4 margin(placed.margin);
    const float edge = 0.5F * site.pixel;
    return layered(site, View_layer{layer, site.bounds.xy - margin.xy - edge, site.bounds.xy + site.bounds.zw + margin.zw + edge});
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Effect, bool Varied>
[[stitchable]] half4 effect_view(const float2 position,
    const decltype(view_input(effect_site<Effect>(metal::declval<Layer_site<View_layer>>(), 0, 0, 0, 0))) input,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device half4* const palette,
    const int,
    const metal::texture2d<half> image,
    const device void* const placement,
    const int placement_size) {
    const float pixel = swiftui_pixel_width(position);
    const auto shown = [&](const effect_placement placed) __attribute__((always_inline)) {
        const shading_color_encoding encoding = swiftui_display_encoding(palette[0], palette[1]);
        const Placed_rows rows(placement);
        const auto picture = [&](const uint index) { return View_picture{rows.picture(image, index), encoding}; };
        const Site site{
            bounds, position, pixel, encoding, placed.image != 0U ? rows.picture(image, placed.image - 1U) : Effect_picture{}, float4(0.0F), palette + 2, step_after<Effect>(record), placed.reads
        };
        return applied<Effect, Varied>(view_site(site, input, placed), record, size, placed, rows.chain(placed.chain), Field_textures{nullptr, bounds.zw}, picture);
    };
    return half4(load_record<effect_placement>(placement, placement_size, [&] { return view_content(input, position); }, shown));
}

#define INSTANTIATE_NAMED_VIEW(name, ...) \
    INSTANTIATE(name, stitchable, effect_view, __VA_ARGS__, false); \
    INSTANTIATE(name "_varied", stitchable, effect_view, __VA_ARGS__, true)

#define INSTANTIATE_VIEW(record) INSTANTIATE_NAMED_VIEW(#record "_view", record)
