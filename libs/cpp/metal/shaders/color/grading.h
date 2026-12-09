#pragma once

#include "metal/shaders/color/transfers.h"
#include "metal/shaders/shared/shader_types.h"
#ifdef __METAL_VERSION__
#include "metal/shaders/color/tone.h"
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
    Grading_style_parameters style;
    rasm_metal_table_texture zones;
} Tone_parameters;

typedef struct Rgb_curve_parameters {
    Grading_style_parameters style;
    float preserve_hue;
    rasm_metal_table_texture curves;
} Rgb_curve_parameters;

typedef struct Hue_curve_parameters {
    Grading_style_parameters style;
    packed_float3 luminance;
    rasm_metal_table_texture curves;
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
inline auto style_encoded(const device Grading_style_parameters& style, const float3 linear) -> float3 {
    switch (style.style) {
    case grading_style_code_log:
    case grading_style_code_video:
        return linear;
    case grading_style_code_linear:
        return log_curve_forward(style.encoding, linear);
    }
}

inline auto style_decoded(const device Grading_style_parameters& style, const float3 encoded) -> float3 {
    switch (style.style) {
    case grading_style_code_log:
    case grading_style_code_video:
        return encoded;
    case grading_style_code_linear:
        return log_curve_inverse(style.encoding, encoded);
    }
}

inline auto hsy_blend(const float luma) -> float { return metal::clamp((luma - 0.1F * hsy_max_luma) / (0.9F * hsy_max_luma), 0.0F, 1.0F); }

inline auto hsy_saturation(const device Grading_style_parameters& style, const float sum, const float luma, const float distance) -> float {
    switch (style.style) {
    case grading_style_code_log:
    case grading_style_code_video:
        return distance * style.saturation_scale;
    case grading_style_code_linear:
        return style.saturation_scale * metal::mix(distance * hsy_low_gain, distance / metal::max(0.07F * distance + 1e-6F, hsy_knee + sum), hsy_blend(luma));
    }
}

inline auto hsy_linear_gain(const device Grading_style_parameters& style, const float saturation, const float sum, const float luma, const float distance) -> float {
    const float scaled = saturation / style.saturation_scale;
    const float alpha = hsy_blend(luma);
    const float knee = hsy_knee + 3.0F * luma;
    const float excess = sum - 3.0F * luma;
    const float a = distance * hsy_low_gain * (1.0F - alpha) * excess;
    const float b = distance * hsy_low_gain * (1.0F - alpha) * knee + distance * alpha - scaled * excess;
    const float c = -scaled * knee;
    const float root = metal::sqrt(b * b - 4.0F * a * c);
    const float gain = 2.0F * c / (-root - b);
    return alpha == 1.0F   ? metal::min(scaled * knee / metal::max(distance - scaled * excess, 1e-6F), 50.0F)
           : alpha == 0.0F ? scaled / metal::max(distance * hsy_low_gain, 1e-10F)
           : gain >= 0.0F  ? gain
                           : 2.0F * c / (root - b);
}

inline auto hsy_gain(const device Grading_style_parameters& style, const float saturation, const float sum, const float luma, const float distance) -> float {
    switch (style.style) {
    case grading_style_code_log:
    case grading_style_code_video:
        return saturation / metal::max(distance * style.saturation_scale, 1e-10F);
    case grading_style_code_linear:
        return hsy_linear_gain(style, saturation, sum, luma, distance);
    }
}

inline auto to_hsy(const float3 rgb, const float3 weights, const device Grading_style_parameters& style) -> float3 {
    const float luma = metal::dot(rgb, weights);
    const float high = metal::max3(rgb.r, rgb.g, rgb.b);
    const float low = metal::min3(rgb.r, rgb.g, rgb.b);
    const float3 distance = metal::abs(rgb - luma);
    const float chroma = high - low;
    const float hue = high > low ? (rgb.r >= high ? 1.0F + (rgb.g - rgb.b) / chroma : rgb.g >= high ? 3.0F + (rgb.b - rgb.r) / chroma : 5.0F + (rgb.r - rgb.g) / chroma) / 6.0F : 0.0F;
    return float3(hue, hsy_saturation(style, rgb.r + rgb.g + rgb.b, luma, distance.r + distance.g + distance.b), luma);
}

inline auto from_hsy(const float3 hsy, const float3 weights, const device Grading_style_parameters& style) -> float3 {
    const float turn = hsy.x - 1.0F / 6.0F + (hsy.z < 0.0F ? 0.5F : 0.0F);
    const float sextant = (turn - metal::floor(turn)) * 6.0F;
    const float3 hexcone = metal::clamp(float3(metal::abs(sextant - 3.0F) - 1.0F, 2.0F - metal::abs(sextant - 2.0F), 2.0F - metal::abs(sextant - 4.0F)), 0.0F, 1.0F);
    const float3 chroma = hexcone * (hsy.z / metal::dot(hexcone, weights)) - hsy.z;
    const float3 distance = metal::abs(chroma);
    return hsy.z + hsy_gain(style, hsy.y, chroma.r + chroma.g + chroma.b + 3.0F * hsy.z, hsy.z, distance.r + distance.g + distance.b) * chroma;
}

inline auto smooth_edge(const float low, const float high, const float x) -> float { return high > low ? metal::smoothstep(low, high, x) : x > low ? 1.0F : 0.0F; }

inline auto zone_knot(const rasm_metal_table_texture zones, const uint row, const uint knot) -> float3 { return zones.read(uint2(3U + knot, row)).xyz; }

inline auto zone_found(const rasm_metal_table_texture zones, const uint row, const uint count, const uint axis, const float t) -> int {
    uint low = 0U;
    uint high = count;
    while (low < high) {
        const uint middle = (low + high) / 2U;
        if (zone_knot(zones, row, middle)[axis] <= t) {
            low = middle + 1U;
        } else {
            high = middle;
        }
    }
    return int(low) - 1;
}

inline auto zone_forward(const rasm_metal_table_texture zones, const uint row, const uint count, const float t) -> float {
    const int found = zone_found(zones, row, count, 0U, t);
    const uint left = uint(metal::max(found, 0));
    const uint right = uint(metal::min(found + 1, int(count) - 1));
    const float3 near = zone_knot(zones, row, left);
    const float3 far = zone_knot(zones, row, right);
    const float curvature = left == right ? 0.0F : 0.5F * (far.z - near.z) / (far.x - near.x);
    const float z = t - near.x;
    return near.y + z * (near.z + z * curvature);
}

inline auto zone_inverse(const rasm_metal_table_texture zones, const uint row, const uint count, const float t) -> float {
    const int found = zone_found(zones, row, count, 1U, t);
    const uint left = uint(metal::max(found, 0));
    const uint right = uint(metal::min(found + 1, int(count) - 1));
    const float3 near = zone_knot(zones, row, left);
    const float3 far = zone_knot(zones, row, right);
    const float curvature = left == right ? 0.0F : 0.5F * (far.z - near.z) / (far.x - near.x);
    const float intercept = near.y - t;
    return near.x + -2.0F * intercept / (near.z + metal::sqrt(near.z * near.z - 4.0F * curvature * intercept));
}

inline auto zone_gained(const rasm_metal_table_texture zones, const uint row, const uint count, const float4 header, const float t) -> float {
    return (zone_inverse(zones, row, count, (t - header.y) * header.z + header.y) - header.y) / header.z + header.y;
}

inline auto zone_curve(const rasm_metal_table_texture zones, const uint row, const float t) -> float {
    const float4 header = zones.read(uint2(0U, row));
    const Zone_curve_code mode = static_cast<Zone_curve_code>(uint(header.x));
    if (mode == zone_curve_code_identity) {
        return t;
    }
    if (mode == zone_curve_code_tailed) {
        const float4 tail = zones.read(uint2(1U, row));
        if (t >= tail.x) {
            return (tail.y * t + tail.z) * t + tail.w;
        }
    }
    const uint count = uint(zones.read(uint2(2U, row)).x);
    return mode == zone_curve_code_forward ? zone_forward(zones, row, count, t) : zone_gained(zones, row, count, header, t);
}

inline auto tone_applied(const float3 color, const device Tone_parameters& parameters) -> float3 {
    const rasm_metal_table_texture zones = parameters.zones;
    float3 graded = style_encoded(parameters.style, color);
    for (uint zone = 0U; zone < zones.get_height() / 4U; ++zone) {
        graded = float3(zone_curve(zones, 4U * zone + 3U, zone_curve(zones, 4U * zone, graded.r)),
                        zone_curve(zones, 4U * zone + 3U, zone_curve(zones, 4U * zone + 1U, graded.g)),
                        zone_curve(zones, 4U * zone + 3U, zone_curve(zones, 4U * zone + 2U, graded.b)));
    }
    return style_decoded(parameters.style, graded);
}

inline auto curve_knot(const rasm_metal_table_texture curves, const uint row, const uint knot) -> float3 { return curves.read(uint2(1U + knot, row)).xyz; }

inline auto curve_hermite(const rasm_metal_table_texture curves, const uint row, const uint count, const float t) -> float {
    uint low = 0U;
    uint high = count;
    while (low < high) {
        const uint middle = (low + high) / 2U;
        if (curve_knot(curves, row, middle).x <= t) {
            low = middle + 1U;
        } else {
            high = middle;
        }
    }
    const uint segment = uint(metal::clamp(int(low) - 1, 0, int(count) - 2));
    const float3 near = curve_knot(curves, row, segment);
    const float3 far = curve_knot(curves, row, segment + 1U);
    const float width = far.x - near.x;
    const float secant = (far.y - near.y) / width;
    const float d = t - near.x;
    return near.y + d * (near.z + d * ((3.0F * secant - 2.0F * near.z - far.z) / width + d * ((near.z + far.z - 2.0F * secant) / (width * width))));
}

inline auto curve_value(const rasm_metal_table_texture curves, const uint row, const float t, const float identity) -> float {
    const float4 header = curves.read(uint2(0U, row));
    const uint count = uint(header.x);
    if (count == 0U) {
        return identity;
    }
    if (count == 1U) {
        const float3 first = curve_knot(curves, row, 0U);
        return first.y + first.z * (t - first.x);
    }
    if (header.z != 0.0F) {
        const float whole = metal::floor(t);
        return whole * header.y + curve_hermite(curves, row, count, t - whole);
    }
    const float3 first = curve_knot(curves, row, 0U);
    if (t < first.x) {
        return first.y + first.z * (t - first.x);
    }
    const float3 last = curve_knot(curves, row, count - 1U);
    return t > last.x ? last.y + last.z * (t - last.x) : curve_hermite(curves, row, count, t);
}

inline auto rgb_curve_applied(const float3 color, const device Rgb_curve_parameters& parameters) -> float3 {
    const rasm_metal_table_texture curves = parameters.curves;
    const float3 encoded = style_encoded(parameters.style, color);
    const float3 curved = float3(curve_value(curves, 0U, encoded.r, encoded.r), curve_value(curves, 1U, encoded.g, encoded.g), curve_value(curves, 2U, encoded.b, encoded.b));
    const float3 mastered =
        style_decoded(parameters.style, float3(curve_value(curves, 3U, curved.r, curved.r), curve_value(curves, 3U, curved.g, curved.g), curve_value(curves, 3U, curved.b, curved.b)));
    return parameters.preserve_hue == 0.0F ? mastered : preserve_hue(style_decoded(parameters.style, curved), mastered, parameters.preserve_hue);
}

inline auto hue_curve_identity(const Hue_curve_kind_code kind, const float t) -> float {
    switch (kind) {
    case hue_curve_kind_code_hue_hue:
    case hue_curve_kind_code_sat_sat:
    case hue_curve_kind_code_lum_lum:
        return t;
    case hue_curve_kind_code_hue_sat:
    case hue_curve_kind_code_hue_lum:
    case hue_curve_kind_code_lum_sat:
    case hue_curve_kind_code_sat_lum:
        return 1.0F;
    case hue_curve_kind_code_hue_fx:
        return 0.0F;
    }
}

inline auto hue_curve_value(const rasm_metal_table_texture curves, const Hue_curve_kind_code kind, const float t) -> float { return curve_value(curves, uint(kind), t, hue_curve_identity(kind, t)); }

inline auto hue_curve_luma(const device Grading_style_parameters& style, const float luma, const float luma_gain, const float saturation_gain) -> float {
    switch (style.style) {
    case grading_style_code_log:
        return luma + (luma_gain + saturation_gain - 2.0F) * 0.1F;
    case grading_style_code_linear:
    case grading_style_code_video:
        return luma * luma_gain * saturation_gain;
    }
}

inline auto hue_curve_applied(const float3 color, const device Hue_curve_parameters& parameters) -> float3 {
    const rasm_metal_table_texture curves = parameters.curves;
    const float3 weights = float3(parameters.luminance);
    const float3 hsy = to_hsy(color, weights, parameters.style);
    const float level = style_encoded(parameters.style, float3(hsy.z)).x;
    const float saturation = metal::max(hue_curve_value(curves, hue_curve_kind_code_sat_sat, hsy.y), 0.0F) * metal::max(hue_curve_value(curves, hue_curve_kind_code_lum_sat, level), 0.0F)
                             * metal::max(hue_curve_value(curves, hue_curve_kind_code_hue_sat, hsy.x), 0.0F);
    const float luma_gain = 1.0F - (1.0F - metal::max(hue_curve_value(curves, hue_curve_kind_code_hue_lum, hsy.x), 0.0F)) * metal::min(saturation, 1.0F);
    const float saturation_gain = metal::max(hue_curve_value(curves, hue_curve_kind_code_sat_lum, saturation), 0.0F);
    const float luma = style_decoded(parameters.style, float3(hue_curve_value(curves, hue_curve_kind_code_lum_lum, level))).x;
    const float turned = hue_curve_value(curves, hue_curve_kind_code_hue_hue, hsy.x);
    const float hue = turned - metal::floor(turned);
    return from_hsy(float3(hue + hue_curve_value(curves, hue_curve_kind_code_hue_fx, hue), saturation, hue_curve_luma(parameters.style, luma, luma_gain, saturation_gain)), weights, parameters.style);
}

inline auto hue_range_inside(const float outside, const float softness) -> float { return outside <= 0.0F ? 1.0F : 1.0F - smooth_edge(0.0F, softness, outside); }

inline auto hue_range_applied(const float3 color, const device Hue_range_parameters& parameters) -> float3 {
    const float3 weights = float3(parameters.luminance);
    const float3 hsy = to_hsy(color, weights, parameters.style);
    const float3 offset = float3(hsy.x, hsy.y, style_encoded(parameters.style, float3(hsy.z)).x) - float3(parameters.center);
    const float3 outside = metal::abs(offset - float3(metal::rint(offset.x), 0.0F, 0.0F)) - 0.5F * float3(parameters.width);
    const float3 softness = float3(parameters.softness);
    const float membership = hue_range_inside(outside.x, softness.x) * hue_range_inside(outside.y, softness.y) * hue_range_inside(outside.z, softness.z);
    return parameters.isolated != 0U ? metal::mix(float3(hsy.z), color, membership)
                                     : metal::mix(color, from_hsy(float3(hsy.x + parameters.shift, hsy.y * parameters.saturation, hsy.z), weights, parameters.style) * parameters.gain, membership);
}

inline auto primary_applied(const float3 color, const device Primary_parameters& parameters) -> float3 {
    const float3 power = float3(parameters.power);
    const float span = parameters.white - parameters.black;
    const float3 shifted = (color + float3(parameters.offset) - parameters.anchor) * float3(parameters.scale) + (parameters.anchor - parameters.black);
    const float3 rgb = metal::all(power == 1.0F) ? shifted + parameters.black : metal::copysign(metal::powr(metal::abs(shifted) / span, power), shifted) * span + parameters.black;
    const float high = metal::max3(rgb.r, rgb.g, rgb.b);
    const float low = metal::max(metal::min3(rgb.r, rgb.g, rgb.b), 0.0F);
    const float spread = high > 0.0F ? 1.0F - low / high : 1.0F;
    const float chroma = parameters.saturation * (1.0F + parameters.vibrance * (parameters.vibrance > 0.0F ? (1.0F - spread) * (1.0F - spread) : spread * spread * 0.5F));
    return metal::clamp(metal::mix(float3(metal::dot(float3(parameters.luminance), rgb)), rgb, chroma), parameters.clamp_black, parameters.clamp_white);
}

inline auto wheel_product(const float4 wheel) -> float3 { return wheel.rgb * wheel.a; }

inline auto wheels_applied(const float3 color, const device Wheels_parameters& parameters) -> float3 {
    const float luma = metal::dot(float3(parameters.luminance), color);
    const float lifted = smooth_edge(0.0F, parameters.shadows_end, luma);
    const float raised = smooth_edge(parameters.highlights_start, parameters.highlights_start + parameters.highlights_width, luma);
    return color * wheel_product(float4(parameters.global))
           * (wheel_product(float4(parameters.shadows)) * (1.0F - lifted) + wheel_product(float4(parameters.midtones)) * lifted * (1.0F - raised)
              + wheel_product(float4(parameters.highlights)) * lifted * raised);
}

inline auto ramp_applied(const float3 color, const device Ramp_parameters& parameters) -> float3 {
    const rasm_metal_table_texture colors = parameters.colors;
    const uint count = colors.get_width();
    const float luma = metal::dot(float3(parameters.luminance), color);
    const float position = metal::copysign(metal::powr(metal::abs(luma), 1.0F / 3.0F), luma);
    const float4 mapped = float4(ramp_sample(colors, 0U, count, parameters.offset, position).rgb, ramp_sample(parameters.opacity, 0U, count, parameters.offset, position).x);
    return metal::mix(color, mapped.rgb, mapped.a);
}
#endif
