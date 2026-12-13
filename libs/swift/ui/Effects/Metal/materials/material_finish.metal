#include "materials/fluted_optics.h"
#include "materials/material_field.h"

// --- [OPERATIONS] ------------------------------------------------------------------------

template <typename Image>
static inline auto texel_size(const Image image) -> uint2 {
    return uint2(image.get_width(), image.get_height());
}

static inline auto film_color(const Surface_material sample, const Surface_words words, const float4 optics) -> float3 {
    const float3 reflected = film_reflectance(optics.y, float3(optics.x, words[9].yz));
    return metal::mix(sample.color.rgb, reflected + (1.0F - reflected) * sample.color.rgb, words[9].w);
}

static inline auto material_channels(const Surface_location location, const Surface_words words, const Surface_material surface, const float3 normal, const float variance) -> float4 {
    const uint output = uint(words[10].w);
    const uint encoding = uint(words[8].w);
    const float opacity = surface.color.a * words[10].z;
    const auto real_normal = [&]() {
        const auto [axis, tangent, bitangent] = surface_frame(location);
        return float4(metal::float3x3(tangent, bitangent, axis) * normal, opacity);
    };
    const auto shade = [&]() {
        const float4 film = words[9];
        const float3 color = uint(words[0].x) == uint(Finish_kind::film) ? film_color(surface, words, float4(film.x, words[1].z, 0.0F, 0.0F)) : finish_color(surface, normal, variance, words);
        return premultiply(float4(display_encoded(color, encoding), opacity));
    };
    return output == 1U   ? float4(surface.height, surface.roughness, surface.metalness, opacity)
           : output == 2U ? real_normal()
           : output == 3U ? float4(display_encoded(surface.color.rgb, encoding), opacity)
                          : shade();
}

template <typename Sampler>
static inline auto evaluate_material(const Surface_location at, const Surface_words words, const Sampler sample) -> float4 {
    const Surface_material here = sample(at.point);
    const float2 slope = material_slope(at, here.height, [&](const float3 p) { return sample(p).height; });
    const float2 span = float2(metal::fast::length(at.dx), metal::fast::length(at.dy));
    const float3 normal = height_normal(slope, span);
    const float variance = metal::min(0.5F, 0.18F * metal::length_squared(slope / metal::max(span, 1e-6F)));
    return material_channels(at, words, here, normal, variance);
}

// --- [COMPOSITION] -----------------------------------------------------------------------

[[kernel]] void finish_material_planar(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const device float* const values [[buffer(0)]], const uint2 pixel [[thread_position_in_grid]]) {
    const Surface_words words{values};
    const Material_field field = material_field(words);
    const float4 domain = words[11U + uint(words[10].y) * 2U];
    const float scale = field.finish.w * domain.w;
    const Surface_location at{domain.xyz + float3((float2(pixel) + 0.5F) * scale, 0.0F), float3(scale, 0.0F, 0.0F), float3(0.0F, scale, 0.0F)};
    output.write(evaluate_material(at, words, [&](const float3 p) { return sample_material(field, {p, at.dx, at.dy}); }), pixel);
}

[[kernel]] void finish_material_projected(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const device float* const values [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Surface_words words{values};
    const Material_field field = material_field(words);
    const float4 p = positions.read(pixel);
    const uint2 last = texel_size(positions) - 1U;
    const auto difference = [&](const uint2 step) {
        const float4 ahead = positions.read(metal::min(last, pixel + step));
        const uint2 before = pixel - metal::min(pixel, step);
        const float4 back = positions.read(before);
        return metal::any(pixel + step > last) || ahead.w <= 0.0F ? (back.w > 0.0F ? p.xyz - back.xyz : float3(0.0F)) : ahead.xyz - p.xyz;
    };
    const Surface_location at{p.xyz, difference(uint2(1, 0)), difference(uint2(0, 1))};
    const auto rendered = [&]() {
        const float4 result = evaluate_material(at, words, [&](const float3 q) { return sample_material(field, {q, at.dx, at.dy}); });
        return uint(words[10].w) == 0U ? result * p.w : float4(result.rgb, result.a * p.w);
    };
    output.write(p.w > 0.0F ? rendered() : float4(0.0F), pixel);
}

[[kernel]] void finish_lit_field(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> base [[texture(1)]],
    metal::texture2d<float, metal::access::read> geometry [[texture(2)]],
    const device float* const values [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Surface_words words{values};
    const Material_field field = material_field(words);
    const uint2 last = texel_size(geometry) - 1U;
    const float4 height = geometry.read(pixel);
    const float4 ahead = geometry.read(metal::min(pixel + uint2(1, 0), last));
    const float4 top = geometry.read(metal::min(pixel + uint2(0, 1), last));
    const float2 difference = float2(ahead.x - height.x, top.x - height.x) * field.first.x;
    const float scale = field.finish.w * words[11U + uint(words[10].y) * 2U].w;
    const float3 derived = height_normal(difference, float2(scale));
    const float3 normal = field.first.z > 0.5F ? safe_normalize(height.xyz) : derived;
    const float variance =
        field.first.z > 0.5F ? 0.25F * (metal::length_squared(ahead.xyz - height.xyz) + metal::length_squared(top.xyz - height.xyz)) : 0.2F * metal::length_squared(difference / scale);
    const float4 source = unpremultiply(base.read(pixel));
    const float4 color = float4(display_decoded(source.rgb, uint(field.first.w)), source.a);
    const Surface_material surface = field.built(color, height.x, float2(1.0F, 0.0F), field.finish.x);
    const float3 lit = metal::mix(color.rgb, finish_color(surface, normal, variance, words), words[10].z);
    output.write(premultiply(float4(display_encoded(lit, uint(words[8].w)), color.a)), pixel);
}

[[kernel]] void finish_film_map(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> base [[texture(1)]],
    metal::texture2d<float, metal::access::read> thickness_and_angle [[texture(2)]],
    const device float* const values [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const Surface_words words{values};
    const float4 source = unpremultiply(base.read(pixel));
    const Surface_material surface{float4(display_decoded(source.rgb, uint(words[1].w)), source.a), 0.0F, float2(1.0F, 0.0F), 0.0F, 0.0F, 0.0F, 1.0F};
    const float2 field = thickness_and_angle.read(pixel).xy;
    const float4 film = words[9];
    const float3 color = film_color(surface, words, float4(field.x * film.x, field.y, 0.0F, 0.0F));
    const float3 mixed = metal::mix(surface.color.rgb, color, words[10].z);
    output.write(premultiply(float4(display_encoded(mixed, uint(words[8].w)), surface.color.a)), pixel);
}

[[kernel]] void finish_fluted_glass(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> source [[texture(1)]],
    const device float* const values [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const Surface_words words{values};
    const Surface_location at{float3(float2(pixel) + 0.5F, 0.0F), float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F)};
    const auto tap = [&](const float2 p) { return source.sample(linear, p); };
    output.write(fluted_glass(tap, at, words), pixel);
}
