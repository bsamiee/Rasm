#pragma once

#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "blur/coverage_field.h"
#include "graphics/effects/coverage.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Site {
    float4 bounds;
    float2 position;
    float pixel;
    rasm_metal_display_encoding encoding;
    half4 color;
    metal::half2x4 slope;
    const device half4* colors;
    const device uchar* payload;

    auto extent() const -> float2 { return metal::max(bounds.zw, float2(1e-4F)); }
    auto uv() const -> float2 { return (position - bounds.xy) / extent(); }
    auto centered() const -> float2 { return position - bounds.xy - 0.5F * bounds.zw; }
    auto half_size() const -> float2 { return metal::max(0.5F * bounds.zw, float2(1e-4F)); }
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
    auto sample(const float2 at) const -> half4 { return swiftui_sample_inside(layer, at, site.bounds); }
    auto clamped(const float2 at) const -> half4 { return swiftui_sample_clamped(layer, at, site.bounds); }
    auto tap(const float2 offset) const -> half4 { return sample(site.position + offset); }
    auto center() const -> half4 { return sample(site.position); }
};

template <typename Finish>
struct Covered {
    Finish finish;

    [[gnu::always_inline]] auto covered(const Site at, const float coverage) const -> half4 {
        const auto applied = [&] {
            const half4 result = finish(at);
            return coverage >= 1.0F ? result : half4(half3(metal::mix(float3(at.color.rgb), float3(result.rgb), coverage)), at.color.a);
        };
        return coverage > 0.0F ? applied() : at.color;
    }

    auto operator()(const Site at) const -> half4 { return covered(at, analytic_coverage(finish.record.coverage, at.position, at.bounds)); }

    auto operator()(const Site at, const metal::texture2d<half> image) const -> half4 {
        return finish.record.coverage.kind < shader_coverage_kind_stretched ? (*this)(at) : covered(at, image_coverage(finish.record.coverage, at.uv(), at.extent(), image));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Record>
[[gnu::always_inline]] static inline auto payload_of(const device void* const record) -> const device uchar* {
    return static_cast<const device uchar*>(record) + (sizeof(Record) + 15UL) / 16UL * 16UL;
}

// --- [VIEWS]

template <typename Effect>
[[gnu::always_inline]] static inline auto view_site(
    const float2 position, const half4 color, const float4 bounds, const device void* const record, const device half4* const palette) -> Site {
    return {bounds,
        position,
        swiftui_pixel_width(position),
        swiftui_display_encoding(palette[0], palette[1]),
        color,
        metal::half2x4(metal::dfdx(color), metal::dfdy(color)),
        palette + 2,
        payload_of<Effect>(record)};
}

template <typename Effect>
[[gnu::always_inline]] static inline auto view_site(
    const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const record, const device half4* const palette) -> Layer_site {
    return {{bounds, position, swiftui_pixel_width(position), swiftui_display_encoding(palette[0], palette[1]), half4(0.0H), metal::half2x4(0.0H), palette + 2, payload_of<Effect>(record)}, layer};
}

template <typename Effect>
[[stitchable]] half4 color_effect(
    const float2 position, const half4 color, const float4 bounds, const device void* const record, const int size, const device half4* const palette, const int) {
    return load_record<Effect>(record, size, [&] { return color; }, [&](const Effect effect) { return effect(view_site<Effect>(position, color, bounds, record, palette)); });
}

template <typename Effect>
[[stitchable]] half4 imaged_color_effect(const float2 position,
    const half4 color,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device half4* const palette,
    const int,
    const metal::texture2d<half> image) {
    return load_record<Effect>(record, size, [&] { return color; }, [&](const Effect effect) { return effect(view_site<Effect>(position, color, bounds, record, palette), image); });
}

template <typename Effect>
[[stitchable]] half4 layer_effect(
    const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const record, const int size, const device half4* const palette, const int) {
    return load_record<Effect>(record, size, [&] { return layer.sample(position); }, [&](const Effect effect) { return effect(view_site<Effect>(position, layer, bounds, record, palette)); });
}

template <typename Effect>
[[stitchable]] half4 imaged_layer_effect(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device half4* const palette,
    const int,
    const metal::texture2d<half> image) {
    return load_record<Effect>(record, size, [&] { return layer.sample(position); }, [&](const Effect effect) { return effect(view_site<Effect>(position, layer, bounds, record, palette), image); });
}

template <typename Effect>
[[stitchable]] float2 warp_effect(const float2 position, const float4 bounds, const device void* const record, const int size, const device half4* const palette, const int) {
    return load_record<Effect>(record, size, [&] { return position; }, [&](const Effect effect) { return effect(view_site<Effect>(position, half4(0.0H), bounds, record, palette)); });
}

// --- [TEXTURES]

template <typename Effect>
[[gnu::always_inline]] static inline auto texture_site(
    const uint2 pixel, const uint2 extent, const metal::texture2d<half> source, const shader_effect_frame frame, const device void* const record, const device half4* const colors) -> Layer_site {
    const float2 scale = 1.0F / (float2(extent) * frame.pixel);
    const float2 texel = 0.5F / float2(source.get_width(), source.get_height());
    const float2 position = (float2(pixel) + 0.5F) * frame.pixel;
    const SwiftUI::Layer layer{source, {float2(scale.x, 0.0F), float2(0.0F, scale.y), float2(0.0F), texel, 1.0F - texel}};
    const auto read = [&](const float2 offset) { return layer.sample(position + offset * frame.pixel); };
    const half4 color = read(float2(0.0F));
    return {{float4(float2(0.0F), float2(extent) * frame.pixel),
                position,
                frame.pixel,
                frame.encoding,
                color,
                metal::half2x4(read(float2(1.0F, 0.0F)) - color, read(float2(0.0F, 1.0F)) - color),
                colors,
                payload_of<Effect>(record)},
        layer};
}

template <typename Effect>
[[kernel]] void image_effect(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    const metal::texture2d<half> source [[texture(1)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    const device void* const record [[buffer(1)]],
    const device half4* const colors [[buffer(2)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Layer_site at = texture_site<Effect>(pixel, uint2(output.get_width(), output.get_height()), source, frame, record, colors);
    output.write(load_record<Effect>(record, frame.size, [&] { return at.site.color; }, [&](const Effect effect) { return effect(at); }), pixel);
}

template <typename Effect>
[[kernel]] void imaged_effect(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    const metal::texture2d<half> source [[texture(1)]],
    const metal::texture2d<half> image [[texture(2)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    const device void* const record [[buffer(1)]],
    const device half4* const colors [[buffer(2)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Layer_site at = texture_site<Effect>(pixel, uint2(output.get_width(), output.get_height()), source, frame, record, colors);
    output.write(load_record<Effect>(record, frame.size, [&] { return at.site.color; }, [&](const Effect effect) { return effect(at, image); }), pixel);
}

template <typename Effect>
[[kernel]] void image_warp(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    const metal::texture2d<half> source [[texture(1)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    const device void* const record [[buffer(1)]],
    const device half4* const colors [[buffer(2)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Layer_site at = texture_site<Effect>(pixel, uint2(output.get_width(), output.get_height()), source, frame, record, colors);
    output.write(load_record<Effect>(record, frame.size, [&] { return at.site.color; }, [&](const Effect effect) { return at.sample(effect(at)); }), pixel);
}
