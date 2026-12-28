#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/primitives.h"
#else
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float3 rec709_luma_weights(0.2126F, 0.7152F, 0.0722F);
constexpr constant metal::float3x3 srgb_to_display_p3(float3(0.82246197F, 0.03319420F, 0.01708263F), float3(0.17753803F, 0.96680580F, 0.07239744F), float3(0.0F, 0.0F, 0.91051993F));
constexpr constant metal::float3x3 srgb_to_bt2020(float3(0.62740390F, 0.06909729F, 0.01639144F), float3(0.32928304F, 0.91954040F, 0.08801331F), float3(0.04331307F, 0.01136232F, 0.89559525F));
constexpr constant metal::float3x3 bt2020_to_srgb(float3(1.66049100F, -0.12455047F, -0.01815076F), float3(-0.58764114F, 1.13289990F, -0.10057890F), float3(-0.07284986F, -0.00834942F, 1.11872966F));
constexpr constant metal::float3x3 display_p3_to_srgb(float3(1.22494018F, -0.04205695F, -0.01963755F), float3(-0.22494018F, 1.04205695F, -0.07863605F), float3(0.0F, 0.0F, 1.09827360F));
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) metal_display_encoding : uint32_t {
    metal_display_encoding_linear_srgb,
    metal_display_encoding_linear_display_p3,
    metal_display_encoding_display_p3,
    metal_display_encoding_srgb,
    metal_display_encoding_linear_bt2020
} metal_display_encoding;

typedef enum __attribute__((enum_extensibility(closed))) metal_pixel_alpha : uint32_t { metal_pixel_alpha_premultiplied, metal_pixel_alpha_straight, metal_pixel_alpha_opaque } metal_pixel_alpha;

typedef struct metal_pixel_encoding {
    metal_display_encoding encoding;
    metal_pixel_alpha alpha;
} metal_pixel_encoding;

static_assert(sizeof(metal_pixel_encoding) == 8U && alignof(metal_pixel_encoding) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [ALPHA]

template <typename T>
static inline auto premultiply(const metal::vec<T, 4> straight, const T coverage = T(1)) -> metal::vec<T, 4> {
    const T alpha = straight.a * coverage;
    return metal::vec<T, 4>(straight.rgb * alpha, alpha);
}

template <typename T>
static inline auto unpremultiply(const metal::vec<T, 4> color) -> metal::vec<T, 4> {
    return color.a > T(0) ? metal::vec<T, 4>(metal::vec<T, 3>(float3(color.rgb) / float(color.a)), color.a) : metal::vec<T, 4>(T(0));
}

template <typename T>
static inline auto translucency(const T alpha) -> T {
    return alpha > T(0) && alpha < T(1) ? alpha : T(1);
}

template <typename T>
static inline auto premultiply_translucent(const metal::vec<T, 4> straight) -> metal::vec<T, 4> {
    return metal::vec<T, 4>(straight.rgb * translucency(straight.a), straight.a);
}

template <typename T>
static inline auto unpremultiply_translucent(const metal::vec<T, 4> color) -> metal::vec<T, 4> {
    return metal::vec<T, 4>(metal::vec<T, 3>(float3(color.rgb) / float(translucency(color.a))), color.a);
}

template <typename T, typename Map>
static inline auto map_unpremultiplied(const metal::vec<T, 4> color, const Map map) -> metal::vec<T, 4> {
    const T scale = translucency(color.a);
    return metal::vec<T, 4>(map(color.rgb / scale) * scale, color.a);
}

// --- [LEVELS]

template <typename T>
static inline auto channel_fraction(const T value, const T first, const T last) -> T {
    const auto wide = metal::isinf(last - first) && metal::isfinite(first) && metal::isfinite(last);
    const auto offset = [&](const T end) { return metal::select(end - first, 0.5F * end - 0.5F * first, wide); };
    const T span = offset(last);
    return metal::saturate(metal::select(T(0.0F), offset(value) / metal::select(span, T(1.0F), span == 0.0F), span != 0.0F));
}

template <typename T>
static inline auto rec709_luma(const metal::vec<T, 3> rgb) -> T {
    return metal::dot(rgb, metal::vec<T, 3>(rec709_luma_weights));
}

template <typename T>
static inline auto straight_luma(const metal::vec<T, 4> premultiplied) -> T {
    return rec709_luma(unpremultiply_translucent(premultiplied).rgb);
}

static inline auto soft_knee(const float level, const float threshold, const float knee) -> float {
    const float rise = metal::max(knee - metal::abs(level - threshold), 0.0F);
    return metal::max(level - threshold, 0.0F) + (knee > 0.0F ? 0.25F * rise * (rise / knee) : 0.0F);
}

static inline auto bright_light(const float3 color, const float threshold, const float knee) -> float3 {
    const float peak = metal::max3(color.r, color.g, color.b);
    const float passed = soft_knee(peak, threshold, metal::min(knee, threshold));
    return peak > 0.0F && passed > 0.0F ? color * (metal::isinf(peak) ? 1.0F : passed / peak) : float3(0.0F);
}

// --- [CHROMATICITIES]

static inline auto tristimulus(const float2 chromaticity) -> float3 { return float3(chromaticity, 1.0F - chromaticity.x - chromaticity.y) / chromaticity.y; }

static inline auto primary_amounts(const metal::float3x3 primaries, const float3 target) -> float3 {
    const metal::float3x3 facing(metal::cross(primaries[1], primaries[2]), metal::cross(primaries[2], primaries[0]), metal::cross(primaries[0], primaries[1]));
    return target * facing / metal::dot(primaries[0], facing[0]);
}

static inline auto primary_basis(const float2 red, const float2 green, const float2 blue, const float2 white) -> metal::float3x3 {
    const metal::float3x3 pure(tristimulus(red), tristimulus(green), tristimulus(blue));
    const float3 share = primary_amounts(pure, tristimulus(white));
    return metal::float3x3(pure[0] * share.x, pure[1] * share.y, pure[2] * share.z);
}

static inline auto xyz_to_srgb(const float3 xyz) -> float3 { return primary_amounts(primary_basis(float2(0.64F, 0.33F), float2(0.3F, 0.6F), float2(0.15F, 0.06F), float2(0.3127F, 0.329F)), xyz); }

// --- [TRANSFER]

static inline auto srgb_encoded(const float3 linear) -> float3 {
    const float3 magnitude = metal::abs(linear);
    const float3 upper = metal::fma(float3(1.055F), metal::precise::powr(magnitude, float3(1.0F / 2.4F)), float3(-0.055F));
    return metal::copysign(metal::select(12.92F * magnitude, upper, magnitude > 0.0031308F), linear);
}

static inline auto srgb_decoded(const float3 encoded) -> float3 {
    const float3 magnitude = metal::abs(encoded);
    const float3 upper = metal::precise::powr((magnitude + 0.055F) * (1.0F / 1.055F), float3(2.4F));
    return metal::copysign(metal::select(magnitude * (1.0F / 12.92F), upper, magnitude > 0.04045F), encoded);
}

static inline auto transferred(const metal_display_encoding encoding) -> bool { return encoding == metal_display_encoding_display_p3 || encoding == metal_display_encoding_srgb; }

static inline auto wide_gamut(const metal_display_encoding encoding) -> bool { return encoding == metal_display_encoding_linear_display_p3 || encoding == metal_display_encoding_display_p3; }

static inline auto linear_encoding(const metal_display_encoding encoding) -> metal_display_encoding {
    return !transferred(encoding) ? encoding : wide_gamut(encoding) ? metal_display_encoding_linear_display_p3 : metal_display_encoding_linear_srgb;
}

static inline auto gamut_encoded(const float3 rgb, const metal_display_encoding encoding) -> float3 {
    return wide_gamut(encoding) ? srgb_to_display_p3 * rgb : encoding == metal_display_encoding_linear_bt2020 ? srgb_to_bt2020 * rgb : rgb;
}

static inline auto gamut_decoded(const float3 rgb, const metal_display_encoding encoding) -> float3 {
    return wide_gamut(encoding) ? display_p3_to_srgb * rgb : encoding == metal_display_encoding_linear_bt2020 ? bt2020_to_srgb * rgb : rgb;
}

static inline auto gamut_converted(const float3 rgb, const metal_display_encoding source, const metal_display_encoding target) -> float3 {
    const bool shared = wide_gamut(source) == wide_gamut(target) && (source == metal_display_encoding_linear_bt2020) == (target == metal_display_encoding_linear_bt2020);
    return shared ? rgb : gamut_encoded(gamut_decoded(rgb, source), target);
}

static inline auto display_encoded(const float3 rgb, const metal_display_encoding encoding) -> float3 {
    const float3 linear = gamut_encoded(rgb, encoding);
    return transferred(encoding) ? srgb_encoded(linear) : linear;
}

static inline auto display_decoded(const float3 rgb, const metal_display_encoding encoding) -> float3 { return gamut_decoded(transferred(encoding) ? srgb_decoded(rgb) : rgb, encoding); }

template <bool Encode>
static inline auto display_associated(const float4 color, const metal_display_encoding encoding) -> float4 {
    const auto transfer = [encoding](const float3 rgb) { return Encode ? display_encoded(rgb, encoding) : display_decoded(rgb, encoding); };
    return transferred(encoding) ? map_unpremultiplied(color, transfer) : float4(transfer(color.rgb), color.a);
}

static inline auto display_encoded_premultiplied(const float4 color, const metal_display_encoding encoding) -> float4 { return display_associated<true>(color, encoding); }

static inline auto display_decoded_premultiplied(const float4 color, const metal_display_encoding encoding) -> float4 { return display_associated<false>(color, encoding); }

template <bool Encode>
static inline auto display_pixel(const float4 pixel, const metal_pixel_encoding stored) -> float4 {
    const auto transfer = [&](const float3 rgb) { return Encode ? display_encoded(rgb, stored.encoding) : display_decoded(rgb, stored.encoding); };
    switch (stored.alpha) {
    case metal_pixel_alpha_premultiplied:
        return display_associated<Encode>(pixel, stored.encoding);
    case metal_pixel_alpha_straight:
        return Encode ? float4(transfer(unpremultiply(pixel).rgb), pixel.a) : premultiply(float4(transfer(pixel.rgb), pixel.a));
    case metal_pixel_alpha_opaque:
        return float4(transfer(pixel.rgb), 1.0F);
    }
}

static inline auto display_decoded(const float4 pixel, const metal_pixel_encoding stored) -> float4 { return display_pixel<false>(pixel, stored); }

static inline auto display_encoded(const float4 pixel, const metal_pixel_encoding stored) -> float4 { return display_pixel<true>(pixel, stored); }

static inline auto power_curve_with_toe(const float3 magnitude, const float3 power, const float3 offset, const bool forward) -> float3 {
    const float3 spread = 1.0F + offset;
    const bool3 has_toe = offset > 0.0F && power > 1.0F;
    const float3 knee = metal::select(float3(1.0F), offset, has_toe) / metal::select(float3(1.0F), power - 1.0F, has_toe);
    const float3 gain = power / spread;
    const float3 slope = gain * metal::powr(knee * gain, power - 1.0F);
    const bool3 upper = has_toe && magnitude >= (forward ? knee : knee * slope);
    const float3 sample = metal::select(metal::max(magnitude, 0.0F), forward ? (magnitude + offset) / spread : magnitude, upper);
    const float3 raised = metal::fast::powr(sample, forward ? power : 1.0F / power);
    return metal::select(forward ? raised : metal::select(raised, spread * raised - offset, upper), forward ? magnitude * slope : magnitude / slope, has_toe && !upper);
}

// --- [QUANTIZATION]

template <typename Decode>
static inline auto quantized(const float3 code, const float levels, const float3 lift, const Decode decode) -> float3 {
    const float3 scaled = metal::saturate(code) * levels;
    const float3 below = metal::min(metal::floor(scaled), metal::max(levels - 1.0F, 0.0F));
    const float3 darker = decode(below / levels);
    const float3 share = safe_div(decode(scaled / levels) - darker, decode((below + 1.0F) / levels) - darker);
    return metal::clamp(metal::floor(below + share + 0.5F + lift), 0.0F, levels) / levels;
}

template <typename Decode>
static inline auto quantized_associated(const float4 color, const float levels, const float3 lift, const Decode decode) -> float4 {
    return float4(metal::select(color.rgb, metal::min(quantized(color.rgb, levels, lift, decode), color.a), color.rgb >= 0.0F && color.rgb <= color.a), color.a);
}

#endif
