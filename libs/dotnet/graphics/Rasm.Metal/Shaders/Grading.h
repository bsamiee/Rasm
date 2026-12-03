#pragma once

#include <ShaderTypes.h>
#include <Tone.h>
#include <Transfers.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum GradingStyleCode {
    GradingStyleCodeLog,
    GradingStyleCodeLinear,
    GradingStyleCodeVideo,
} GradingStyleCode;

typedef enum ZoneCurveCode {
    ZoneCurveCodeIdentity,
    ZoneCurveCodeForward,
    ZoneCurveCodeInverse,
    ZoneCurveCodeTailed,
} ZoneCurveCode;

typedef enum HueCurveKindCode {
    HueCurveKindCodeHueHue,
    HueCurveKindCodeHueSat,
    HueCurveKindCodeHueLum,
    HueCurveKindCodeLumSat,
    HueCurveKindCodeSatSat,
    HueCurveKindCodeLumLum,
    HueCurveKindCodeSatLum,
    HueCurveKindCodeHueFx,
} HueCurveKindCode;

// --- [CONSTANTS] -----------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float hsy_knee = 0.15F;
constexpr constant float hsy_low_gain = 5.0F;
constexpr constant float hsy_max_luma = 0.01F;
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct GradingStyleParameters {
    float SaturationScale;
    GradingStyleCode Style;
    LogCurveParameters Encoding;
} GradingStyleParameters;

typedef struct PrimaryParameters {
    packed_float3 Offset;
    float Anchor;
    packed_float3 Scale;
    float Black;
    float White;
    packed_float3 Power;
    packed_float3 Luminance;
    float Saturation;
    float Vibrance;
    float ClampBlack;
    float ClampWhite;
} PrimaryParameters;

typedef struct ToneParameters {
    GradingStyleParameters Style;
    TableTexture Zones;
} ToneParameters;

typedef struct RgbCurveParameters {
    GradingStyleParameters Style;
    float PreserveHue;
    TableTexture Curves;
} RgbCurveParameters;

typedef struct HueCurveParameters {
    GradingStyleParameters Style;
    packed_float3 Luminance;
    TableTexture Curves;
} HueCurveParameters;

typedef struct HueRangeParameters {
    packed_float3 Center;
    packed_float3 Width;
    packed_float3 Softness;
    GradingStyleParameters Style;
    packed_float3 Luminance;
    float Shift;
    float Saturation;
    float Gain;
    uint32_t Isolated;
} HueRangeParameters;

typedef struct WheelsParameters {
    packed_float4 Global;
    packed_float4 Shadows;
    packed_float4 Midtones;
    packed_float4 Highlights;
    float ShadowsEnd;
    float HighlightsStart;
    float HighlightsWidth;
    packed_float3 Luminance;
} WheelsParameters;

typedef struct RampParameters {
    packed_float3 Luminance;
    float Offset;
    TableTexture Colors;
    TableTexture Opacity;
} RampParameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto style_encoded(const device GradingStyleParameters& style, const float3 linear) -> float3 {
    switch (style.Style) {
    case GradingStyleCodeLog:
    case GradingStyleCodeVideo:
        return linear;
    case GradingStyleCodeLinear:
        return log_curve_forward(style.Encoding, linear);
    }
}

inline auto style_decoded(const device GradingStyleParameters& style, const float3 encoded) -> float3 {
    switch (style.Style) {
    case GradingStyleCodeLog:
    case GradingStyleCodeVideo:
        return encoded;
    case GradingStyleCodeLinear:
        return log_curve_inverse(style.Encoding, encoded);
    }
}

inline auto hsy_blend(const float luma) -> float { return metal::clamp((luma - 0.1F * hsy_max_luma) / (0.9F * hsy_max_luma), 0.0F, 1.0F); }

inline auto hsy_saturation(const device GradingStyleParameters& style, const float sum, const float luma, const float distance) -> float {
    switch (style.Style) {
    case GradingStyleCodeLog:
    case GradingStyleCodeVideo:
        return distance * style.SaturationScale;
    case GradingStyleCodeLinear:
        return style.SaturationScale * metal::mix(distance * hsy_low_gain, distance / metal::max(0.07F * distance + 1e-6F, hsy_knee + sum), hsy_blend(luma));
    }
}

inline auto hsy_linear_gain(const device GradingStyleParameters& style, const float saturation, const float sum, const float luma, const float distance) -> float {
    const float scaled = saturation / style.SaturationScale;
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

inline auto hsy_gain(const device GradingStyleParameters& style, const float saturation, const float sum, const float luma, const float distance) -> float {
    switch (style.Style) {
    case GradingStyleCodeLog:
    case GradingStyleCodeVideo:
        return saturation / metal::max(distance * style.SaturationScale, 1e-10F);
    case GradingStyleCodeLinear:
        return hsy_linear_gain(style, saturation, sum, luma, distance);
    }
}

inline auto to_hsy(const float3 rgb, const float3 weights, const device GradingStyleParameters& style) -> float3 {
    const float luma = metal::dot(rgb, weights);
    const float high = metal::max3(rgb.r, rgb.g, rgb.b);
    const float low = metal::min3(rgb.r, rgb.g, rgb.b);
    const float3 distance = metal::abs(rgb - luma);
    const float hue = high == low ? 0.0F
                                  : (rgb.r == high   ? 1.0F + (rgb.g - rgb.b) / (high - low)
                                     : rgb.g == high ? 3.0F + (rgb.b - rgb.r) / (high - low)
                                                     : 5.0F + (rgb.r - rgb.g) / (high - low))
                                        / 6.0F;
    return float3(hue, hsy_saturation(style, rgb.r + rgb.g + rgb.b, luma, distance.r + distance.g + distance.b), luma);
}

inline auto from_hsy(const float3 hsy, const float3 weights, const device GradingStyleParameters& style) -> float3 {
    const float turn = hsy.x - 1.0F / 6.0F + (hsy.z < 0.0F ? 0.5F : 0.0F);
    const float sextant = (turn - metal::floor(turn)) * 6.0F;
    const float3 hexcone = metal::clamp(float3(metal::abs(sextant - 3.0F) - 1.0F, 2.0F - metal::abs(sextant - 2.0F), 2.0F - metal::abs(sextant - 4.0F)), 0.0F, 1.0F);
    const float3 chroma = hexcone * (hsy.z / metal::dot(hexcone, weights)) - hsy.z;
    const float3 distance = metal::abs(chroma);
    return hsy.z + hsy_gain(style, hsy.y, chroma.r + chroma.g + chroma.b + 3.0F * hsy.z, hsy.z, distance.r + distance.g + distance.b) * chroma;
}

inline auto smooth_edge(const float low, const float high, const float x) -> float { return high > low ? metal::smoothstep(low, high, x) : x > low ? 1.0F : 0.0F; }

inline auto zone_knot(const TableTexture zones, const uint row, const uint knot) -> float3 { return zones.read(uint2(3U + knot, row)).xyz; }

inline auto zone_found(const TableTexture zones, const uint row, const uint count, const uint axis, const float t) -> int {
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

inline auto zone_forward(const TableTexture zones, const uint row, const uint count, const float t) -> float {
    const int found = zone_found(zones, row, count, 0U, t);
    const uint left = uint(metal::max(found, 0));
    const uint right = uint(metal::min(found + 1, int(count) - 1));
    const float3 near = zone_knot(zones, row, left);
    const float3 far = zone_knot(zones, row, right);
    const float curvature = left == right ? 0.0F : 0.5F * (far.z - near.z) / (far.x - near.x);
    const float z = t - near.x;
    return near.y + z * (near.z + z * curvature);
}

inline auto zone_inverse(const TableTexture zones, const uint row, const uint count, const float t) -> float {
    const int found = zone_found(zones, row, count, 1U, t);
    const uint left = uint(metal::max(found, 0));
    const uint right = uint(metal::min(found + 1, int(count) - 1));
    const float3 near = zone_knot(zones, row, left);
    const float3 far = zone_knot(zones, row, right);
    const float curvature = left == right ? 0.0F : 0.5F * (far.z - near.z) / (far.x - near.x);
    const float intercept = near.y - t;
    return near.x + -2.0F * intercept / (near.z + metal::sqrt(near.z * near.z - 4.0F * curvature * intercept));
}

inline auto zone_gained(const TableTexture zones, const uint row, const uint count, const float4 header, const float t) -> float {
    return (zone_inverse(zones, row, count, (t - header.y) * header.z + header.y) - header.y) / header.z + header.y;
}

inline auto zone_curve(const TableTexture zones, const uint row, const float t) -> float {
    const float4 header = zones.read(uint2(0U, row));
    const float4 tail = zones.read(uint2(1U, row));
    const uint count = uint(zones.read(uint2(2U, row)).x);
    switch (static_cast<ZoneCurveCode>(uint(header.x))) {
    case ZoneCurveCodeIdentity:
        return t;
    case ZoneCurveCodeForward:
        return zone_forward(zones, row, count, t);
    case ZoneCurveCodeInverse:
        return zone_gained(zones, row, count, header, t);
    case ZoneCurveCodeTailed:
        return t >= tail.x ? (tail.y * t + tail.z) * t + tail.w : zone_gained(zones, row, count, header, t);
    }
}

inline auto tone_applied(const float3 color, const device ToneParameters& parameters) -> float3 {
    const TableTexture zones = parameters.Zones;
    float3 graded = style_encoded(parameters.Style, color);
    for (uint zone = 0U; zone < zones.get_height() / 4U; ++zone) {
        graded = float3(zone_curve(zones, 4U * zone + 3U, zone_curve(zones, 4U * zone, graded.r)),
                        zone_curve(zones, 4U * zone + 3U, zone_curve(zones, 4U * zone + 1U, graded.g)),
                        zone_curve(zones, 4U * zone + 3U, zone_curve(zones, 4U * zone + 2U, graded.b)));
    }
    return style_decoded(parameters.Style, graded);
}

inline auto curve_knot(const TableTexture curves, const uint row, const uint knot) -> float3 { return curves.read(uint2(1U + knot, row)).xyz; }

inline auto curve_hermite(const TableTexture curves, const uint row, const uint count, const float t) -> float {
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

inline auto curve_value(const TableTexture curves, const uint row, const float t, const float identity) -> float {
    const float4 header = curves.read(uint2(0U, row));
    const uint count = uint(header.x);
    const float3 first = curve_knot(curves, row, 0U);
    const float3 last = curve_knot(curves, row, metal::max(count, 1U) - 1U);
    const float whole = metal::floor(t);
    return count == 0U        ? identity
           : header.z != 0.0F ? whole * header.y + curve_hermite(curves, row, count, t - whole)
           : t < first.x      ? first.y + first.z * (t - first.x)
           : t > last.x       ? last.y + last.z * (t - last.x)
                              : curve_hermite(curves, row, count, t);
}

inline auto rgb_curve_applied(const float3 color, const device RgbCurveParameters& parameters) -> float3 {
    const TableTexture curves = parameters.Curves;
    const float3 encoded = style_encoded(parameters.Style, color);
    const float3 curved = float3(curve_value(curves, 0U, encoded.r, encoded.r), curve_value(curves, 1U, encoded.g, encoded.g), curve_value(curves, 2U, encoded.b, encoded.b));
    return preserve_hue(style_decoded(parameters.Style, curved),
                        style_decoded(parameters.Style, float3(curve_value(curves, 3U, curved.r, curved.r), curve_value(curves, 3U, curved.g, curved.g), curve_value(curves, 3U, curved.b, curved.b))),
                        parameters.PreserveHue);
}

inline auto hue_curve_identity(const HueCurveKindCode kind, const float t) -> float {
    switch (kind) {
    case HueCurveKindCodeHueHue:
    case HueCurveKindCodeSatSat:
    case HueCurveKindCodeLumLum:
        return t;
    case HueCurveKindCodeHueSat:
    case HueCurveKindCodeHueLum:
    case HueCurveKindCodeLumSat:
    case HueCurveKindCodeSatLum:
        return 1.0F;
    case HueCurveKindCodeHueFx:
        return 0.0F;
    }
}

inline auto hue_curve_value(const TableTexture curves, const HueCurveKindCode kind, const float t) -> float { return curve_value(curves, uint(kind), t, hue_curve_identity(kind, t)); }

inline auto hue_curve_luma(const device GradingStyleParameters& style, const float luma, const float luma_gain, const float saturation_gain) -> float {
    switch (style.Style) {
    case GradingStyleCodeLog:
        return luma + (luma_gain + saturation_gain - 2.0F) * 0.1F;
    case GradingStyleCodeLinear:
    case GradingStyleCodeVideo:
        return luma * luma_gain * saturation_gain;
    }
}

inline auto hue_curve_applied(const float3 color, const device HueCurveParameters& parameters) -> float3 {
    const TableTexture curves = parameters.Curves;
    const float3 weights = float3(parameters.Luminance);
    const float3 hsy = to_hsy(color, weights, parameters.Style);
    const float level = style_encoded(parameters.Style, float3(hsy.z)).x;
    const float saturation = metal::max(hue_curve_value(curves, HueCurveKindCodeSatSat, hsy.y), 0.0F) * metal::max(hue_curve_value(curves, HueCurveKindCodeLumSat, level), 0.0F)
                             * metal::max(hue_curve_value(curves, HueCurveKindCodeHueSat, hsy.x), 0.0F);
    const float luma_gain = 1.0F - (1.0F - metal::max(hue_curve_value(curves, HueCurveKindCodeHueLum, hsy.x), 0.0F)) * metal::min(saturation, 1.0F);
    const float saturation_gain = metal::max(hue_curve_value(curves, HueCurveKindCodeSatLum, saturation), 0.0F);
    const float luma = style_decoded(parameters.Style, float3(hue_curve_value(curves, HueCurveKindCodeLumLum, level))).x;
    const float turned = hue_curve_value(curves, HueCurveKindCodeHueHue, hsy.x);
    const float hue = turned - metal::floor(turned);
    return from_hsy(float3(hue + hue_curve_value(curves, HueCurveKindCodeHueFx, hue), saturation, hue_curve_luma(parameters.Style, luma, luma_gain, saturation_gain)), weights, parameters.Style);
}

inline auto hue_range_inside(const float outside, const float softness) -> float { return outside <= 0.0F ? 1.0F : 1.0F - smooth_edge(0.0F, softness, outside); }

inline auto hue_range_applied(const float3 color, const device HueRangeParameters& parameters) -> float3 {
    const float3 weights = float3(parameters.Luminance);
    const float3 hsy = to_hsy(color, weights, parameters.Style);
    const float3 offset = float3(hsy.x, hsy.y, style_encoded(parameters.Style, float3(hsy.z)).x) - float3(parameters.Center);
    const float3 outside = metal::abs(offset - float3(metal::rint(offset.x), 0.0F, 0.0F)) - 0.5F * float3(parameters.Width);
    const float3 softness = float3(parameters.Softness);
    const float membership = hue_range_inside(outside.x, softness.x) * hue_range_inside(outside.y, softness.y) * hue_range_inside(outside.z, softness.z);
    return parameters.Isolated != 0U ? metal::mix(float3(hsy.z), color, membership)
                                     : metal::mix(color, from_hsy(float3(hsy.x + parameters.Shift, hsy.y * parameters.Saturation, hsy.z), weights, parameters.Style) * parameters.Gain, membership);
}

inline auto primary_applied(const float3 color, const device PrimaryParameters& parameters) -> float3 {
    const float3 power = float3(parameters.Power);
    const float span = parameters.White - parameters.Black;
    const float3 shifted = (color + float3(parameters.Offset) - parameters.Anchor) * float3(parameters.Scale) + (parameters.Anchor - parameters.Black);
    const float3 rgb = metal::all(power == 1.0F) ? shifted + parameters.Black : metal::copysign(metal::powr(metal::abs(shifted) / span, power), shifted) * span + parameters.Black;
    const float high = metal::max3(rgb.r, rgb.g, rgb.b);
    const float low = metal::max(metal::min3(rgb.r, rgb.g, rgb.b), 0.0F);
    const float spread = high > 0.0F ? 1.0F - low / high : 1.0F;
    const float chroma = parameters.Saturation * (1.0F + parameters.Vibrance * (parameters.Vibrance > 0.0F ? (1.0F - spread) * (1.0F - spread) : spread * spread * 0.5F));
    return metal::clamp(metal::mix(float3(metal::dot(float3(parameters.Luminance), rgb)), rgb, chroma), parameters.ClampBlack, parameters.ClampWhite);
}

inline auto wheel_product(const float4 wheel) -> float3 { return wheel.rgb * wheel.a; }

inline auto wheels_applied(const float3 color, const device WheelsParameters& parameters) -> float3 {
    const float luma = metal::dot(float3(parameters.Luminance), color);
    const float lifted = smooth_edge(0.0F, parameters.ShadowsEnd, luma);
    const float raised = smooth_edge(parameters.HighlightsStart, parameters.HighlightsStart + parameters.HighlightsWidth, luma);
    return color * wheel_product(float4(parameters.Global))
           * (wheel_product(float4(parameters.Shadows)) * (1.0F - lifted) + wheel_product(float4(parameters.Midtones)) * lifted * (1.0F - raised)
              + wheel_product(float4(parameters.Highlights)) * lifted * raised);
}

template <typename Texture>
inline auto ramp_sample(const Texture table, const uint first, const uint count, const float offset, const float position) -> float4 {
    const float texel = metal::clamp(position * (float(count) - 1.0F + 2.0F * offset) - offset, 0.0F, float(count - 1U));
    const uint at = metal::min(uint(texel), metal::max(count, 2U) - 2U);
    const uint next = metal::min(at + 1U, count - 1U);
    return metal::mix(table.read(uint2(first + at, 0U)), table.read(uint2(first + next, 0U)), texel - float(at));
}

inline auto ramp_applied(const float3 color, const device RampParameters& parameters) -> float3 {
    const TableTexture colors = parameters.Colors;
    const uint count = colors.get_width();
    const float luma = metal::dot(float3(parameters.Luminance), color);
    const float position = metal::copysign(metal::powr(metal::abs(luma), 1.0F / 3.0F), luma);
    const float4 mapped = float4(ramp_sample(colors, 0U, count, parameters.Offset, position).rgb, ramp_sample(parameters.Opacity, 0U, count, parameters.Offset, position).x);
    return metal::mix(color, mapped.rgb, mapped.a);
}
#endif
