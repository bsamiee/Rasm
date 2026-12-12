#include "materials/fluted_optics.h"
#include "materials/material_field.h"
#include "surface.h"

// --- [OPERATIONS] ------------------------------------------------------------------------

static inline auto finish_inline(const float2 position, const half4 current, const float4 bounds, const device float* const values, const int count, const uint encoding, const float coverage)
    -> half4 {
    const Surface_words words{values};
    const float2 dx = metal::dfdx(position);
    const float2 dy = metal::dfdy(position);
    const float4 straight = unpremultiply(float4(current));
    const float3 source = display_decoded(straight.rgb, encoding);
    const float luminance = rec709_luma(source);
    const float2 source_slope = float2(metal::dfdx(luminance), metal::dfdy(luminance));
    const auto finished = [&]() {
        const Material_field field = material_field(words);
        const float4 domain = words[7];
        const Surface_location location{
            float3((position - bounds.xy) * domain.w, 0.0F) + words[11U + uint(words[10].y) * 2U].xyz,
            float3(dx * domain.w, 0.0F),
            float3(dy * domain.w, 0.0F),
        };
        const bool source_driven = field.control.x >= float(Finish_kind::lit);
        const Surface_material authored = sample_material(field, location);
        const float4 base = source_driven && field.first.y > 0.5F ? float4(source, 1.0F) : authored.color;
        const bool liquid_mask = uint(field.control.x) == uint(Finish_kind::liquid) && field.third.x > 0.5F;
        const float height = liquid_mask ? authored.height * metal::smoothstep(0.02F, 0.92F, float(current.a)) : authored.height;
        const Surface_material surface = field.built(base, height, authored.grain, authored.roughness, authored.anisotropy_weight);
        const float2 geometry = float2(metal::dfdx(height), metal::dfdy(height));
        const float2 slopes = source_driven ? field.first.x * source_slope : geometry;
        const float3 normal = height_normal(slopes, float2(metal::fast::length(location.dx), metal::fast::length(location.dy)));
        const float variance = metal::min(0.5F, 0.2F * metal::length_squared(metal::fwidth(normal)));
        const float4 film = words[9];
        const auto filmed = [&]() {
            const float3 reflectance = film_reflectance(field.first.z, float3(film.x + field.first.w * luminance, film.yz));
            return base.rgb + film.w * reflectance * (1.0F - base.rgb);
        };
        const float3 lit = field.control.x == float(Finish_kind::film) ? filmed() : finish_color(surface, normal, variance, words);
        const float4 composite = metal::mix(premultiply(float4(source, straight.a)), premultiply(float4(lit, straight.a * base.a)), coverage * words[10].z);
        const float4 mixed = unpremultiply(composite);
        return half4(premultiply(float4(display_encoded(mixed.rgb, encoding), mixed.a)));
    };
    return count >= 48 ? finished() : current;
}

[[stitchable]] half4 material_finish(
    const float2 position, const half4 current, const float4 bounds, const device float* const values, const int count, const half4 gray, const half4 red, const float4 shape, const float4 control) {
    return finish_inline(position, current, bounds, values, count, swiftui_display_encoding(gray, red), analytic_coverage(position, bounds, shape, control));
}

[[stitchable]] half4 image_material_finish(const float2 position,
    const half4 current,
    const float4 bounds,
    const device float* const values,
    const int count,
    const half4 gray,
    const half4 red,
    const float4,
    const float4 control,
    const metal::texture2d<half> image) {
    return finish_inline(position, current, bounds, values, count, swiftui_display_encoding(gray, red), texture_coverage(swiftui_normalized_uv(position, bounds), bounds.zw, control, image));
}

[[stitchable]] half4 fluted_glass_finish(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device float* const values, const int count) {
    const Surface_words words{values};
    const Surface_location at{float3(position, 0.0F), float3(metal::dfdx(position), 0.0F), float3(metal::dfdy(position), 0.0F)};
    const auto tap = [&](const float2 p) { return swiftui_sample_clamped(layer, p, bounds); };
    return count >= 12 ? half4(fluted_glass(tap, at, words)) : tap(position);
}
