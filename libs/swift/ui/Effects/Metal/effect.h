#pragma once

#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "coverage.h"
#include "graphics/effects/coverage.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Site {
    float4 bounds;
    float2 position;
    float pixel;
    metal_display_encoding encoding;
    half4 color;
    const device half4* colors;
    const device uchar* payload;
    metal::texture2d<half> image;

    auto extent() const -> float2 { return metal::max(bounds.zw, float2(1e-4F)); }

    auto uv() const -> float2 { return (position - bounds.xy) / extent(); }

    auto centered() const -> float2 { return position - bounds.xy - 0.5F * bounds.zw; }

    auto half_size() const -> float2 { return metal::max(0.5F * bounds.zw, float2(1e-4F)); }

    auto place() const -> Coverage_place { return {bounds, position, pixel, encoding, image}; }

    auto center() const -> half4 { return color; }

    auto straight(const uint index) const -> float4 { return unpremultiply(float4(colors[index])); }

    auto linear(const half4 stored) const -> float4 { return display_decoded_premultiplied(float4(stored), encoding); }

    auto shown(const float4 light) const -> half4 { return half4(display_encoded_premultiplied(light, encoding)); }

    template <typename T>
    auto items() const -> const device T* {
        return reinterpret_cast<const device T*>(payload);
    }
};

struct Layer_site {
    Site site;
    SwiftUI::Layer layer;

    operator Site() const { return site; }

    auto place() const -> Coverage_place { return site.place(); }

    auto sample(const float2 at) const -> half4 { return swiftui_sample_inside(layer, at, site.bounds); }

    auto clamped(const float2 at) const -> half4 { return swiftui_sample_clamped(layer, at, site.bounds); }

    auto tap(const float2 offset) const -> half4 { return sample(site.position + offset); }

    auto center() const -> half4 { return sample(site.position); }
};

struct Limit_share {
    float amount;
    Blending_mode_code mode;
};

template <typename Warp>
struct Warped {
    Warp field;

    auto moved(const Layer_site at, const float share) const -> half4 { return at.sample(metal::mix(at.site.position, field(at.site), share)); }

    auto operator()(const Layer_site at) const -> half4 { return moved(at, 1.0F); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Record>
[[gnu::always_inline]] static inline auto payload_of(const device void* const record) -> const device uchar* {
    return static_cast<const device uchar*>(record) + (sizeof(Record) + 15UL) / 16UL * 16UL;
}

// --- [LIMITS]

static inline auto blended(const half4 under, const half4 over, const Blending_mode_code mode) -> half4 {
    const float4 below = unpremultiply(float4(under));
    const float4 above = unpremultiply(float4(over));
    return half4(premultiply(float4(metal::mix(above.rgb, blend(mode, below.rgb, above.rgb), below.a), above.a)));
}

template <typename At>
[[gnu::always_inline]] static inline auto joined(const At at, const half4 over, const Blending_mode_code mode, const float share) -> half4 {
    const auto mixed = [&] {
        const half4 under = at.center();
        return half4(metal::mix(float4(under), float4(mode == blending_mode_code_normal ? over : blended(under, over, mode)), share));
    };
    return share >= 1.0F && mode == blending_mode_code_normal ? over : mixed();
}

template <typename Effect, typename At>
[[gnu::always_inline]] static inline auto drawn(const Effect effect, const At at, const Blending_mode_code mode, const float share) -> half4 {
    return joined(at, effect(at), mode, share);
}

template <typename Warp>
[[gnu::always_inline]] static inline auto drawn(const Warped<Warp> warp, const Layer_site at, const Blending_mode_code mode, const float share) -> half4 {
    return joined(at, warp.moved(at, share), mode, 1.0F);
}

template <typename At>
[[gnu::always_inline]] static inline auto share_of(const At at, const shader_limit limit, const metal::texture2d<half> mask) -> Limit_share {
    const Coverage_place place = at.place();
    const Coverage_place coverage{place.bounds, place.position, place.pixel, place.encoding, mask};
    return {limit.mix * covered(limit.coverage, coverage, [&] { return at.center(); }), limit.mode};
}

template <typename Effect, typename At>
[[gnu::always_inline]] static inline auto limited(const Effect effect, const At at, const Limit_share share) -> half4 {
    const bool applies = share.amount > 0.0F;
    const auto in_quad = [&] {
        const half4 altered = drawn(effect, at, share.mode, share.amount);
        return applies ? altered : at.center();
    };
    return metal::quad_any(applies) ? in_quad() : at.center();
}

template <typename Effect, typename At>
[[gnu::always_inline]] static inline auto applied(const At at, const device void* const record, const int size, const metal::texture2d<half> mask, const device void* const limit, const int limit_size)
    -> half4 {
    const auto missing = [&] { return at.center(); };
    const auto held = [&](const Effect effect) {
        return load_record<shader_limit>(limit, limit_size, missing, [&](const shader_limit found) { return limited(effect, at, share_of(at, found, mask)); });
    };
    return load_record<Effect>(record, size, missing, held);
}

// --- [VIEWS]

[[gnu::always_inline]] static inline auto view_site(
    const float2 position, const half4 color, const float4 bounds, const device uchar* const payload, const device half4* const palette, const metal::texture2d<half> image) -> Site {
    return {bounds, position, swiftui_pixel_width(position), swiftui_display_encoding(palette[0], palette[1]), color, palette + 2, payload, image};
}

template <typename Effect, typename At>
[[gnu::always_inline]] static inline auto whole(const At at, const device void* const record, const int size) -> half4 {
    return load_record<Effect>(record, size, [&] { return at.center(); }, [&](const Effect effect) { return effect(at); });
}

template <typename Effect>
[[stitchable]] half4 color_effect(
    const float2 position, const half4 color, const float4 bounds, const device void* const record, const int size, const device half4* const palette, const int, const metal::texture2d<half> image) {
    return whole<Effect>(view_site(position, color, bounds, payload_of<Effect>(record), palette, image), record, size);
}

template <typename Effect>
[[stitchable]] half4 limited_color_effect(const float2 position,
    const half4 color,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device half4* const palette,
    const int,
    const metal::texture2d<half> image,
    const device void* const limit,
    const int limit_size) {
    return applied<Effect>(view_site(position, color, bounds, payload_of<Effect>(record), palette, image), record, size, image, limit, limit_size);
}

template <typename Effect>
[[stitchable]] half4 layer_effect(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device half4* const palette,
    const int,
    const metal::texture2d<half> image) {
    return whole<Effect>(Layer_site{view_site(position, half4(0.0H), bounds, payload_of<Effect>(record), palette, image), layer}, record, size);
}

template <typename Effect>
[[stitchable]] half4 limited_layer_effect(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device half4* const palette,
    const int,
    const metal::texture2d<half> image,
    const device void* const limit,
    const int limit_size) {
    return applied<Effect>(Layer_site{view_site(position, half4(0.0H), bounds, payload_of<Effect>(record), palette, image), layer}, record, size, image, limit, limit_size);
}

#define INSTANTIATE_EFFECT(name, form, ...) \
    INSTANTIATE_STITCHABLE(name, form, __VA_ARGS__); \
    INSTANTIATE_STITCHABLE("limited_" name, limited_##form, __VA_ARGS__)

#define INSTANTIATE_IMAGE_EFFECT(name, form, ...) \
    INSTANTIATE_EFFECT(name, form, __VA_ARGS__); \
    INSTANTIATE_KERNEL("image_" name, image_effect, __VA_ARGS__)

// --- [TEXTURES]

static inline auto texture_layer(const uint2 extent, const metal::texture2d<half> source, const shader_effect_frame frame) -> SwiftUI::Layer {
    const float2 scale = 1.0F / (float2(extent) * frame.pixel);
    const float2 texel = 0.5F / float2(source.get_width(), source.get_height());
    return {source, {float2(scale.x, 0.0F), float2(0.0F, scale.y), float2(0.0F), texel, 1.0F - texel}};
}

static inline auto texture_color_site(const uint2 pixel,
    const uint2 extent,
    const metal::texture2d<half> source,
    const metal::texture2d<half> image,
    const shader_effect_frame frame,
    const device half4* const colors,
    const device uchar* const payload) -> Site {
    const float2 position = (float2(pixel) + 0.5F) * frame.pixel;
    const SwiftUI::Layer layer = texture_layer(extent, source, frame);
    return {float4(float2(0.0F), float2(extent) * frame.pixel), position, frame.pixel, frame.encoding, layer.sample(position), colors, payload, image};
}

static inline auto texture_layer_site(const uint2 pixel,
    const uint2 extent,
    const metal::texture2d<half> source,
    const metal::texture2d<half> image,
    const shader_effect_frame frame,
    const device half4* const colors,
    const device uchar* const payload) -> Layer_site {
    const float2 position = (float2(pixel) + 0.5F) * frame.pixel;
    const SwiftUI::Layer layer = texture_layer(extent, source, frame);
    return {{float4(float2(0.0F), float2(extent) * frame.pixel), position, frame.pixel, frame.encoding, half4(0.0H), colors, payload, image}, layer};
}

template <typename Effect, typename = decltype(metal::declval<const Effect>()(metal::declval<Site>()))>
[[gnu::always_inline]] static inline auto image_applied(const uint2 pixel,
    const uint2 extent,
    const metal::texture2d<half> source,
    const metal::texture2d<half> image,
    const metal::texture2d<half> mask,
    const shader_effect_frame frame,
    const device void* const record,
    const device half4* const colors,
    const device shader_limit* const limit,
    int) -> half4 {
    const Site at = texture_color_site(pixel, extent, source, image, frame, colors, payload_of<Effect>(record));
    return applied<Effect>(at, record, frame.size, mask, limit, int(sizeof(shader_limit)));
}

template <typename Effect>
[[gnu::always_inline]] static inline auto image_applied(const uint2 pixel,
    const uint2 extent,
    const metal::texture2d<half> source,
    const metal::texture2d<half> image,
    const metal::texture2d<half> mask,
    const shader_effect_frame frame,
    const device void* const record,
    const device half4* const colors,
    const device shader_limit* const limit,
    long) -> half4 {
    const Layer_site at = texture_layer_site(pixel, extent, source, image, frame, colors, payload_of<Effect>(record));
    return applied<Effect>(at, record, frame.size, mask, limit, int(sizeof(shader_limit)));
}

template <typename Effect>
[[kernel]] void image_effect(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    const metal::texture2d<half> source [[texture(1)]],
    const metal::texture2d<half> image [[texture(2)]],
    const metal::texture2d<half> mask [[texture(3)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    const device Effect* const record [[buffer(1)]],
    const device half4* const colors [[buffer(2)]],
    const device shader_limit* const limit [[buffer(3)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    output.write(image_applied<Effect>(pixel, uint2(output.get_width(), output.get_height()), source, image, mask, frame, record, colors, limit, 0), pixel);
}
