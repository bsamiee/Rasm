#pragma once

#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "graphics/effects/effect.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Effect, typename... At>
[[gnu::always_inline]] static inline auto drawn(const thread Effect& effect, const At... at) -> decltype(effect(at...)) {
    return effect(at...);
}

static inline auto swiftui_pixel_width(const float2 position) -> float { return metal::max(metal::fast::length(metal::fwidth(position)) * M_SQRT1_2_F, 0.25F); }

static inline auto swiftui_display_encoding(const half4 gray, const half4 red) -> shading_color_encoding {
    const float midpoint = 0.5F * (gamut_conversion(rec709_gamut, display_p3_gamut)[0].r + gamut_conversion(rec709_gamut, rec2020_gamut)[0].r);
    const auto transfer = gray.r > 0.4H ? shading_color_transfer_srgb : shading_color_transfer_linear;
    const bool widest = transfer == shading_color_transfer_linear && float(red.r) < midpoint;
    return {widest ? shading_color_primaries_rec2020 : red.g > 0.01H ? shading_color_primaries_display_p3 : shading_color_primaries_rec709, transfer};
}

[[gnu::always_inline]] static inline auto view_site(
    const float2 position, const half4 color, const float4 bounds, const device uchar* const payload, const device half4* const palette, const metal::texture2d<half> image) -> Site {
    return {bounds, position, swiftui_pixel_width(position), swiftui_display_encoding(palette[0], palette[1]), image, float4(color), palette + 2, payload};
}

[[gnu::always_inline]] static inline auto view_site(
    const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device uchar* const payload, const device half4* const palette, const metal::texture2d<half> image)
    -> Layer_site<SwiftUI::Layer> {
    return {view_site(position, half4(0.0H), bounds, payload, palette, image), layer};
}

static inline auto content_at(const Site at, const float2) -> float4 { return at.color; }

static inline auto content_at(const Layer_site<SwiftUI::Layer> at, const float2 place) -> float4 { return at.clamped(place); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Effect>
[[stitchable]] half4 effect_view(const float2 position,
    const metal::conditional_t<metal::is_same_v<decltype(effect_site<Effect>(metal::declval<Layer_site<SwiftUI::Layer>>(), 0)), Site>, half4, SwiftUI::Layer> input,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device half4* const palette,
    const int,
    const metal::texture2d<half> image,
    const device void* const limit,
    const int limit_size) {
    const auto at = view_site(position, input, bounds, step_after<Effect>(record), palette, image);
    return half4(applied<Effect>(at, record, size, image, limit, limit_size, [&](const float2 place) { return content_at(at, place); }));
}

#define INSTANTIATE_NAMED_VIEW(name, ...) INSTANTIATE_STITCHABLE(name, effect_view, __VA_ARGS__)

#define INSTANTIATE_VIEW(record) INSTANTIATE_NAMED_VIEW(#record "_view", record)
