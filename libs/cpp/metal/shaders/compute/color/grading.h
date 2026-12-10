#pragma once

#include "metal/shaders/compute/color/transfers.h"
#include "metal/shaders/shared/shader_types.h"
#ifdef __METAL_VERSION__
#include "metal/shaders/compute/color/tone.h"
#include "metal/shaders/shared/sampling.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Grading_style_code {
    grading_style_code_log,
    grading_style_code_linear,
    grading_style_code_video,
} Grading_style_code;

typedef enum Zone_curve_code {
    zone_curve_code_identity,
    zone_curve_code_forward,
    zone_curve_code_inverse,
    zone_curve_code_tailed,
} Zone_curve_code;

typedef enum Hue_curve_kind_code {
    hue_curve_kind_code_hue_hue,
    hue_curve_kind_code_hue_sat,
    hue_curve_kind_code_hue_lum,
    hue_curve_kind_code_lum_sat,
    hue_curve_kind_code_sat_sat,
    hue_curve_kind_code_lum_lum,
    hue_curve_kind_code_sat_lum,
    hue_curve_kind_code_hue_fx,
} Hue_curve_kind_code;

// --- [CONSTANTS] -----------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float hsy_knee = 0.15F;
constexpr constant float hsy_low_gain = 5.0F;
constexpr constant float hsy_max_luma = 0.01F;
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Grading_style_parameters {
    float saturation_scale;
    Grading_style_code style;
    Log_curve_parameters encoding;
} Grading_style_parameters;

typedef struct Primary_parameters {
    packed_float3 offset;
    float anchor;
    packed_float3 scale;
    float black;
    float white;
    packed_float3 power;
    packed_float3 luminance;
    float saturation;
    float vibrance;
    float clamp_black;
    float clamp_white;
} Primary_parameters;

typedef struct Tone_parameters {
    rasm_metal_table_texture zones;
    Grading_style_parameters style;
    uint32_t zone_count;
} Tone_parameters;

typedef struct Rgb_curve_parameters {
    rasm_metal_table_texture curves;
    Grading_style_parameters style;
    float preserve_hue;
} Rgb_curve_parameters;

typedef struct Hue_curve_parameters {
    rasm_metal_table_texture curves;
    Grading_style_parameters style;
    packed_float3 luminance;
} Hue_curve_parameters;

typedef struct Hue_range_parameters {
    packed_float3 center;
    packed_float3 width;
    packed_float3 softness;
    Grading_style_parameters style;
    packed_float3 luminance;
    float shift;
    float saturation;
    float gain;
    uint32_t isolated;
} Hue_range_parameters;

typedef struct Wheels_parameters {
    packed_float4 global;
    packed_float4 shadows;
    packed_float4 midtones;
    packed_float4 highlights;
    float shadows_end;
    float highlights_start;
    float highlights_width;
    packed_float3 luminance;
} Wheels_parameters;

typedef struct Ramp_parameters {
    packed_float3 luminance;
    float offset;
    rasm_metal_table_texture colors;
    rasm_metal_table_texture opacity;
} Ramp_parameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto style_encoded(const Grading_style_parameters style, const float3 linear) -> float3 { return style.style == grading_style_code_linear ? log_curve_forward(style.encoding, linear) : linear; }

inline auto style_decoded(const Grading_style_parameters style, const float3 encoded) -> float3 {
    return style.style == grading_style_code_linear ? log_curve_inverse(style.encoding, encoded) : encoded;
}

inline auto hsy_blend(const float luma) -> float { return metal::saturate((luma - 0.1F * hsy_max_luma) / (0.9F * hsy_max_luma)); }

inline auto hsy_saturation(const Grading_style_parameters style, const float3 rgb, const float luma) -> float {
    const float3 distances = metal::abs(rgb - luma);
    const float distance = distances.r + distances.g + distances.b;
    const float bright = distance / metal::max(0.07F * distance + 1e-6F, hsy_knee + (rgb.r + rgb.g + rgb.b));
    return style.saturation_scale * (style.style == grading_style_code_linear ? metal::mix(distance * hsy_low_gain, bright, hsy_blend(luma)) : distance);
}

inline auto hsy_gain(const Grading_style_parameters style, const float3 hsy, const float3 chroma) -> float {
    const float3 distances = metal::abs(chroma);
    const float distance = distances.r + distances.g + distances.b;
    const auto solved = [&]() {
        const float scaled = hsy.y / style.saturation_scale;
        const float alpha = hsy_blend(hsy.z);
        const float knee = hsy_knee + 3.0F * hsy.z;
        const float excess = chroma.r + chroma.g + chroma.b;
        const float low = distance * hsy_low_gain * (1.0F - alpha);
        const float b = low * knee + distance * alpha - scaled * excess;
        const float c = -scaled * knee;
        const float root = metal::sqrt(b * b - 4.0F * low * excess * c);
        const float2 gains = 2.0F * c / (float2(-root, root) - b);
        const float blended = metal::select(gains.y, gains.x, gains.x >= 0.0F);
        const float bright = metal::min(scaled * knee / metal::max(distance - scaled * excess, 1e-6F), 50.0F);
        return metal::select(metal::select(blended, scaled / metal::max(low, 1e-10F), alpha == 0.0F), bright, alpha == 1.0F);
    };
    return style.style == grading_style_code_linear ? solved() : hsy.y / metal::max(distance * style.saturation_scale, 1e-10F);
}

inline auto to_hsy(const float3 rgb, const float3 weights, const Grading_style_parameters style) -> float3 {
    const float luma = metal::dot(rgb, weights);
    const float high = metal::max3(rgb.r, rgb.g, rgb.b);
    const float low = metal::min3(rgb.r, rgb.g, rgb.b);
    const float3 sextants = float3(1.0F, 3.0F, 5.0F) + (rgb.gbr - rgb.brg) / (high - low);
    const float sextant = metal::select(metal::select(sextants.b, sextants.g, rgb.g >= high), sextants.r, rgb.r >= high);
    return float3(metal::select(0.0F, sextant / 6.0F, high > low), hsy_saturation(style, rgb, luma), luma);
}

inline auto from_hsy(const float3 hsy, const float3 weights, const Grading_style_parameters style) -> float3 {
    const float sextant = metal::fract(hsy.x - 1.0F / 6.0F + metal::select(0.0F, 0.5F, hsy.z < 0.0F)) * 6.0F;
    const float3 hexcone = metal::saturate(float3(-1.0F, 2.0F, 2.0F) + float3(1.0F, -1.0F, -1.0F) * metal::abs(sextant - float3(3.0F, 2.0F, 4.0F)));
    const float weight = metal::max(metal::dot(hexcone, weights), 1e-6F);
    const float3 chroma = metal::select(hexcone / weight - 1.0F, hexcone * (hsy.z / weight) - hsy.z, bool3(hsy.z != 0.0F));
    return hsy.z + hsy_gain(style, hsy, chroma) * chroma;
}

template <typename T>
inline auto smooth_edge(const T low, const T high, const T x) -> T {
    return metal::select(T(x > low), metal::smoothstep(low, high, x), high > low);
}

template <typename Knot>
inline auto curve_knots(const uint count, const float t, const Knot knot) -> metal::float2x3 {
    const uint above = partition_point(0U, count, [&](const uint index) { return knot(index).x <= t; });
    return metal::float2x3(knot(metal::max(above, 1U) - 1U), knot(metal::min(above, count - 1U)));
}

inline auto zone_curve(const rasm_metal_table_texture zones, const uint row, const float t) -> float {
    const float4 header = zones.read(uint2(0U, row));
    const Zone_curve_code mode = static_cast<Zone_curve_code>(uint(header.x));
    const float4 tail = mode == zone_curve_code_tailed ? zones.read(uint2(1U, row)) : float4(NAN);
    const auto solved = [=]() {
        const bool forward = mode == zone_curve_code_forward;
        const float at = metal::select((t - header.y) * header.z + header.y, t, forward);
        const metal::float2x3 knots = curve_knots(uint(zones.read(uint2(2U, row)).x), at, [&](const uint index) {
            const float3 knot = zones.read(uint2(3U + index, row)).xyz;
            return metal::select(knot.yxz, knot, bool3(forward));
        });
        const float3 near = knots[0];
        const float3 span = knots[1] - near;
        const float curvature = metal::select(0.5F * span.z / metal::select(span.y, span.x, forward), 0.0F, span.x == 0.0F);
        const float d = at - near.x;
        const float value = near.y + metal::select(2.0F * d / (near.z + metal::sqrt(near.z * near.z + 4.0F * curvature * d)), d * (near.z + d * curvature), forward);
        return metal::select((value - header.y) / header.z + header.y, value, forward);
    };
    return mode == zone_curve_code_identity ? t : t >= tail.x ? (tail.y * t + tail.z) * t + tail.w : solved();
}

inline auto tone_applied(const float3 color, const Tone_parameters parameters) -> float3 {
    const auto curved = [&](const float3 t, const uint3 rows) {
        return float3(zone_curve(parameters.zones, rows.r, t.r), zone_curve(parameters.zones, rows.g, t.g), zone_curve(parameters.zones, rows.b, t.b));
    };
    const auto graded = [&](const auto& self, const float3 held, const uint zone) -> float3 {
        return zone < parameters.zone_count ? self(self, curved(curved(held, 4U * zone + uint3(0U, 1U, 2U)), uint3(4U * zone + 3U)), zone + 1U) : held;
    };
    return style_decoded(parameters.style, graded(graded, style_encoded(parameters.style, color), 0U));
}

inline auto curve_value(const rasm_metal_table_texture curves, const uint row, const float t, const float identity) -> float {
    const float4 header = curves.read(uint2(0U, row));
    const auto solved = [header, curves, row, t]() {
        const float whole = metal::select(0.0F, metal::floor(t), header.z != 0.0F);
        const float at = t - whole;
        const metal::float2x3 knots = curve_knots(uint(header.x), at, [&](const uint index) { return curves.read(uint2(1U + index, row)).xyz; });
        const float3 near = knots[0];
        const float3 far = knots[1];
        const float width = far.x - near.x;
        const float secant = (far.y - near.y) / width;
        const float d = at - near.x;
        const float slope = near.z + d * ((3.0F * secant - 2.0F * near.z - far.z) / width + d * ((near.z + far.z - 2.0F * secant) / (width * width)));
        return whole * header.y + (near.y + d * metal::select(slope, near.z, width == 0.0F));
    };
    return header.x != 0.0F ? solved() : identity;
}

inline auto rgb_curve_applied(const float3 color, const Rgb_curve_parameters parameters) -> float3 {
    const auto shaped = [&](const float3 t, const uint3 rows) {
        return float3(curve_value(parameters.curves, rows.r, t.r, t.r), curve_value(parameters.curves, rows.g, t.g, t.g), curve_value(parameters.curves, rows.b, t.b, t.b));
    };
    const float3 curved = shaped(style_encoded(parameters.style, color), uint3(0U, 1U, 2U));
    const float3 mastered = style_decoded(parameters.style, shaped(curved, uint3(3U)));
    return parameters.preserve_hue == 0.0F ? mastered : preserve_hue(style_decoded(parameters.style, curved), mastered, parameters.preserve_hue);
}

inline auto hue_curve_applied(const float3 color, const Hue_curve_parameters parameters) -> float3 {
    const rasm_metal_table_texture curves = parameters.curves;
    const float3 weights = float3(parameters.luminance);
    const float3 hsy = to_hsy(color, weights, parameters.style);
    const float level = style_encoded(parameters.style, float3(hsy.z)).x;
    const auto gain = [&](const Hue_curve_kind_code kind, const float t) { return metal::max(curve_value(curves, kind, t, 1.0F), 0.0F); };
    const float saturation = metal::max(curve_value(curves, hue_curve_kind_code_sat_sat, hsy.y, hsy.y), 0.0F) * gain(hue_curve_kind_code_lum_sat, level) * gain(hue_curve_kind_code_hue_sat, hsy.x);
    const float luma_gain = 1.0F - (1.0F - gain(hue_curve_kind_code_hue_lum, hsy.x)) * metal::min(saturation, 1.0F);
    const float saturation_gain = gain(hue_curve_kind_code_sat_lum, saturation);
    const float luma = style_decoded(parameters.style, float3(curve_value(curves, hue_curve_kind_code_lum_lum, level, level))).x;
    const float graded = metal::select(luma * luma_gain * saturation_gain, luma + (luma_gain + saturation_gain - 2.0F) * 0.1F, parameters.style.style == grading_style_code_log);
    const float hue = metal::fract(curve_value(curves, hue_curve_kind_code_hue_hue, hsy.x, hsy.x));
    return from_hsy(float3(hue + curve_value(curves, hue_curve_kind_code_hue_fx, hue, 0.0F), saturation, graded), weights, parameters.style);
}

inline auto hue_range_applied(const float3 color, const Hue_range_parameters parameters) -> float3 {
    const float3 weights = float3(parameters.luminance);
    const float3 hsy = to_hsy(color, weights, parameters.style);
    const float3 offset = float3(hsy.x, hsy.y, style_encoded(parameters.style, float3(hsy.z)).x) - float3(parameters.center);
    const float3 outside = metal::abs(offset - float3(metal::rint(offset.x), 0.0F, 0.0F)) - 0.5F * float3(parameters.width);
    const float3 inside = 1.0F - smooth_edge(float3(0.0F), float3(parameters.softness), outside);
    const float membership = inside.x * inside.y * inside.z;
    return parameters.isolated != 0U ? metal::mix(float3(hsy.z), color, membership)
                                     : metal::mix(color, from_hsy(float3(hsy.x + parameters.shift, hsy.y * parameters.saturation, hsy.z), weights, parameters.style) * parameters.gain, membership);
}

inline auto primary_applied(const float3 color, const Primary_parameters parameters) -> float3 {
    const float3 power = float3(parameters.power);
    const float span = parameters.white - parameters.black;
    const float3 shifted = (color + float3(parameters.offset) - parameters.anchor) * float3(parameters.scale) + (parameters.anchor - parameters.black);
    const float3 rgb = (metal::all(power == 1.0F) ? shifted : metal::copysign(metal::powr(metal::abs(shifted) / span, power), shifted) * span) + parameters.black;
    const float high = metal::max3(rgb.r, rgb.g, rgb.b);
    const float low = metal::max(metal::min3(rgb.r, rgb.g, rgb.b), 0.0F);
    const float spread = metal::select(1.0F, 1.0F - low / high, high > 0.0F);
    const float muted = metal::select(spread * spread * 0.5F, (1.0F - spread) * (1.0F - spread), parameters.vibrance > 0.0F);
    const float chroma = parameters.saturation * (1.0F + parameters.vibrance * muted);
    return metal::clamp(metal::mix(float3(metal::dot(float3(parameters.luminance), rgb)), rgb, chroma), parameters.clamp_black, parameters.clamp_white);
}

inline auto wheel_product(const float4 wheel) -> float3 { return wheel.rgb * wheel.a; }

inline auto wheels_applied(const float3 color, const Wheels_parameters parameters) -> float3 {
    const float luma = metal::dot(float3(parameters.luminance), color);
    const auto [lifted, raised] = smooth_edge(float2(0.0F, parameters.highlights_start), float2(parameters.shadows_end, parameters.highlights_start + parameters.highlights_width), float2(luma));
    return color * wheel_product(float4(parameters.global))
           * (wheel_product(float4(parameters.shadows)) * (1.0F - lifted) + wheel_product(float4(parameters.midtones)) * lifted * (1.0F - raised)
              + wheel_product(float4(parameters.highlights)) * lifted * raised);
}

inline auto ramp_applied(const float3 color, const Ramp_parameters parameters) -> float3 {
    const float luma = metal::dot(float3(parameters.luminance), color);
    const float position = metal::copysign(metal::powr(metal::abs(luma), 1.0F / 3.0F), luma);
    const auto mapped = [&](const rasm_metal_table_texture table) { return ramp_sample(table, 0U, table.get_width(), parameters.offset, position); };
    return metal::mix(color, mapped(parameters.colors).rgb, mapped(parameters.opacity).x);
}
#endif
