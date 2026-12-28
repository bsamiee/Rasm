#pragma once

#include "graphics/imaging/color/transfers.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/imaging/color/steps.h"
#include "graphics/imaging/color/tone.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/sampling.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float hsy_knee = 0.15F;
constexpr constant float hsy_low_gain = 5.0F;
constexpr constant float hsy_max_luma = 0.01F;
constexpr constant float hsy_chroma_floor = 0.07F;
constexpr constant float hsy_minimum_denominator = 1e-6F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Grading_style_code : uint32_t { grading_style_code_log, grading_style_code_linear, grading_style_code_video } Grading_style_code;

typedef enum Zone_curve_code : uint32_t { zone_curve_code_identity, zone_curve_code_forward, zone_curve_code_inverse, zone_curve_code_tailed } Zone_curve_code;

typedef enum Hue_curve_kind_code : uint32_t {
    hue_curve_kind_code_hue_hue,
    hue_curve_kind_code_hue_sat,
    hue_curve_kind_code_hue_lum,
    hue_curve_kind_code_lum_sat,
    hue_curve_kind_code_sat_sat,
    hue_curve_kind_code_lum_lum,
    hue_curve_kind_code_sat_lum,
    hue_curve_kind_code_hue_fx
} Hue_curve_kind_code;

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
    packed_float3 lift MEANING("Light added to black, which fades out toward 1");
    float preserve_hue MEANING("Share of the hue a power on each channel keeps");
} Primary_parameters;

typedef enum Grading_limit : uint32_t { grading_limit_zones = 16U } Grading_limit;

typedef struct Tone_parameters {
    metal_table_texture zones;
    Grading_style_parameters style;
    uint32_t zone_count;
} Tone_parameters;

typedef struct Rgb_curve_parameters {
    metal_table_texture curves;
    Grading_style_parameters style;
    float preserve_hue;
} Rgb_curve_parameters;

typedef struct Hue_curve_parameters {
    metal_table_texture curves;
    Grading_style_parameters style;
    packed_float3 luminance;
} Hue_curve_parameters;

typedef struct Hue_weight_parameters {
    packed_float3 center;
    packed_float3 width;
    packed_float3 softness;
    Grading_style_parameters style;
    packed_float3 luminance;
} Hue_weight_parameters;

typedef struct Hue_range_parameters {
    Hue_weight_parameters within;
    float shift;
    float saturation;
    float gain;
    packed_float4 tint MEANING("Light the range is mixed toward, its share in the last channel");
    uint32_t isolated;
} Hue_range_parameters;

typedef struct Ink_change {
    packed_float3 ink MEANING("Density of cyan, magenta and yellow added, where 1 passes a tenth of the light and a negative value takes ink away");
    float black MEANING("Density added to every channel");
} Ink_change;

typedef struct Selective_color_parameters {
    metal_table_texture families MEANING("One texel for each hue family, its ink change, and in the second row its center in turns, ascending, where 0 is magenta and 1/6 is red");
    uint32_t count MEANING("Hue families, 0 to change neutrals alone");
    Ink_change whites;
    Ink_change neutrals;
    Ink_change blacks;
    packed_float3 luminance MEANING("Share of each channel in luminance");
    float middle MEANING("Light the neutral family is centered on");
    float reach MEANING("Stops from the middle to full white or black");
    packed_float3 response MEANING("Share of each channel in a black-and-white picture, from the film's sensitivity behind its filter");
    float monochrome MEANING("Share of black and white, 0 keeps the color");
    float relative PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a change that scales with the ink a color already holds, 0 adds the same density everywhere");
    uint32_t reserved;
} Selective_color_parameters;

typedef struct Wheels_parameters {
    packed_float3 global;
    packed_float3 shadows;
    packed_float3 midtones;
    packed_float3 highlights;
    float shadows_end;
    float highlights_start;
    float highlights_end;
    packed_float3 luminance;
    packed_float3 saturation;
} Wheels_parameters;

typedef struct Ramp_parameters {
    packed_float3 luminance;
    float offset;
    float darkest MEANING("Lightness, the cube root of luminance, at the first color");
    float lightest MEANING("Lightness at the last color");
    metal_table_texture colors;
    metal_table_texture opacity;
} Ramp_parameters;

static_assert(sizeof(Grading_style_parameters) == 84U && alignof(Grading_style_parameters) == 4U);
static_assert(sizeof(Primary_parameters) == 92U && alignof(Primary_parameters) == 4U);
static_assert(sizeof(Tone_parameters) == 96U && alignof(Tone_parameters) == 8U);
static_assert(sizeof(Rgb_curve_parameters) == 96U && alignof(Rgb_curve_parameters) == 8U);
static_assert(sizeof(Hue_curve_parameters) == 104U && alignof(Hue_curve_parameters) == 8U);
static_assert(sizeof(Hue_weight_parameters) == 132U && alignof(Hue_weight_parameters) == 4U);
static_assert(sizeof(Hue_range_parameters) == 164U && alignof(Hue_range_parameters) == 4U);
static_assert(sizeof(Grading_limit) == 4U && alignof(Grading_limit) == 4U);
static_assert(sizeof(Ink_change) == 16U && alignof(Ink_change) == 4U);
static_assert(sizeof(Selective_color_parameters) == 104U && alignof(Selective_color_parameters) == 8U);
static_assert(sizeof(Wheels_parameters) == 84U && alignof(Wheels_parameters) == 4U);
static_assert(sizeof(Ramp_parameters) == 40U && alignof(Ramp_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
template <bool Inverse>
inline auto styled(const Grading_style_parameters style, const float3 color) -> float3 {
    return style.style == grading_style_code_linear ? log_curve_applied(style.encoding, color, Inverse) : color;
}

static inline auto hsy_blend(const float luma) -> float { return metal::saturate((luma - 0.1F * hsy_max_luma) / (0.9F * hsy_max_luma)); }

static inline auto hsy_distance(const float3 chroma) -> float {
    const float3 magnitude = metal::abs(chroma);
    return magnitude.r + magnitude.g + magnitude.b;
}

static inline auto hsy_saturation(const Grading_style_parameters style, const float3 rgb, const float luma) -> float {
    const float distance = hsy_distance(rgb - luma);
    const auto linear = [&] {
        const float floor = hsy_minimum_denominator + hsy_chroma_floor * distance;
        const float bright = distance / metal::max(floor, hsy_knee + rgb.r + rgb.g + rgb.b);
        return metal::mix(distance * hsy_low_gain, bright, hsy_blend(luma));
    };
    return style.saturation_scale * (style.style == grading_style_code_linear ? linear() : distance);
}

static inline auto hsy_gain(const Grading_style_parameters style, const float3 hsy, const float3 chroma) -> float {
    const float distance = hsy_distance(chroma);
    const float saturation = safe_div(hsy.y, style.saturation_scale);
    const float blend = hsy_blend(hsy.z);
    const float dark = (1.0F - blend) * distance * hsy_low_gain;
    const auto linear = [&] {
        const float bright = blend * distance;
        const float base = hsy_knee + 3.0F * hsy.z;
        const float slope = chroma.r + chroma.g + chroma.b;
        const float floor = hsy_chroma_floor * distance;
        const float difference = slope - floor;
        const float crossing = safe_div(hsy_minimum_denominator - base, difference);
        const float pivot = crossing * (dark + bright / metal::fma(crossing, floor, hsy_minimum_denominator));
        const bool floored = crossing > 0.0F ? (saturation < pivot) == (difference > 0.0F) : difference != 0.0F ? difference < 0.0F : base < hsy_minimum_denominator;
        const float constant_term = floored ? hsy_minimum_denominator : base;
        const float slope_term = floored ? floor : slope;
        const float a = dark * slope_term;
        const float b = dark * constant_term + bright - saturation * slope_term;
        const float c = saturation * constant_term;
        const float discriminant = metal::sqrt(metal::max(metal::fma(b, b, 4.0F * a * c), 0.0F));
        const float gain = a == 0.0F ? (b > 0.0F ? c / b : INFINITY) : b >= 0.0F ? 2.0F * c / (b + discriminant) : (discriminant - b) / (2.0F * a);
        return blend == 1.0F ? metal::min(gain, 50.0F) : gain;
    };
    return saturation <= 0.0F || distance == 0.0F ? 0.0F : style.style != grading_style_code_linear ? saturation / distance : blend > 0.0F ? linear() : saturation / dark;
}

inline auto hexcone_hue(const float3 rgb) -> float {
    const uint3 order = channel_order(rgb);
    const uint peak = order.x;
    const float low = rgb[order.z], high = rgb[peak];
    const float3 value = channel_fraction(rgb, float3(low), float3(high));
    return high > low ? metal::fract((1.0F + 2.0F * float(peak) + (value.gbr - value.brg)[peak]) / 6.0F) : 0.0F;
}

inline auto to_hsy(const float3 rgb, const float3 weights, const Grading_style_parameters style) -> float3 {
    const float luma = metal::dot(rgb, weights);
    return float3(hexcone_hue(rgb), hsy_saturation(style, rgb, luma), luma);
}

[[gnu::always_inline]] inline auto from_hsy(const float3 hsy, const float3 weights, const Grading_style_parameters style) -> float3 {
    const float sextant = metal::fract(hsy.x - 1.0F / 6.0F + metal::select(0.0F, 0.5F, hsy.z < 0.0F)) * 6.0F;
    const float3 hexcone = metal::saturate(float3(-1.0F, 2.0F, 2.0F) + float3(1.0F, -1.0F, -1.0F) * metal::abs(sextant - float3(3.0F, 2.0F, 4.0F)));
    const float weight = metal::max(metal::dot(hexcone, weights), 1e-6F);
    const float level = hsy.z != 0.0F ? hsy.z : 1.0F;
    const float3 chroma = hexcone * (level / weight) - level;
    return hsy.z + hsy_gain(style, hsy, chroma) * chroma;
}

template <typename T>
inline auto smooth_edge(const T low, const T high, const T x) -> T {
    const auto ramp = high > low;
    return metal::select(T(x > low), metal::smoothstep(low, metal::select(low + 1.0F, high, ramp), x), ramp);
}

template <int N, typename Table, int... Lane>
inline auto table_lanes(const Table table, const metal::vec<uint, N> rows, metal::integer_sequence<int, Lane...>) {
    return [=](const metal::vec<uint, N> columns) { return metal::transpose(metal::matrix<float, N, 4>(table.read(uint2(columns[Lane], rows[Lane]))...)); };
}

template <int N, typename Table>
inline auto table_lanes(const Table table, const metal::vec<uint, N> rows) {
    return table_lanes(table, rows, metal::make_integer_sequence<int, N>{});
}

template <int N, typename Before>
inline auto knot_rank(const metal::vec<uint, N> count, const Before before) -> metal::vec<uint, N> {
    const struct {
        metal::vec<uint, N> base, span;
    } initial{metal::vec<uint, N>(0U), count};

    return fold(
        Steps<uint(sizeof(uint) * 8U)>(),
        initial,
        [&](const uint, const auto current) {
            const auto [base, span] = current;
            const auto half_span = span / 2U;
            return decltype(current){metal::select(base, base + span - half_span, before(metal::min(base + half_span, metal::max(count, 1U) - 1U))), half_span};
        },
        [](const auto current) { return metal::any(current.span > 0U); })
        .base;
}

template <typename Lanes>
[[gnu::always_inline]] inline auto zone_curve(const float3 t, const Lanes lanes) -> float3 {
    const metal::float4x3 header = lanes(uint3(0U));
    const uint3 mode = uint3(header[0]);
    const bool3 tailed = mode == uint(zone_curve_code_tailed);
    const metal::float4x3 tail = metal::any(tailed) ? lanes(uint3(1U)) : metal::float4x3(0.0F);
    const bool3 forward = mode == uint(zone_curve_code_forward);
    const bool3 identity = mode == uint(zone_curve_code_identity);
    const bool3 tailing = tailed && t >= tail[0];
    const bool3 settled = identity || tailing;
    const auto solved = [&]() __attribute__((always_inline)) {
        const float3 at = metal::select((t - header[1]) * header[2] + header[1], t, forward);
        const auto knot = [&](const uint3 index) __attribute__((always_inline)) {
            const metal::float4x3 raw = lanes(3U + index);
            return metal::float3x3(metal::select(raw[1], raw[0], forward), metal::select(raw[0], raw[1], forward), raw[2]);
        };
        const uint3 count = metal::select(uint3(lanes(uint3(2U))[0]), uint3(0U), settled);
        const uint3 above = knot_rank(count, [&](const uint3 index) { return knot(index)[0] <= at; });
        const metal::float3x3 near = knot(metal::max(above, 1U) - 1U);
        const metal::float3x3 span = knot(metal::min(above, metal::max(count, 1U) - 1U)) - near;
        const float3 width = metal::select(span[1], span[0], forward);
        const float3 curvature = metal::select(safe_div(0.5F * span[2], width), float3(0.0F), span[0] == 0.0F);
        const float3 d = at - near[0];
        const float3 root = metal::sqrt(metal::max(metal::fma(4.0F * curvature, d, near[2] * near[2]), 0.0F));
        const float3 value = near[1] + metal::select(safe_div(2.0F * d, near[2] + root), d * metal::fma(d, curvature, near[2]), forward);
        return metal::select(header[1] + safe_div(value - header[1], header[2]), value, forward);
    };
    return metal::select(metal::select(metal::all(settled) ? t : solved(), (tail[1] * t + tail[2]) * t + tail[3], tailing), t, identity);
}

[[gnu::always_inline]] inline auto tone_applied(const float3 color, const Tone_parameters parameters) -> float3 {
    const auto graded = [&] {
        const float3 encoded = styled<false>(parameters.style, color);
        const float3 result = fold(Steps<grading_limit_zones>(metal::min(parameters.zone_count, parameters.zones.get_height() / 4U)), encoded, [&](const uint zone, const float3 held) {
            const uint row = 4U * zone;
            return zone_curve(zone_curve(held, table_lanes(parameters.zones, row + uint3(0U, 1U, 2U))), table_lanes(parameters.zones, uint3(row + 3U)));
        });
        return styled<true>(parameters.style, result);
    };
    return parameters.zone_count != 0U ? graded() : color;
}

template <int N, typename Lanes>
[[gnu::always_inline]] inline auto curve_value(const metal::vec<float, N> t, const Lanes lanes, const metal::vec<float, N> identity) -> metal::vec<float, N> {
    const auto header = lanes(metal::vec<uint, N>(0U));
    const metal::vec<bool, N> present = header[0] != 0.0F;
    const auto solved = [&]() __attribute__((always_inline)) {
        const metal::vec<float, N> whole = metal::select(metal::vec<float, N>(0.0F), metal::floor(t), header[2] != 0.0F);
        const metal::vec<float, N> at = t - whole;
        const metal::vec<uint, N> count = metal::vec<uint, N>(header[0]);
        const metal::vec<uint, N> above = knot_rank(count, [&](const metal::vec<uint, N> index) { return lanes(1U + index)[0] <= at; });
        const auto near = lanes(metal::max(above, 1U));
        const auto far = lanes(1U + metal::min(above, metal::max(count, 1U) - 1U));
        const metal::vec<bool, N> point = far[0] == near[0];
        const metal::vec<float, N> width = metal::select(far[0] - near[0], metal::vec<float, N>(1.0F), point);
        const metal::vec<float, N> u = (at - near[0]) / width;
        const metal::vec<float, N> start = near[2] * width;
        const metal::vec<float, N> end = far[2] * width;
        const metal::vec<float, N> delta = far[1] - near[1];
        const metal::vec<float, N> quadratic = 3.0F * delta - 2.0F * start - end;
        const metal::vec<float, N> cubic = start + end - 2.0F * delta;
        const metal::vec<float, N> slope = metal::select(metal::fma(u, metal::fma(u, cubic, quadratic), start), start, point);
        return whole * header[1] + metal::fma(u, slope, near[1]);
    };
    return metal::select(identity, metal::any(present) ? solved() : identity, present);
}

template <typename Table>
[[gnu::always_inline]] inline auto rgb_curve_from(const float3 color, const Rgb_curve_parameters parameters, const Table curves) -> float3 {
    const float3 encoded = styled<false>(parameters.style, color);
    const float3 curved = curve_value(encoded, table_lanes(curves, uint3(0U, 1U, 2U)), encoded);
    const float3 mastered = styled<true>(parameters.style, curve_value(curved, table_lanes(curves, uint3(3U)), curved));
    return parameters.preserve_hue == 0.0F ? mastered : preserve_hue(styled<true>(parameters.style, curved), mastered, parameters.preserve_hue);
}

[[gnu::always_inline]] inline auto rgb_curve_applied(const float3 color, const Rgb_curve_parameters parameters) -> float3 { return rgb_curve_from(color, parameters, parameters.curves); }

[[gnu::always_inline]] inline auto hue_curve_applied(const float3 color, const Hue_curve_parameters parameters) -> float3 {
    const float3 weights = float3(parameters.luminance);
    const float3 hsy = to_hsy(color, weights, parameters.style);
    const float level = styled<false>(parameters.style, float3(hsy.z)).x;
    const auto curved = [&](const auto t, const auto kinds, const auto identity) __attribute__((always_inline)) { return curve_value(t, table_lanes(parameters.curves, kinds), identity); };
    const float3 hued = curved(float3(hsy.x), uint3(hue_curve_kind_code_hue_hue, hue_curve_kind_code_hue_sat, hue_curve_kind_code_hue_lum), float3(hsy.x, 1.0F, 1.0F));
    const float3 leveled = curved(float3(hsy.y, level, level), uint3(hue_curve_kind_code_sat_sat, hue_curve_kind_code_lum_sat, hue_curve_kind_code_lum_lum), float3(hsy.y, 1.0F, level));
    const float3 shares = metal::max(float3(leveled.xy, hued.y), 0.0F);
    const float saturation = shares.x * shares.y * shares.z;
    const float luma_gain = 1.0F - (1.0F - metal::max(hued.z, 0.0F)) * metal::min(saturation, 1.0F);
    const float luma = styled<true>(parameters.style, float3(leveled.z)).x;
    const float hue = metal::fract(hued.x);
    const float2 shifts = curved(float2(saturation, hue), uint2(hue_curve_kind_code_sat_lum, hue_curve_kind_code_hue_fx), float2(1.0F, 0.0F));
    const float saturation_gain = metal::max(shifts.x, 0.0F);
    const float graded = metal::select(luma * luma_gain * saturation_gain, luma + (luma_gain + saturation_gain - 2.0F) * 0.1F, parameters.style.style == grading_style_code_log);
    return from_hsy(float3(hue + shifts.y, saturation, graded), weights, parameters.style);
}

template <typename T>
inline auto window_weight(const T offset, const T width, const T softness) -> T {
    const T outside = metal::abs(offset) - 0.5F * width;
    return metal::select(T(outside <= 0.0F), 1.0F - smootherstep(metal::saturate(safe_div(outside, softness))), softness > 0.0F);
}

[[gnu::always_inline]] inline auto hue_weight(const float3 hsy, const Hue_weight_parameters parameters) -> float {
    const float3 offset = float3(hsy.x, hsy.y, styled<false>(parameters.style, float3(hsy.z)).x) - float3(parameters.center);
    const float3 inside = window_weight(offset - float3(metal::rint(offset.x), 0.0F, 0.0F), float3(parameters.width), float3(parameters.softness));
    return inside.x * inside.y * inside.z;
}

[[gnu::always_inline]] inline auto hue_weight_applied(const float3 color, const Hue_weight_parameters parameters) -> float3 {
    return float3(hue_weight(to_hsy(color, float3(parameters.luminance), parameters.style), parameters));
}

[[gnu::always_inline]] inline auto hue_range_applied(const float3 color, const Hue_range_parameters parameters) -> float3 {
    const float3 weights = float3(parameters.within.luminance);
    const float3 hsy = to_hsy(color, weights, parameters.within.style);
    const float weight = hue_weight(hsy, parameters.within);
    const auto adjusted = [&] {
        const float3 edited = float3(hsy.x + parameters.shift, hsy.y * parameters.saturation, hsy.z);
        const float3 graded = parameters.gain * (parameters.shift == 0.0F && parameters.saturation == 1.0F ? color : from_hsy(edited, weights, parameters.within.style));
        const float4 tint(parameters.tint);
        return metal::mix(color, perceptual_mix(float4(graded, 1.0F), float4(tint.rgb, 1.0F), tint.a, true).rgb, weight);
    };
    return parameters.isolated != 0U ? metal::mix(float3(hsy.z), color, weight) : weight > 0.0F ? adjusted() : color;
}

inline auto selective_color_applied(const float3 color, const Selective_color_parameters parameters) -> float3 {
    const float3 light = metal::max(color, 0.0F);
    const float high = metal::max3(light.r, light.g, light.b);
    const float low = metal::min3(light.r, light.g, light.b);
    const float purity = high > 0.0F ? 1.0F - low / high : 0.0F;
    const float stops = metal::log2(metal::max(metal::dot(light, float3(parameters.luminance)), FLT_MIN) / parameters.middle) / parameters.reach;
    const auto density = [](const Ink_change change) { return float3(change.ink) + change.black; };
    const float2 ends = metal::smoothstep(0.0F, 1.0F, float2(stops, -stops));
    const float3 neutral = metal::mix(metal::mix(density(parameters.neutrals), density(parameters.whites), ends.x), density(parameters.blacks), ends.y);
    const auto hued = [&] {
        const float hue = hexcone_hue(light);
        const uint count = metal::min(parameters.count, parameters.families.get_width());
        const auto center = [&](const uint family) { return parameters.families.read(uint2(family, 1U)).r; };
        const uint above = partition_point(0U, count, [&](const uint family) { return center(family) <= hue; });
        const uint2 near((above + count - 1U) % count, above % count);
        const float place = hue - center(near.x) + float(above == 0U);
        const float span = center(near.y) - center(near.x) + float(near.y <= near.x);
        const float4 change = metal::mix(parameters.families.read(uint2(near.x, 0U)), parameters.families.read(uint2(near.y, 0U)), metal::smoothstep(0.0F, 1.0F, place / span));
        return change.rgb + change.a;
    };
    const float3 ink = metal::mix(neutral, parameters.count > 0U && purity > 0.0F ? hued() : neutral, purity);
    const auto inked = [&] {
        const float3 held = metal::max(-metal::log10(metal::max(light, FLT_MIN)), 0.0F);
        return color * metal::exp10(-ink * metal::mix(float3(1.0F), held, parameters.relative));
    };
    const float3 printed = metal::all(ink == 0.0F) ? color : inked();
    return parameters.monochrome == 0.0F ? printed : metal::mix(printed, float3(metal::dot(printed, float3(parameters.response))), parameters.monochrome);
}

inline auto primary_applied(const float3 color, const Primary_parameters parameters) -> float3 {
    const float3 power = float3(parameters.power);
    const float span = parameters.white - parameters.black;
    const float3 beneath = 1.0F - metal::saturate(color);
    const float3 raised = color + float3(parameters.offset) + float3(parameters.lift) * beneath * beneath;
    const float3 shifted = (raised - parameters.anchor) * float3(parameters.scale) + (parameters.anchor - parameters.black);
    const float3 bent = (metal::all(power == 1.0F) || span == 0.0F ? shifted : metal::copysign(metal::fast::powr(metal::abs(shifted) / span, power), shifted) * span) + parameters.black;
    const float3 rgb = parameters.preserve_hue == 0.0F ? bent : preserve_hue(color, bent, parameters.preserve_hue);
    const float high = metal::max3(rgb.r, rgb.g, rgb.b);
    const float low = metal::max(metal::min3(rgb.r, rgb.g, rgb.b), 0.0F);
    const float spread = high > 0.0F ? 1.0F - low / high : 1.0F;
    const float muted = metal::select(spread * spread * 0.5F, (1.0F - spread) * (1.0F - spread), parameters.vibrance > 0.0F);
    const float chroma = parameters.saturation * (1.0F + parameters.vibrance * muted);
    return metal::clamp(metal::mix(float3(metal::dot(float3(parameters.luminance), rgb)), rgb, chroma), parameters.clamp_black, parameters.clamp_white);
}

inline auto wheels_applied(const float3 color, const Wheels_parameters parameters) -> float3 {
    const float3 luminance = float3(parameters.luminance);
    const float luma = metal::dot(luminance, color);
    const auto [lifted, raised] = smooth_edge(float2(0.0F, parameters.highlights_start), float2(parameters.shadows_end, parameters.highlights_end), float2(luma));
    const float3 bright = metal::mix(float3(parameters.midtones), float3(parameters.highlights), raised);
    const float3 balanced = color * float3(parameters.global) * metal::mix(float3(parameters.shadows), bright, lifted);
    const float3 saturation = float3(parameters.saturation);
    const float share = metal::mix(saturation.x, metal::mix(saturation.y, saturation.z, raised), lifted);
    return metal::mix(float3(metal::dot(luminance, balanced)), balanced, share);
}

template <typename Table>
inline auto ramp_from(const float3 color, const Ramp_parameters parameters, const Table colors, const Table opacity) -> float3 {
    const float luma = metal::dot(float3(parameters.luminance), color);
    const float lightness = metal::copysign(metal::fast::powr(metal::abs(luma), 1.0F / 3.0F), luma);
    const auto mapped = [&](const Table table) { return ramp_sample(table, 0U, table.get_width(), parameters.offset, (lightness - parameters.darkest) / (parameters.lightest - parameters.darkest)); };
    return metal::mix(color, mapped(colors).rgb, mapped(opacity).x);
}

inline auto ramp_applied(const float3 color, const Ramp_parameters parameters) -> float3 { return ramp_from(color, parameters, parameters.colors, parameters.opacity); }
#endif
