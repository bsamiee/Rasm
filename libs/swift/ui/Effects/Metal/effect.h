#pragma once

#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "coverage.h"
#include "graphics/effects/coverage.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Sampled_layer {
    SwiftUI::Layer view;
    metal::texture2d<half> picture;
    float2 scale;
    bool stored;

    auto sample(const float2 position) const -> half4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return stored ? picture.sample(linear, position * scale) : view.sample(position);
    }
};

struct Layer_site {
    Site site;
    Sampled_layer layer;

    operator Site() const { return site; }

    auto sample(const float2 at) const -> half4 { return swiftui_contains(at, site.bounds) ? layer.sample(at) : half4(0.0H); }

    auto clamped(const float2 at) const -> half4 { return layer.sample(metal::clamp(at, site.bounds.xy, site.bounds.xy + site.bounds.zw)); }

    auto clamped_linear() const {
        const float2 inset = 0.5F * metal::min(float2(site.pixel), site.bounds.zw);
        const float4 limits(site.bounds.xy + inset, site.bounds.xy + site.bounds.zw - inset);
        return [limits, source = layer, encoding = site.encoding](
                   const float2 point) { return display_decoded_premultiplied(float4(source.sample(metal::clamp(point, limits.xy, limits.zw))), encoding); };
    }

    auto tap(const float2 offset) const -> half4 { return sample(site.position + offset); }

    auto center() const -> half4 { return sample(site.position); }
};

struct Applied_coverage {
    float amount;
    shader_limit record;
    metal::texture2d<half> mask;

    auto varies() const -> bool { return record.least != 1.0F && record.mix != 0.0F && record.coverage.kind != shader_coverage_kind_constant; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COMPOSITING]

static inline auto convert_display_encoding(const float4 color, const metal_display_encoding source, const metal_display_encoding destination) -> float4 {
    return source == destination ? color : display_encoded_premultiplied(display_decoded_premultiplied(color, source), destination);
}

static inline auto blend_coverage(const Site site, const Blending_parameters blending, const float amount) -> float {
    const auto threshold = [&] { return dissolve_threshold(uint2(int2(metal::floor((site.position - site.bounds.xy) / site.pixel))), 0U); };
    return blending.mode == blending_mode_code_dissolve ? float(threshold() < amount) : amount;
}

static inline auto blended(const metal_display_encoding encoding, const float4 under, const float4 over, const Blending_parameters blending) -> float4 {
    return blend_in_display_encoding(encoding, blending, under, over, [](const Blending_parameters stated, const float4 backdrop, const float4 source) {
        return float4(blended_emission(stated, backdrop, packed_layer(source)), source.a);
    });
}

template <typename At>
[[gnu::always_inline]] static inline auto blend_effect_sample(const At at, const half4 over, const Blending_parameters blending, const float share) -> half4 {
    const Site site(at);
    const float taken = blend_coverage(site, blending, share);
    const auto mixed = [&] {
        const float4 under = float4(at.center());
        return half4(crossfaded(under, replaces(blending.mode) ? float4(over) : blended(site.encoding, under, float4(over), blending), taken));
    };
    return taken >= 1.0F && replaces(blending.mode) ? over : mixed();
}

template <typename Effect, typename At>
[[gnu::always_inline]] static inline auto sample_effect(const Effect effect, const At at, const Applied_coverage share) -> half4 {
    return blend_effect_sample(at, effect(at), share.record.blending, share.amount);
}

template <typename Effect>
[[gnu::always_inline]] static inline auto sample_effect(const Effect effect, const Layer_site at, const Applied_coverage share) -> decltype(effect.sample_displaced(at, share)) {
    return blend_effect_sample(at, effect.sample_displaced(at, share), share.record.blending, 1.0F);
}

// --- [COVERAGE]

template <typename Read>
[[gnu::always_inline]] static inline auto limit_amount(const shader_limit limit, const Site site, const Read color) -> float {
    return limit.least == 1.0F || limit.mix == 0.0F ? limit.mix : varied(limit.mix, limit.least, covered(limit.coverage, site, color));
}

template <typename At>
[[gnu::always_inline]] static inline auto measure_effect_coverage(const At at, const shader_limit limit, const metal::texture2d<half> mask) -> Applied_coverage {
    return {limit_amount(limit, with<&Site::image>(Site(at), mask), [&] { return at.center(); }), limit, mask};
}

template <typename Effect, typename At>
[[gnu::always_inline]] static inline auto limited(const Effect effect, const At at, const Applied_coverage share) -> half4 {
    const bool applies = share.amount > 0.0F;
    const auto in_quad = [&]() __attribute__((always_inline)) {
        const half4 altered = sample_effect(effect, at, share);
        return applies ? altered : at.center();
    };
    return metal::quad_any(applies) ? in_quad() : at.center();
}

template <typename Effect, typename At>
[[gnu::always_inline]] static inline auto applied(const At at, const device void* const record, const int size, const metal::texture2d<half> mask, const device void* const limit, const int limit_size)
    -> half4 {
    const auto missing = [&] { return at.center(); };
    const auto held = [&](const thread Effect& effect) {
        return load_record<shader_limit>(limit, limit_size, missing, [&](const shader_limit found) { return limited(effect, at, measure_effect_coverage(at, found, mask)); });
    };
    return load_record<Effect>(record, size, missing, held);
}

// --- [VIEWS]

[[gnu::always_inline]] static inline auto view_site(
    const float2 position, const half4 color, const float4 bounds, const device uchar* const payload, const device half4* const palette, const metal::texture2d<half> image) -> Site {
    return {bounds, position, swiftui_pixel_width(position), swiftui_display_encoding(palette[0], palette[1]), image, color, palette + 2, payload};
}

[[gnu::always_inline]] static inline auto view_site(
    const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device uchar* const payload, const device half4* const palette, const metal::texture2d<half> image) -> Layer_site {
    return {view_site(position, half4(0.0H), bounds, payload, palette, image), {layer, {}, float2(0.0F), false}};
}

// --- [TEXTURES]

static inline auto texture_sample_site(const uint2 pixel, const uint2 extent, const shader_effect_frame frame, const metal::texture2d<half> image = {}, const half4 color = half4(0.0H)) -> Site {
    return {float4(float2(0.0F), float2(extent) * frame.pixel), shading::sample_position(pixel) * frame.pixel, frame.pixel, frame.encoding, image, color};
}

static inline auto texture_layer_site(const uint2 pixel,
    const uint2 extent,
    const metal::texture2d<half> source,
    const metal::texture2d<half> image,
    const shader_effect_frame frame,
    const device half4* const colors,
    const device uchar* const payload) -> Layer_site {
    const float2 size = float2(extent) * frame.pixel;
    return {{float4(float2(0.0F), size), shading::sample_position(pixel) * frame.pixel, frame.pixel, frame.encoding, image, half4(0.0H), colors, payload}, {{}, source, 1.0F / size, true}};
}

template <typename Effect, typename = decltype(metal::declval<const Effect>()(metal::declval<Site>()))>
static inline auto image_site(const Layer_site at, int) -> Site {
    return with<&Site::color>(at.site, metal::is_null_texture(at.layer.picture) ? half4(1.0H) : at.layer.sample(at.site.position));
}

template <typename Effect>
static inline auto image_site(const Layer_site at, long) -> Layer_site {
    return at;
}

template <typename Effect>
[[gnu::always_inline]] static inline auto image_applied(
    const Layer_site layer, const metal::texture2d<half> mask, const device void* const record, const int size, const device shader_limit* const limit) -> half4 {
    return applied<Effect>(image_site<Effect>(layer, 0), record, size, mask, limit, int(sizeof(shader_limit)));
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Input, typename Effect>
[[stitchable]] half4 view_effect(const float2 position,
    const Input input,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device half4* const palette,
    const int,
    const metal::texture2d<half> image,
    const device void* const limit,
    const int limit_size) {
    return applied<Effect>(view_site(position, input, bounds, step_after<Effect>(record), palette, image), record, size, image, limit, limit_size);
}

#define INSTANTIATE_EFFECT(name, input, ...) INSTANTIATE_STITCHABLE(name, view_effect, input, __VA_ARGS__)

template <typename Effect>
[[kernel]] void image_effect(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    const metal::texture2d<half> source [[texture(1)]],
    const metal::texture2d<half> image [[texture(2)]],
    const metal::texture2d<half> mask [[texture(3)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    const device Effect* const record [[buffer(1)]],
    const device half4* const colors [[buffer(2)]],
    const device shader_limit* const limit [[buffer(3)]]) {
    const uint2 pixel = grid_position();
    const auto layer = texture_layer_site(pixel, uint2(output.get_width(), output.get_height()), source, image, frame, colors, step_after<Effect>(record));
    output.write(image_applied<Effect>(layer, mask, record, frame.size, limit), pixel);
}

#define INSTANTIATE_IMAGE_EFFECT(name, input, ...) \
    INSTANTIATE_EFFECT(name, input, __VA_ARGS__); \
    INSTANTIATE_KERNEL("image_" name, image_effect, __VA_ARGS__)
