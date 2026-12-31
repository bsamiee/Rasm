#pragma once

#ifdef __METAL_VERSION__

#include <metal_stdlib>

#include <SwiftUI/SwiftUI_Metal.h>

#include "data/parameters/parameter.h"
#include "graphics/effects/effect.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct View_layer {
    SwiftUI::Layer layer;
    float2 first;
    float2 last;

    auto present() const -> bool { return true; }

    auto sample(const float2 at) const -> float4 { return metal::all(at > first && at < last) ? float4(layer.sample(at)) : float4(0.0F); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto swiftui_pixel_size(const float2 position) -> float2 {
    const float2 across = metal::dfdx(position);
    const float2 down = metal::dfdy(position);
    const float2 pitch = metal::sqrt(metal::fma(across, across, down * down));
    return metal::select(float2(1.0F), pitch, pitch > 0.0F);
}

static inline auto swiftui_display_encoding(const half4 gray, const half4 red) -> shading_color_encoding {
    const float midpoint = 0.5F * (gamut_conversion(shading_color_gamut_rec709, shading_color_gamut_display_p3)[0].r + gamut_conversion(shading_color_gamut_rec709, shading_color_gamut_rec2020)[0].r);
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
    const float2 edge = 0.5F * site.pitch;
    return layered(site, View_layer{layer, site.bounds.xy - margin.xy - edge, site.bounds.xy + site.bounds.zw + margin.zw + edge});
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Effect, bool Varied>
[[stitchable]] half4 effect_view(const float2 position,
    const decltype(view_input(effect_site<Effect>(metal::declval<Layer_site<View_layer>>()))) input,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device half4* const palette,
    const int palette_count,
    const metal::texture2d<half> image,
    const device void* const placement,
    const int placement_size) {
    constexpr int probes = 2;
    const auto original = [&] { return view_content(input, position); };
    const auto laid = [&](const effect_placement placed, const Placed_rows rows) __attribute__((always_inline)) {
        const shading_color_encoding encoding = swiftui_display_encoding(palette[0], palette[1]);
        const Site site{
            bounds,
            position,
            swiftui_pixel_size(position),
            encoding,
            placed.image != 0U ? rows.picture(image, placed.image - 1U) : Effect_picture{},
            float4(0.0F),
            palette + probes,
            step_after<Effect>(record),
            placed.reads,
            uint(palette_count - probes),
            payload_length<Effect>(record, uint(size))
        };
        return applied<Effect, Varied>(view_site(site, input, placed), record, size, placed, rows.chain(placed.chain), Field_textures{nullptr, bounds.zw}, rows.pictures(image, encoding));
    };
    return half4(palette_count >= probes && size >= int(sizeof(Effect)) ? placed_within<Varied>(placement, placement_size, ~0U, original, laid) : original());
}

#define INSTANTIATE_NAMED_VIEW(name, ...) \
    INSTANTIATE(name, stitchable, effect_view, __VA_ARGS__, false); \
    INSTANTIATE(name "_varied", stitchable, effect_view, __VA_ARGS__, true)

#define INSTANTIATE_VIEW(record) INSTANTIATE_NAMED_VIEW(#record "_view", record)

#endif
