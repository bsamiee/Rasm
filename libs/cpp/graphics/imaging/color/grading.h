#pragma once

#include "graphics/imaging/masks/selection.h"
#include "graphics/shading/color/transfers.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/textures.h"
#include "measures.h"
#include "step_arguments.h"
#include "tone.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Grading_style_code : uint32_t { grading_style_code_log, grading_style_code_linear, grading_style_code_video } Grading_style_code;

typedef enum __attribute__((enum_extensibility(closed))) Zone_curve_code : uint32_t {
    zone_curve_code_identity,
    zone_curve_code_forward,
    zone_curve_code_inverse,
    zone_curve_code_tailed
} Zone_curve_code;

typedef enum __attribute__((enum_extensibility(closed))) Hue_curve_kind_code : uint32_t {
    hue_curve_kind_code_hue_hue,
    hue_curve_kind_code_hue_sat,
    hue_curve_kind_code_hue_lum,
    hue_curve_kind_code_lum_sat,
    hue_curve_kind_code_sat_sat,
    hue_curve_kind_code_lum_lum,
    hue_curve_kind_code_sat_lum,
    hue_curve_kind_code_hue_fx
} Hue_curve_kind_code;

typedef struct SUBJECT(color) Grading_style_parameters {
    float saturation_scale PARAMETER(parameter_unit_one, 1e-3F, 16.0F, "Factor that brings a saturated color of the style to a saturation of about 1") USUAL(1.0F, 4.0F);
    Grading_style_code style MEANING("Numbers the picture holds");
    Log_curve_parameters encoding MEANING("Curve from light to the stops a grade of light works in, unused by the other styles");
} Grading_style_parameters;

typedef struct Imaging_exposure {
    packed_float3 stops MEANING("Stops of light added to red, green and blue");
} Imaging_exposure;

typedef struct Imaging_transfer {
    shading_transfer curve;
    uint32_t inverted MEANING("1 turns codes into light, 0 light into codes");
} Imaging_transfer;

typedef struct Affine_parameters {
    metal_packed_float4x4 matrix;
} Affine_parameters;

typedef struct Range_parameters {
    float gain PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Factor on each channel") USUAL(0.0F, 2.0F);
    float offset PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Level added after it") USUAL(-1.0F, 1.0F);
    float low PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Lowest level the result keeps") USUAL(0.0F, 1.0F);
    float high PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Highest level the result keeps") USUAL(0.0F, 1.0F);
} Range_parameters;

typedef struct Cdl_parameters {
    uint32_t forward;
    uint32_t clamps;
    packed_float3 slope PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Factor on each channel") USUAL(0.5F, 2.0F);
    packed_float3 offset PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Level added to each channel after the slope") USUAL(-0.25F, 0.25F);
    packed_float3 power PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Power on each channel after the offset") USUAL(0.5F, 2.0F);
    float saturation PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Factor on the distance of a color from its gray") USUAL(0.0F, 2.0F);
    packed_float3 luma;
} Cdl_parameters;

typedef struct Primary_parameters {
    packed_float3 offset PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Level added to each channel") USUAL(-0.25F, 0.25F);
    float anchor PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Level the scale turns about") USUAL(0.0F, 1.0F);
    packed_float3 scale PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Factor on the distance of each channel from the anchor") USUAL(0.5F, 2.0F);
    float black PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Level the power starts at") USUAL(0.0F, 0.1F);
    float white PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Level the power leaves where it is") USUAL(0.5F, 2.0F);
    packed_float3 power PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Power on each channel between those two") USUAL(0.5F, 2.0F);
    packed_float3 luminance;
    float saturation PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Factor on the distance of a color from its gray") USUAL(0.0F, 2.0F);
    float vibrance PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Further saturation, most where a color is dull") USUAL(-1.0F, 1.0F);
    float clamp_black PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Lowest level the result keeps") USUAL(0.0F, 1.0F);
    float clamp_white PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Highest level the result keeps") USUAL(0.0F, 1.0F);
    packed_float3 lift PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Light added to black, which fades out toward 1") USUAL(-0.5F, 0.5F);
    float preserve_hue PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hue a power on each channel keeps");
} Primary_parameters;

typedef struct SUBJECT(color) imaging_tone_zone {
    float red PARAMETER(parameter_unit_one, 0.01F, 1.99F, "Light of the zone in red, darker below 1 and brighter above") USUAL(0.5F, 1.5F);
    float green PARAMETER(parameter_unit_one, 0.01F, 1.99F, "The same in green") USUAL(0.5F, 1.5F);
    float blue PARAMETER(parameter_unit_one, 0.01F, 1.99F, "The same in blue") USUAL(0.5F, 1.5F);
    float master PARAMETER(parameter_unit_one, 0.01F, 1.99F, "The same in all three, after them") USUAL(0.5F, 1.5F);
    float start PARAMETER(parameter_unit_one, -10.0F, 10.0F, "Level where the zone starts, and the middle of the midtones. Stops from middle gray in the linear style, codes in the others");
    float width PARAMETER(parameter_unit_one, -10.0F, 10.0F, "Levels the zone takes, and for shadows and highlights the level where it is whole");
} imaging_tone_zone;

typedef struct SUBJECT(color) imaging_tone_zones {
    imaging_tone_zone blacks;
    imaging_tone_zone shadows;
    imaging_tone_zone midtones;
    imaging_tone_zone highlights;
    imaging_tone_zone whites;
    float contrast PARAMETER(parameter_unit_one, 0.01F, 1.99F, "Steepness of the scale about middle gray, eased off toward both ends") USUAL(0.5F, 1.5F);
} imaging_tone_zones;

enum { imaging_tone_table_width = 9, imaging_tone_table_rows = 24 };

typedef struct Tone_parameters {
    metal_table_texture zones MEANING("Curves of the zones, as imaging_tone_zones_table writes them");
    Grading_style_parameters style;
    uint32_t zone_count;
} Tone_parameters;

typedef struct Rgb_curve_parameters {
    metal_table_texture curves;
    Grading_style_parameters style;
    float preserve_hue PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hue the curves of the channels keep");
} Rgb_curve_parameters;

typedef struct Hue_curve_parameters {
    metal_table_texture curves;
    Grading_style_parameters style;
    packed_float3 luminance;
} Hue_curve_parameters;

typedef enum __attribute__((enum_extensibility(closed))) Imaging_hue_space : uint32_t {
    imaging_hue_space_hexagonal MEANING("The hexagon of red, green and blue at constant luminance, as OpenColorIO grades hue"),
    imaging_hue_space_perceived MEANING("Oklab, where a hue stays itself as chroma rises")
} Imaging_hue_space;

typedef enum __attribute__((enum_extensibility(closed))) Imaging_selective_view : uint32_t {
    imaging_selective_view_graded,
    imaging_selective_view_isolated MEANING("The selection in color and the rest in gray"),
    imaging_selective_view_matte MEANING("The selection alone, as light")
} Imaging_selective_view;

typedef struct SUBJECT(color) Imaging_selective_grade {
    packed_float4 tint MEANING("Light the selection is mixed toward, its share in the last channel");
    float turn MEANING("Turns the hue moves");
    float chroma PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Factor on chroma") USUAL(0.0F, 2.0F);
    float density PARAMETER(parameter_unit_one, -1.0F, 8.0F, "Dye added to the color's own, 1 for twice as much and -1 for none. A gray holds no dye and stays") USUAL(-1.0F, 2.0F);
    float stops MEANING("Stops the light moves");
    Imaging_hue_space space MEANING("Where the hue turns and the chroma grows");
    Imaging_selective_view shown;
    uint32_t fields MEANING("1 where the chain of a selection follows this record, with the handles of its pictures. A picture without a slot is the color this step finds. 0 grades everything");
    imaging_canvas canvas MEANING("Lengths and time those fields are read in");
    Light_weights light;
    Grading_style_parameters style MEANING("How the picture is encoded, which the hexagonal space measures saturation by");
    float outside PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the selection left out of it. A field this follows selects as well, by the picture before the first step");
} Imaging_selective_grade;

typedef enum __attribute__((enum_extensibility(closed))) Imaging_color_moves_limit : uint32_t { imaging_color_moves_limit_rows = 16U, imaging_color_moves_limit_steps = 32U } Imaging_color_moves_limit;

typedef struct Imaging_color_move {
    packed_float3 from MEANING("Oklab color that moves");
    packed_float3 to MEANING("Oklab color it becomes. The same color as before holds it and what lies around it");
    packed_float3 reach MEANING("Oklab distance at which the change has faded, in lightness, in chroma and across hue. Infinity takes all of an axis along");
} Imaging_color_move;

typedef struct SUBJECT(color) Imaging_color_moves {
    uint32_t count
        MEANING("Moves that follow, each applied to what the ones before it left. Two colors never change places. Where a reach is far shorter than its way, a color stops short of its goal");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the change");
} Imaging_color_moves;

typedef struct Ink_change {
    packed_float3 ink PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Density of cyan, magenta and yellow added, where 1 passes a tenth of the light and a negative value takes ink away")
        USUAL(-1.0F, 1.0F);
    float black PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Density added to every channel") USUAL(-1.0F, 1.0F);
} Ink_change;

typedef struct SUBJECT(color) Selective_color_parameters {
    metal_table_texture families MEANING("One texel for each hue family, its ink change, and in the second row its center in turns, ascending, where 0 is magenta and 1/6 is red");
    uint32_t count MEANING("Hue families, 0 to change neutrals alone");
    Ink_change whites;
    Ink_change neutrals;
    Ink_change blacks;
    packed_float3 luminance MEANING("Share of each channel in luminance");
    float middle PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Light the neutral family is centered on") USUAL(0.1F, 0.3F);
    float reach PARAMETER(parameter_unit_stop, 0x1p-126F, __FLT_MAX__, "Stops from the middle to full white or black") USUAL(1.0F, 8.0F);
    packed_float3 response MEANING("Share of each channel in a black-and-white picture, from the film's sensitivity behind its filter");
    float monochrome PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of black and white, 0 keeps the color");
    float relative PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a change that scales with the ink a color already holds, 0 adds the same density everywhere");
    uint32_t reserved;
} Selective_color_parameters;

typedef struct Wheels_parameters {
    packed_float3 global PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Factor on all light, in each channel") USUAL(0.0F, 2.0F);
    packed_float3 shadows PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Factor on the shadows") USUAL(0.0F, 2.0F);
    packed_float3 midtones PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Factor on the midtones") USUAL(0.0F, 2.0F);
    packed_float3 highlights PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Factor on the highlights") USUAL(0.0F, 2.0F);
    float shadows_end PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Luminance where the shadows have faded into the midtones") USUAL(0.0F, 1.0F);
    float highlights_start PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Luminance where the highlights begin") USUAL(0.0F, 1.0F);
    float highlights_end PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Luminance from which on they are whole") USUAL(0.0F, 4.0F);
    packed_float3 luminance;
    packed_float3 saturation PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Factor on the saturation of shadows, midtones and highlights") USUAL(0.0F, 2.0F);
} Wheels_parameters;

typedef struct Ramp_parameters {
    packed_float3 luminance;
    float offset PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Shift along the colors, in shares of all of them") USUAL(-1.0F, 1.0F);
    float darkest PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Lightness, the cube root of luminance, at the first color") USUAL(0.0F, 1.0F);
    float lightest PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Lightness at the last color") USUAL(0.0F, 1.0F);
    metal_table_texture colors;
    metal_table_texture opacity;
} Ramp_parameters;

static_assert(sizeof(Grading_style_parameters) == 84U && alignof(Grading_style_parameters) == 4U);
static_assert(sizeof(Imaging_exposure) == 12U && alignof(Imaging_exposure) == 4U && sizeof(Imaging_transfer) == 236U && alignof(Imaging_transfer) == 4U);
static_assert(sizeof(Affine_parameters) == 64U && alignof(Affine_parameters) == 4U);
static_assert(sizeof(Range_parameters) == 16U && alignof(Range_parameters) == 4U);
static_assert(sizeof(Cdl_parameters) == 60U && alignof(Cdl_parameters) == 4U);
static_assert(sizeof(Primary_parameters) == 92U && alignof(Primary_parameters) == 4U);
static_assert(sizeof(imaging_tone_zone) == 24U && alignof(imaging_tone_zone) == 4U && sizeof(imaging_tone_zones) == 124U && alignof(imaging_tone_zones) == 4U);
static_assert(sizeof(Tone_parameters) == 96U && alignof(Tone_parameters) == 8U);
static_assert(sizeof(Rgb_curve_parameters) == 96U && alignof(Rgb_curve_parameters) == 8U);
static_assert(sizeof(Hue_curve_parameters) == 104U && alignof(Hue_curve_parameters) == 8U);
static_assert(sizeof(Imaging_hue_space) == 4U && sizeof(Imaging_selective_view) == 4U && sizeof(Imaging_color_moves_limit) == 4U);
static_assert(sizeof(Imaging_selective_grade) == 160U && alignof(Imaging_selective_grade) == 4U);
static_assert(sizeof(Imaging_color_move) == 36U && alignof(Imaging_color_move) == 4U && sizeof(Imaging_color_moves) == 8U && alignof(Imaging_color_moves) == 4U);
static_assert(sizeof(Ink_change) == 16U && alignof(Ink_change) == 4U);
static_assert(sizeof(Selective_color_parameters) == 104U && alignof(Selective_color_parameters) == 8U);
static_assert(sizeof(Wheels_parameters) == 84U && alignof(Wheels_parameters) == 4U);
static_assert(sizeof(Ramp_parameters) == 40U && alignof(Ramp_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] MEANING("Writes the curves of the zones that change anything to rows of imaging_tone_table_width texels, imaging_tone_table_rows at most, and gives the zone_count of Tone_parameters")
uint32_t imaging_tone_zones_table(imaging_tone_zones zones, Grading_style_code style, packed_float4* _Nonnull texels);

#ifdef __cplusplus
}
#endif
#endif

#ifdef __METAL_VERSION__
template <bool Inverse>
inline auto styled(const Grading_style_parameters style, const float3 color) -> float3 {
    return style.style == grading_style_code_linear ? style.encoding(color, Inverse) : color;
}

static inline auto hsy_saturation(const Grading_style_parameters style, const float3 rgb, const float luma) -> float {
    return style.saturation_scale * (style.style == grading_style_code_linear ? Relative_colorfulness::of(rgb, luma) : colorfulness(rgb - luma));
}

static inline auto hsy_gain(const Grading_style_parameters style, const float3 hsy, const float3 chroma) -> float {
    const float distance = colorfulness(chroma);
    const float saturation = safe_div(hsy.y, style.saturation_scale);
    const float blend = Relative_colorfulness::brightness(hsy.z);
    const float dark = (1.0F - blend) * distance * Relative_colorfulness::low_gain;
    const auto linear = [&] {
        const float bright = blend * distance;
        const float base = Relative_colorfulness::knee + 3.0F * hsy.z;
        const float slope = chroma.r + chroma.g + chroma.b;
        const float floor = Relative_colorfulness::chroma_floor * distance;
        const float difference = slope - floor;
        const float crossing = safe_div(Relative_colorfulness::least_divisor - base, difference);
        const float pivot = crossing * (dark + bright / metal::fma(crossing, floor, Relative_colorfulness::least_divisor));
        const bool floored = crossing > 0.0F ? (saturation < pivot) == (difference > 0.0F) : difference != 0.0F ? difference < 0.0F : base < Relative_colorfulness::least_divisor;
        const float constant_term = floored ? Relative_colorfulness::least_divisor : base;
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

template <int N, typename Table>
inline auto table_lanes(const Table table, const metal::vec<uint, N> rows) {
    return [&]<int... Lane>(metal::integer_sequence<int, Lane...>) {
        return [=](const metal::vec<uint, N> columns) { return metal::transpose(metal::matrix<float, N, 4>(table.read(uint2(columns[Lane], rows[Lane]))...)); };
    }(metal::make_integer_sequence<int, N>{});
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

[[gnu::always_inline]] inline auto tone_applied(const float3 color, const Tone_parameters parameters, const Step_payload payload) -> float3 {
    const auto graded = [&] {
        const Step_texels zones = payload.texels(parameters.zones);
        const float3 encoded = styled<false>(parameters.style, color);
        const float3 result = fold(Steps<imaging_tone_table_rows / 4>(metal::min(parameters.zone_count, zones.get_height() / 4U)), encoded, [&](const uint zone, const float3 held) {
            const uint row = 4U * zone;
            return zone_curve(zone_curve(held, table_lanes(zones, row + uint3(0U, 1U, 2U))), table_lanes(zones, uint3(row + 3U)));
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

[[gnu::always_inline]] inline auto rgb_curve_applied(const float3 color, const Rgb_curve_parameters parameters, const Step_payload payload) -> float3 {
    const Step_texels curves = payload.texels(parameters.curves);
    const float3 encoded = styled<false>(parameters.style, color);
    const float3 curved = curve_value(encoded, table_lanes(curves, uint3(0U, 1U, 2U)), encoded);
    const float3 mastered = styled<true>(parameters.style, curve_value(curved, table_lanes(curves, uint3(3U)), curved));
    return parameters.preserve_hue == 0.0F ? mastered : preserve_hue(styled<true>(parameters.style, curved), mastered, parameters.preserve_hue);
}

[[gnu::always_inline]] inline auto hue_curve_applied(const float3 color, const Hue_curve_parameters parameters, const Step_payload payload) -> float3 {
    const Step_texels curves = payload.texels(parameters.curves);
    const float3 weights = float3(parameters.luminance);
    const float3 hsy = to_hsy(color, weights, parameters.style);
    const float level = styled<false>(parameters.style, float3(hsy.z)).x;
    const auto curved = [&](const auto t, const auto kinds, const auto identity) __attribute__((always_inline)) { return curve_value(t, table_lanes(curves, kinds), identity); };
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

inline auto selective_color_applied(const float3 color, const Selective_color_parameters parameters, const Step_payload payload) -> float3 {
    const float3 light = metal::max(color, 0.0F);
    const float high = metal::max3(light.r, light.g, light.b);
    const float low = metal::min3(light.r, light.g, light.b);
    const float purity = 1.0F - safe_div(low, high, 1.0F);
    const float stops = (light_stops(metal::dot(light, float3(parameters.luminance))) - metal::log2(parameters.middle)) / parameters.reach;
    const auto density = [](const Ink_change change) { return float3(change.ink) + change.black; };
    const float2 ends = metal::smoothstep(0.0F, 1.0F, float2(stops, -stops));
    const float3 neutral = metal::mix(metal::mix(density(parameters.neutrals), density(parameters.whites), ends.x), density(parameters.blacks), ends.y);
    const auto hued = [&] {
        const Step_texels families = payload.texels(parameters.families);
        const float hue = hexcone_hue(light);
        const uint count = metal::min(parameters.count, families.get_width());
        const auto center = [&](const uint family) { return families.read(uint2(family, 1U)).r; };
        const uint above = partition_point(0U, count, [&](const uint family) { return center(family) <= hue; });
        const uint2 near((above + count - 1U) % count, above % count);
        const float place = hue - center(near.x) + float(above == 0U);
        const float span = center(near.y) - center(near.x) + float(near.y <= near.x);
        const float4 change = metal::mix(families.read(uint2(near.x, 0U)), families.read(uint2(near.y, 0U)), metal::smoothstep(0.0F, 1.0F, place / span));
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

inline auto affine_applied(const float3 color, const Affine_parameters parameters) -> float3 { return (transform(parameters.matrix) * float4(color, 1.0F)).rgb; }

inline auto range_applied(const float3 color, const Range_parameters parameters) -> float3 { return metal::clamp(color * parameters.gain + parameters.offset, parameters.low, parameters.high); }

inline auto exposure_applied(const float3 color, const Imaging_exposure exposure) -> float3 { return color * metal::exp2(float3(exposure.stops)); }

inline auto transferred(const float3 color, const Imaging_transfer step) -> float3 { return transfer_applied(color, step.curve, step.inverted != 0U); }

inline auto cdl_applied(const float3 color, const Cdl_parameters parameters) -> float3 {
    const auto bounded = [&](const float3 value) { return parameters.clamps != 0U ? metal::saturate(value) : value; };
    const auto raised = [&](const float3 value) {
        const float3 signal = metal::select(value, float3(0.0F), metal::isnan(value));
        return metal::select(metal::powr(metal::max(bounded(signal), 0.0F), float3(parameters.power)), signal, bool3(parameters.clamps == 0U) && signal < 0.0F);
    };
    const auto saturated = [&](const float3 value) {
        const float luma = metal::dot(value, float3(parameters.luma));
        return metal::fma(float3(parameters.saturation), value - luma, float3(luma));
    };
    const float3 slope = float3(parameters.slope);
    const float3 offset = float3(parameters.offset);
    return bounded(parameters.forward != 0U ? saturated(raised(metal::fma(color, slope, offset))) : (raised(saturated(bounded(color))) - offset) * slope);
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
    const float spread = 1.0F - safe_div(low, high);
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

inline auto ramp_applied(const float3 color, const Ramp_parameters parameters, const Step_payload payload) -> float3 {
    const float luma = metal::dot(float3(parameters.luminance), color);
    const float lightness = metal::copysign(metal::fast::powr(metal::abs(luma), 1.0F / 3.0F), luma);
    const float place = (lightness - parameters.darkest) / (parameters.lightest - parameters.darkest);
    const auto mapped = [&](const Step_texels table) { return ramp_sample(table, 0U, table.get_width(), parameters.offset, place); };
    return metal::mix(color, mapped(payload.texels(parameters.colors)).rgb, mapped(payload.texels(parameters.opacity, 1)).x);
}

// --- [SELECTIVE]

inline auto dyed(const float3 rgb, const float density) -> float3 {
    const float3 light = metal::max(rgb, 0.0F);
    const float peak = metal::max3(light.r, light.g, light.b);
    const auto denser = [&] {
        const Band_spectrum dye = Band_spectrum::reflecting(light / peak);
        const Band_spectrum added = dye.mapped([&](const float4 passed) { return metal::powr(metal::max(passed, 1e-4F), 1.0F + density); });
        return rgb + peak * (added.color() - dye.color());
    };
    return density != 0.0F && peak > 0.0F ? denser() : rgb;
}

[[gnu::always_inline]] inline auto selective_graded(const float4 color, const Imaging_selective_grade grade, const float share) -> float4 {
    const float3 weights = grade.light.shares();
    const auto recolored = [&]() __attribute__((always_inline)) -> float3 {
        switch (grade.space) {
        case imaging_hue_space_hexagonal: {
            const float3 hsy = to_hsy(color.rgb, weights, grade.style);
            return from_hsy(float3(hsy.x + grade.turn, hsy.y * grade.chroma, hsy.z), weights, grade.style);
        }
        case imaging_hue_space_perceived: {
            const float3 lab = rgb_to_oklab(color.rgb);
            return oklab_to_rgb(float3(lab.x, grade.chroma * (rotation(math_tau * grade.turn) * lab.yz)));
        }
        }
    };
    const auto graded = [&]() __attribute__((always_inline)) {
        const float4 tint(grade.tint);
        const float3 moved = metal::exp2(grade.stops) * dyed(grade.turn == 0.0F && grade.chroma == 1.0F ? color.rgb : recolored(), grade.density);
        return metal::mix(color.rgb, oklch_mix(float4(moved, 1.0F), float4(tint.rgb, 1.0F), tint.a).rgb, share);
    };
    const auto shown = [&]() __attribute__((always_inline)) -> float3 {
        switch (grade.shown) {
        case imaging_selective_view_graded:
            return share > 0.0F ? graded() : color.rgb;
        case imaging_selective_view_isolated:
            return metal::mix(float3(grade.light(color.rgb)), color.rgb, share);
        case imaging_selective_view_matte:
            return share;
        }
    };
    return float4(shown(), color.a);
}

[[gnu::always_inline]] inline auto selective_grade_applied(const float4 color, const Step_site site, const Imaging_selective_grade grade, const Step_payload payload) -> float4 {
    const auto picked = [&]() __attribute__((always_inline)) {
        const Field_textures textures = Field_textures::behind(payload.first, grade.canvas.lengths(site.extent));
        return selected(payload.first, grade.canvas.site(site.point, site.extent), Selection_host{textures, associated(color)});
    };
    return selective_graded(color, grade, (1.0F - grade.outside) * (grade.fields != 0U ? picked() : 1.0F));
}

// --- [MOVES]

inline auto move_weight(const float3 place, const float3 center, const float3 reach) -> float {
    const float chroma = metal::length(center.yz);
    const float2 outward = chroma > 1e-4F ? center.yz / chroma : float2(1.0F, 0.0F);
    const float3 offset = place - center;
    const float left = metal::max(1.0F - metal::length_squared(float3(offset.x, metal::dot(offset.yz, outward), wedge(outward, offset.yz)) / reach), 0.0F);
    return left * left * left;
}

[[gnu::always_inline]] inline auto color_carried(const float3 start, const Imaging_color_moves moves, const device Imaging_color_move* const rows) -> float3 {
    constexpr float margin = 2.0F;
    const Steps<imaging_color_moves_limit_rows> count(moves.count);
    const auto holds = [](const Imaging_color_move row) { return metal::all(float3(row.from) == float3(row.to)); };
    const auto sharpness = [](const Imaging_color_move row) { return 1.0F / metal::min3(row.reach[0], row.reach[1], row.reach[2]); };
    const float held_sharpness = fold(count, 0.0F, [&](const uint at, const float sum) { return holds(rows[at]) ? sum + sharpness(rows[at]) : sum; });
    const auto free = [&](const float3 place) {
        return fold(count, 1.0F, [&](const uint at, const float left) { return holds(rows[at]) ? left * (1.0F - move_weight(place, rows[at].from, rows[at].reach)) : left; });
    };
    return fold(count, start, [&](const uint at, const float3 before) {
        const Imaging_color_move row = rows[at];
        const float3 way = moves.share * (float3(row.to) - float3(row.from));
        const float needed = margin * metal::length(way) * (sharpness(row) + held_sharpness);
        const Steps<imaging_color_moves_limit_steps> steps(metal::max(metal::ceil(needed), float(metal::any(way != 0.0F))));
        const float3 stride = way / float(metal::max(steps.count, 1U));
        const float reached = metal::min(1.0F, float(steps.count) / metal::max(needed, FLT_MIN));
        return fold(steps, before, [&](const uint step, const float3 place) {
            const float weight = move_weight(place, float3(row.from) + float(step) * stride, row.reach);
            return weight > 0.0F ? place + weight * reached * free(place) * stride : place;
        });
    });
}

[[gnu::always_inline]] inline auto color_moves_applied(const float3 color, const Imaging_color_moves moves, const Step_payload payload) -> float3 {
    const float3 start = rgb_to_oklab(color);
    const float3 goal = color_carried(start, moves, reinterpret_cast<const device Imaging_color_move*>(payload.first));
    return metal::all(goal == start) ? color : oklab_to_rgb(goal);
}
#endif
