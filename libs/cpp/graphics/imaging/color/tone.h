#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/transfers.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"

#include "measures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_tone_curve_white : uint32_t {
    imaging_tone_curve_white_none,
    imaging_tone_curve_white_scaled,
    imaging_tone_curve_white_bent
} imaging_tone_curve_white;

typedef struct imaging_tone_curve {
    float preserve_hue PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hue of the light a curve on each channel keeps");
    float peak PARAMETER(parameter_unit_one, 0x1p-23F, __FLT_MAX__, "Brightest light of the display, where 1 is paper white") USUAL(1.0F, 8.0F);
    float middle_gray PARAMETER(
        parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Scene light of middle gray, which a brighter display shows as paper white does. The logarithmic curve lifts it with the peak") USUAL(0.1F, 0.25F);
    uint32_t mirrored MEANING("1 to bend light below zero as light above it, 0 to show it as black");
    uint32_t inverted MEANING("1 to return the light a curve took");
} imaging_tone_curve;

typedef struct imaging_tone_curve_sigmoid {
    imaging_tone_curve tone_curve;
    float offset MEANING("Scene light added before the curve, as fog in the film");
    float exponent MEANING("Steepness of the film. With no skew, contrast at middle gray over the share of the peak left above it");
    float skew MEANING("Steepness of the paper, 1 for a curve as round in the shadows as in the highlights");
    float shown_gray MEANING("Light middle gray is shown at");
} imaging_tone_curve_sigmoid;

typedef struct imaging_tone_curve_segmented {
    imaging_tone_curve tone_curve;
    packed_float2 toe MEANING("Light where the toe meets the straight part, and the level it is shown at");
    float shoulder MEANING("Light where the straight part meets the shoulder");
    float end MEANING("Light where the shoulder levels off");
    float top MEANING("Level it levels off at, before the power");
    float gamma PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Power on the levels of the whole curve") USUAL(0.5F, 2.0F);
    float white MEANING("Light shown as paper white");
} imaging_tone_curve_segmented;

typedef struct imaging_tone_curve_logarithmic {
    shading_texture_table statistic MEANING("Measured light shown at the peak, in place of the stated white");
    imaging_tone_curve tone_curve;
    float white PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Light shown at the peak") USUAL(1.0F, 100.0F);
    float bias PARAMETER(
        parameter_unit_one, 0x1p-126F, 1.0F, "How late the base of the logarithm grows from 2 in the shadows to 10 at the peak. 0.85 in the paper of Drago, less for brighter midtones")
        USUAL(0.7F, 0.9F);
} imaging_tone_curve_logarithmic;

typedef struct imaging_tone_curve_rational {
    shading_texture_table statistic MEANING("Measured light shown as paper white, in place of the stated white");
    imaging_tone_curve tone_curve;
    float exposure PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Factor on the light before the curve") USUAL(0.25F, 4.0F);
    float white PARAMETER(parameter_unit_one, 0x1p-126F, INFINITY, "Light shown as paper white") USUAL(1.0F, 16.0F);
    imaging_tone_curve_white role MEANING("Whether white is left where the curve puts it, scales the curve, or sets its quadratic term");
    float ceiling PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Highest level the curve gives, where 1 is paper white, or the peak on a brighter display");
    packed_float2 numerator PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Quadratic and linear term above the line") LANES("quadratic", "linear");
    packed_float3 denominator PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Quadratic, linear and constant term below it") LANES("quadratic", "linear", "constant");
} imaging_tone_curve_rational;

typedef struct imaging_eetf {
    float source PARAMETER(parameter_unit_candela_per_square_meter, 0x1p-23F, __FLT_MAX__, "Peak luminance of the display the picture was graded on") USUAL(400.0F, 10000.0F);
    float peak PARAMETER(parameter_unit_candela_per_square_meter, 0x1p-23F, __FLT_MAX__, "Peak luminance of the display that shows it") USUAL(100.0F, 2000.0F);
    float black PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Level of its black, as a share of the coded range");
    float knee_offset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How early below the peak the roll-off starts, 0 at the peak itself and 0.5 as ITU-R BT.2408 states it") USUAL(0.0F, 1.0F);
    float white PARAMETER(parameter_unit_candela_per_square_meter, 0x1p-23F, __FLT_MAX__, "Luminance light 1 of the picture stands for") USUAL(80.0F, 203.0F);
} imaging_eetf;

typedef struct imaging_photoreceptor {
    float intensity;
    uint32_t has_contrast;
    float contrast;
    float light;
    float chromatic;
    packed_float3 luminance;
    shading_texture_table log_mean;
    shading_texture_table log_maximum;
    shading_texture_table log_minimum;
    shading_texture_table mean_color;
} imaging_photoreceptor;

typedef struct SUBJECT(tone) imaging_night_sight {
    float candela PARAMETER(parameter_unit_candela_per_square_meter, 1.0e-6F, 1.0e+5F, "Luminance light 1 of the picture stands for") USUAL(0.01F, 100.0F);
    float rods_alone PARAMETER(parameter_unit_candela_per_square_meter, 1.0e-6F, 1.0F, "Luminance below which the eye sees by its rods alone, without color") USUAL(0.005F, 0.01F);
    float cones_alone PARAMETER(parameter_unit_candela_per_square_meter, 0.01F, 100.0F, "Luminance above which it sees by its cones alone, as by day") USUAL(3.0F, 6.0F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the change the picture takes");
    packed_float2 cast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Chromaticity the light of the rods is shown in") LANES("x", "y");
    shading_color_gamut working MEANING("Primaries of the picture");
} imaging_night_sight;

static_assert(sizeof(imaging_tone_curve_white) == 4U && alignof(imaging_tone_curve_white) == 4U);
static_assert(sizeof(imaging_tone_curve) == 20U && alignof(imaging_tone_curve) == 4U);
static_assert(sizeof(imaging_tone_curve_sigmoid) == 36U && alignof(imaging_tone_curve_sigmoid) == 4U);
static_assert(sizeof(imaging_tone_curve_segmented) == 48U && alignof(imaging_tone_curve_segmented) == 4U);
static_assert(sizeof(imaging_tone_curve_logarithmic) == 40U && alignof(imaging_tone_curve_logarithmic) == 8U);
static_assert(sizeof(imaging_tone_curve_rational) == 64U && alignof(imaging_tone_curve_rational) == 8U);
static_assert(sizeof(imaging_eetf) == 20U && alignof(imaging_eetf) == 4U);
static_assert(sizeof(imaging_photoreceptor) == 64U && alignof(imaging_photoreceptor) == 8U);
static_assert(sizeof(imaging_night_sight) == 96U && alignof(imaging_night_sight) == 4U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline imaging_tone_curve_rational imaging_tone_curve_hable(
    const imaging_tone_curve tone_curve, const float shoulder, const float linear, const float angle, const float toe, const float toe_rise, const float toe_run, const float white) {
    const imaging_tone_curve_rational curve = {
        .statistic = {},
        .tone_curve = tone_curve,
        .exposure = 1.0F,
        .white = white,
        .role = imaging_tone_curve_white_scaled,
        .ceiling = __FLT_MAX__,
        .numerator = {shoulder * (1.0F - toe_rise / toe_run), linear * (angle - toe_rise / toe_run)},
        .denominator = {shoulder, linear, toe * toe_run},
    };
    return curve;
}

MEANING("Keeps middle gray and its contrast, and shows black at the stated light. skew above 0 opens the shadows and brings the lights to white sooner") static inline imaging_tone_curve_sigmoid
imaging_tone_curve_sigmoid_of(const imaging_tone_curve tone_curve, const float contrast, const float skew, const float black) {
    const float gray = tone_curve.middle_gray;
    const float paper = __builtin_powf(5.0F, -skew);
    const float response = __builtin_powf(gray / tone_curve.peak, 1.0F / paper);
    const float fog = __builtin_powf(black / tone_curve.peak, 1.0F / paper);
    const float slope = contrast * (1.0F - gray) / (1.0F - response);
    const float film = slope / paper;
    const float shift = __builtin_logf(gray / black) / slope + (__builtin_log1pf(-fog) - __builtin_log1pf(-response)) / film;
    const imaging_tone_curve_sigmoid curve = {.tone_curve = tone_curve, .offset = black > 0.0F ? gray / __builtin_expm1f(shift) : 0.0F, .exponent = film, .skew = paper, .shown_gray = gray};
    return curve;
}

MEANING("Hable's toe, straight part and shoulder, which reaches white the stated stops above 1. All else but gamma runs from 0 to 1") static inline imaging_tone_curve_segmented
imaging_tone_curve_segmented_of(
    const imaging_tone_curve tone_curve, const float toe_strength, const float toe_length, const float stops, const float shoulder_length, const float shoulder_angle, const float gamma) {
    const float toe = 0.5F * __builtin_powf(__builtin_fminf(__builtin_fmaxf(toe_length, 0.0F), 1.0F), 2.2F);
    const float lift = (1.0F - __builtin_fminf(__builtin_fmaxf(toe_strength, 0.0F), 1.0F)) * toe;
    const float above = __builtin_fmaxf(stops, 0.0F);
    const float white = toe - lift + __builtin_exp2f(above);
    const float overshoot = __builtin_fminf(__builtin_fmaxf(shoulder_angle, 0.0F), 1.0F) * above;
    const imaging_tone_curve_segmented curve = {
        .tone_curve = tone_curve,
        .toe = {toe, lift},
        .shoulder = toe + (1.0F - __builtin_fminf(__builtin_fmaxf(shoulder_length, 1.0e-5F), 0.99999F)) * (1.0F - lift),
        .end = white * (1.0F + 2.0F * overshoot),
        .top = 1.0F + 0.5F * overshoot,
        .gamma = gamma,
        .white = white
    };
    return curve;
}

#else

// --- [TYPES] ---------------------------------------------------------------------------

struct Hue_preservation {
    static auto applied(const float3 input, const float3 mapped, const float preserve) -> float3 {
        const uint3 order = channel_order(input).zyx;
        const float3 light = metal::clamp(ranked(input, order), -FLT_MAX, FLT_MAX);
        const float3 alone = ranked(mapped, order);
        const float part = linearstep(light.x, light.z, light.y);
        const float naive = metal::mix(alone.y, metal::mix(alone.x, alone.z, part), preserve);
        const float energy = alone.x + metal::mix(naive, alone.y, gray_share(light.x, light.y)) + alone.z;
        const bool lowered = naive <= alone.y;
        const float kept = lowered ? alone.z : alone.x;
        const float share = lowered ? part : 1.0F - part;
        const float middle = ((1.0F - preserve) * alone.y + preserve * (share * kept + (1.0F - share) * (energy - kept))) / (1.0F + preserve * (1.0F - share));
        const float moved = energy - kept - middle;
        return placed_by(lowered ? float3(moved, middle, kept) : float3(kept, middle, moved), order);
    }

    template <typename Shown, typename Restored>
    static auto restored(const float3 color, const Shown shown, const Restored scene, const float preserve) -> float3 {
        constexpr uint steps = 1U << FLT_MANT_DIG;

        struct Middle {
            float share;
            float light;
            float moved;
            float gray;
        };

        const uint3 order = channel_order(color).zyx;
        const float2 reach(shown(-FLT_MAX), shown(FLT_MAX));
        const float3 level = metal::clamp(ranked(color, order), reach.x, reach.y);
        const float3 alone = scene(level);
        const bool raised = metal::mix(level.x, level.z, linearstep(alone.x, alone.z, alone.y)) > level.y;
        const float kept_level = raised ? level.x : level.z;
        const float moved_level = raised ? level.z : level.x;
        const float kept = raised ? alone.x : alone.z;
        const float darkest = scene(reach.x);
        const auto at = [&](const float middle) {
            const float share = metal::saturate(safe_div((level.y - (1.0F - preserve) * middle) / preserve - moved_level, kept_level - moved_level));
            const float light = scene(middle);
            const float apart = (light - share * kept) / (1.0F - share);
            const float moved = raised ? metal::max(apart, light) : metal::min(metal::max(apart, darkest), light);
            return Middle{share, light, moved, gray_share(raised ? kept : moved, light)};
        };
        const auto left = [&](const float middle) {
            const Middle held = at(middle);
            const float moved = shown(held.moved);
            const float naive = metal::mix(middle, metal::mix(moved, kept_level, held.share), preserve);
            return (moved_level - moved) * (1.0F + preserve * (1.0F - held.share)) - held.gray * (middle - naive);
        };
        const auto placed = [&](const uint step) { return metal::mix(level.y, kept_level, float(step) / float(steps)); };
        const float middle = placed(partition_point<FLT_MANT_DIG>(0U, steps, [&](const uint step) { return raised ? left(placed(step)) <= 0.0F : left(placed(step)) >= 0.0F; }));
        const Middle found = at(middle);
        const float gray = preserve * found.gray;
        const float weight = 1.0F + preserve * (1.0F - found.share);
        const float moved = scene((moved_level * weight - gray * (middle - found.share * kept_level)) / (weight - gray * (1.0F - found.share)));
        return placed_by(raised ? float3(kept, found.light, moved) : float3(moved, found.light, kept), order);
    }

private:
    static auto ranked(const float3 color, const uint3 order) -> float3 { return float3(color[order.x], color[order.y], color[order.z]); }

    static auto placed_by(const float3 ranked, const uint3 order) -> float3 {
        const uint3 channels(0U, 1U, 2U);
        return metal::select(metal::select(float3(ranked.z), float3(ranked.y), channels == order.y), float3(ranked.x), channels == order.x);
    }

    static auto gray_share(const float darkest, const float middle) -> float {
        const float ratio = darkest > 0.0F ? darkest / middle : 0.0F;
        return 2.0F * ratio / (1.0F + ratio);
    }
};

struct Tone_curve {
    template <typename Parameters>
    [[gnu::always_inline]] static auto applied(const float3 color, const Parameters parameters) -> float3 {
        const auto curve = curve_of(parameters);
        const imaging_tone_curve display = display_of(parameters);
        const auto mirrored = [&](const auto value, const auto bent) {
            const auto held = display.mirrored != 0U ? value : metal::max(value, 0.0F);
            return metal::copysign(bent(metal::abs(held)), held);
        };
        const auto shown = [&](const auto light) { return mirrored(light, [&](const auto held) { return curve(held); }); };
        const auto restored = [&](const auto level) { return mirrored(level, [&](const auto held) { return metal::min(curve.restored(held), FLT_MAX); }); };
        if constexpr (metal::is_same_v<Parameters, imaging_tone_curve>) {
            return display.inverted != 0U ? restored(color) : shown(color);
        } else {
            const bool preserve = display.preserve_hue > 0.0F && metal::all(color != color.yzx);
            return display.inverted != 0U ? (preserve ? Hue_preservation::restored(color, shown, restored, display.preserve_hue) : restored(color))
                                          : (preserve ? Hue_preservation::applied(color, shown(color), display.preserve_hue) : shown(color));
        }
    }

private:
    template <typename T>
    static auto softplus(const T x) -> T {
        return metal::max(x, 0.0F) + log1p(metal::exp(-metal::abs(x)));
    }

    template <typename T>
    static auto inverse_softplus(const T y) -> T {
        return y + metal::log(-expm1(-y));
    }

    template <typename Curve>
    struct Display_curve {
        Curve paper;
        float gain;
        float peak;

        template <typename Light>
        auto operator()(const Light light) const -> Light {
            return peak * paper(gain * light);
        }

        template <typename Light>
        auto restored(const Light shown) const -> Light {
            return paper.restored(shown / peak) / gain;
        }
    };

    struct Sigmoid_curve {
        float offset;
        float exponent;
        float skew;
        float peak;
        float level;

        template <typename Light>
        auto operator()(const Light light) const -> Light {
            const Light film = exponent > 0.0F ? exponent * metal::log(offset + light) : Light(0.0F);
            return peak * metal::exp(-skew * softplus(level - film));
        }

        template <typename Light>
        auto restored(const Light shown) const -> Light {
            const Light below = metal::max((peak - shown) / peak, 0.5F * FLT_EPSILON);
            const Light share = metal::select(metal::log(shown / peak), log1p(-below), below < 0.5F);
            return metal::max(metal::exp((level - inverse_softplus(-share / skew)) / exponent) - offset, 0.0F);
        }
    };

    struct Segmented_curve {
        float2 toe;
        float shoulder;
        float end;
        float gamma;
        float ceiling;
        float2 scale;
        float2 power;
        float white;

        template <typename Light>
        auto operator()(const Light light) const -> Light {
            const Light straight = metal::powr(metal::max(toe.y + light - toe.x, 0.0F), gamma);
            const Light low = scale.x * metal::powr(safe_div(light, Light(toe.x)), power.x);
            const Light high = ceiling + scale.y * metal::powr(metal::saturate(safe_div(end - light, Light(end - shoulder))), power.y);
            return metal::select(metal::select(high, straight, light < shoulder), low, light < toe.x) / white;
        }

        template <typename Light>
        auto restored(const Light shown) const -> Light {
            const Light level = shown * white;
            const Light straight = toe.x + metal::powr(level, 1.0F / gamma) - toe.y;
            const Light low = toe.x * metal::powr(safe_div(level, Light(scale.x)), 1.0F / power.x);
            const Light high = end - (end - shoulder) * metal::powr(metal::saturate(safe_div(level - ceiling, Light(scale.y))), 1.0F / power.y);
            return metal::select(metal::select(high, straight, level < ceiling + scale.y), low, level < scale.x);
        }
    };

    struct Rational_curve {
        static constexpr constant float farthest = 0x1p60F;
        float2 numerator;
        float3 denominator;
        float exposure;
        float scale;
        float ceiling;

        template <typename Light>
        auto operator()(const Light light) const -> Light {
            const Light x = metal::min(exposure * light, farthest);
            const Light level = scale * (numerator.x * x + numerator.y) / (denominator.x * x + denominator.y + safe_div(Light(denominator.z), x, Light(INFINITY)));
            return metal::clamp(level, 0.0F, ceiling);
        }

        template <typename Light>
        auto restored(const Light shown) const -> Light {
            const Light level = metal::min(metal::min(shown, ceiling) / scale, farthest);
            const Light a = numerator.x - denominator.x * level;
            const Light b = numerator.y - denominator.y * level;
            const Light c = denominator.z * level;
            const Light root = metal::sqrt(metal::max(b * b + 4.0F * a * c, 0.0F));
            return metal::max(metal::select((root - b) / (2.0F * metal::max(a, FLT_EPSILON)), 2.0F * c / metal::max(root + b, FLT_EPSILON), b >= 0.0F || a <= 0.0F), 0.0F) / exposure;
        }
    };

    struct Logarithmic_curve {
        float power;
        float white;
        float scale;

        template <typename Light>
        auto operator()(const Light light) const -> Light {
            const Light held = metal::min(light, FLT_MAX);
            const Light bent = power > 0.0F ? power * (metal::log(held) - white) : Light(0.0F);
            return scale * log1p(held) / (M_LN2_F + softplus(2.0F * M_LN2_F + bent));
        }

        auto restored(const float shown) const -> float {
            return as_type<float>(partition_point(0U, as_type<uint>(FLT_MAX), [&](const uint light) { return (*this)(as_type<float>(light)) < shown; }));
        }

        auto restored(const float3 shown) const -> float3 {
            return lanes_of<3, float>([&](const int channel) { return restored(shown[channel]); });
        }
    };

    struct Neutral_curve {
        static constexpr constant float fresnel = 0.04F;
        static constexpr constant float desaturation = 0.15F;
        float peak;
        float start;

        auto operator()(const float3 light) const -> float3 {
            const float3 held = metal::min(light, FLT_MAX);
            const float least = metal::min3(held.r, held.g, held.b);
            const float3 shifted = held - (least < 2.0F * fresnel ? least - least * least / (4.0F * fresnel) : fresnel);
            const float brightest = metal::max3(shifted.r, shifted.g, shifted.b);
            const float room = peak - start;
            const float compressed = peak - room * room / (brightest + room - start);
            return brightest < start ? shifted : metal::mix(shifted * (compressed / brightest), float3(compressed), 1.0F - 1.0F / (desaturation * (brightest - compressed) + 1.0F));
        }

        auto restored(const float3 shown) const -> float3 {
            const float brightest = metal::max3(shown.r, shown.g, shown.b);
            const float least = metal::min3(shown.r, shown.g, shown.b);
            const float room = peak - start;
            const auto expanded = [&] {
                const float reached = brightest + safe_div(least, desaturation * (brightest - least), INFINITY);
                const float before = metal::min(room * room / metal::max(peak - brightest, FLT_EPSILON) - room + start, reached);
                return (brightest + (shown - brightest) * (desaturation * (before - brightest) + 1.0F)) * (before / brightest);
            };
            const float3 shifted = metal::max(brightest < start ? shown : expanded(), 0.0F);
            const float darkest = metal::min3(shifted.r, shifted.g, shifted.b);
            return shifted + (darkest < fresnel ? 2.0F * metal::sqrt(fresnel * darkest) - darkest : fresnel);
        }
    };

    static auto white_of(shading_texture_table statistic, float value) -> float;

    template <typename Curve>
    static auto shown_by(const imaging_tone_curve display, const Curve paper) -> Display_curve<Curve> {
        const float gray = paper(display.middle_gray);
        const float gain = display.peak == 1.0F ? 1.0F : gray > 0.0F ? paper.restored(gray / display.peak) / display.middle_gray : 1.0F / display.peak;
        return {paper, gain, display.peak};
    }

    static auto curve_of(const imaging_tone_curve_sigmoid curve) -> Sigmoid_curve {
        const imaging_tone_curve display = curve.tone_curve;
        const float gray = inverse_softplus(metal::log(display.peak / curve.shown_gray) / curve.skew) + curve.exponent * metal::log(curve.offset + display.middle_gray);
        return {curve.offset, curve.exponent, curve.skew, display.peak, gray};
    }

    static auto curve_of(const imaging_tone_curve_segmented curve) -> Display_curve<Segmented_curve> {
        const float2 toe(curve.toe);
        const float knee = toe.y + curve.shoulder - toe.x;
        const float ceiling = metal::powr(curve.top, curve.gamma);
        const float bent = metal::powr(knee, curve.gamma);
        const float2 slope = curve.gamma * float2(toe.x, curve.end - curve.shoulder) * float2(1.0F, metal::powr(knee, curve.gamma - 1.0F));
        const float2 scale(metal::powr(toe.y, curve.gamma), bent - ceiling);
        const float2 power = safe_div(slope, float2(toe.y, ceiling - bent), float2(1.0F));
        const Segmented_curve stated{toe, curve.shoulder, curve.end, curve.gamma, ceiling, scale, power, 1.0F};
        const float white = stated(curve.white);
        return shown_by(curve.tone_curve, with<&Segmented_curve::white>(stated, white > 0.0F ? white : 1.0F));
    }

    static auto curve_of(const imaging_tone_curve_rational curve) -> Display_curve<Rational_curve> {
        const float2 above(curve.numerator);
        const float3 below(curve.denominator);
        const float level = curve.role == imaging_tone_curve_white_none ? 1.0F : white_of(curve.statistic, curve.white);
        const float white = curve.exposure * level;
        const float bend = below.x + (below.y - above.y) / white + below.z / (white * white);
        const Rational_curve stated{float2(curve.role == imaging_tone_curve_white_bent ? bend : above.x, above.y), below, curve.exposure, 1.0F, FLT_MAX};
        const float shown = curve.role == imaging_tone_curve_white_scaled ? stated(level) : 1.0F;
        return shown_by(curve.tone_curve, with<&Rational_curve::scale, &Rational_curve::ceiling>(stated, shown > 0.0F ? 1.0F / shown : 1.0F, curve.ceiling));
    }

    static auto curve_of(const imaging_tone_curve_logarithmic curve) -> Logarithmic_curve {
        const float white = white_of(curve.statistic, curve.white);
        return {-metal::log2(curve.bias), metal::log(white), curve.tone_curve.peak * M_LN10_F / log1p(white)};
    }

    static auto curve_of(const imaging_tone_curve display) -> Neutral_curve { return {display.peak, 0.8F * metal::min(display.peak, 1.0F) - Neutral_curve::fresnel}; }

    template <typename Parameters>
    static auto display_of(const Parameters parameters) -> imaging_tone_curve {
        return parameters.tone_curve;
    }

    static auto display_of(const imaging_tone_curve parameters) -> imaging_tone_curve { return parameters; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto observed_statistic(const shading_texture_table statistic) -> float4 {
    const float4 sample = metal::is_null_texture(statistic) ? float4(0.0F) : statistic.read(uint2(0U));
    return sample.a > 0.0F && present(sample) ? sample : float4(0.0F);
}

inline auto Tone_curve::white_of(const shading_texture_table statistic, const float value) -> float {
    const float measured = observed_statistic(statistic).r;
    const float white = measured > 0.0F ? measured : value;
    return white > 0.0F ? white : 1.0F;
}

// --- [DISPLAY]

inline auto eetf_applied(const float3 color, const imaging_eetf parameters) -> float3 {
    const bool mirrored = parameters.black <= 0.0F;
    const float fitted = metal::min(parameters.peak, parameters.source);
    const Perceptual_quantizer absolute;
    const Perceptual_quantizer signal{parameters.white};
    const float black = absolute.encoded(float3(0.0F)).x;
    const float3 levels = absolute.encoded(float3(parameters.source, fitted, parameters.black * fitted)) - black;
    const float ceiling = levels.x;
    const float peak = metal::saturate(safe_div(levels.y, ceiling));
    const float floor = metal::clamp(safe_div(levels.z, ceiling), 0.0F, peak);
    const float start = (1.0F + parameters.knee_offset) * peak - parameters.knee_offset;
    const float power = floor > 0.25F ? 1.0F / floor : 4.0F;
    const float gain = 1.0F / (1.0F + safe_div(floor, peak) * metal::powr(1.0F - peak, power));
    const float3 code = metal::saturate(safe_div(signal.encoded(mirrored ? metal::abs(color) : color) - black, float3(ceiling)));
    const float3 t = linearstep(float3(start), float3(1.0F), code);
    const float3 rolled = metal::mix(float3(start), float3(peak), metal::smoothstep(0.0F, 1.0F, t)) + (1.0F - start) * t * (1.0F - t) * (1.0F - t);
    const float3 knee = metal::select(code, rolled, code > start);
    const float3 toe = metal::fast::powr(metal::max(1.0F - knee, 0.0F), power);
    const float3 adjusted = metal::clamp(gain * (knee + floor * toe - floor) + floor, floor, peak);
    const float3 shown = signal.decoded(metal::fma(adjusted, float3(ceiling), float3(black)));
    return mirrored ? metal::copysign(shown, color) : shown;
}

inline auto photoreceptor_applied(const float3 color, const imaging_photoreceptor parameters) -> float3 {
    const auto measured = [&] {
        const float4 high = observed_statistic(parameters.log_maximum);
        const float4 low = observed_statistic(parameters.log_minimum);
        const float4 mean = observed_statistic(parameters.log_mean);
        return high.a > 0.0F && low.a > 0.0F && mean.a > 0.0F && high.x > low.x ? metal::fma(0.7F, metal::powr(metal::saturate((high.x - mean.x) / (high.x - low.x)), 1.4F), 0.3F) : 1.0F;
    };
    const float3 weights = float3(parameters.luminance);
    const float power = parameters.has_contrast != 0U ? parameters.contrast : measured();
    const float4 mean = parameters.light == 1.0F ? float4(0.0F) : observed_statistic(parameters.mean_color);
    const float3 light = mean.a > 0.0F ? metal::fma(float3(parameters.light), color, (1.0F - parameters.light) * mean.rgb) : color;
    const float3 adapted = metal::max(metal::fma(float3(parameters.chromatic), light, (1.0F - parameters.chromatic) * metal::dot(weights, light)), 0.0F);
    const float3 magnitude = metal::abs(color);
    const float3 log_response = power == 0.0F ? float3(0.0F) : power * (metal::log(adapted) - parameters.intensity);
    const float3 difference = log_response - metal::log(magnitude);
    const float3 ratio = metal::exp(-metal::abs(difference));
    const float3 compressed = metal::select(float3(1.0F), ratio, difference > 0.0F) / (1.0F + ratio);
    return metal::copysign(metal::select(compressed, float3(0.0F), magnitude == 0.0F), color);
}

// --- [EYE]

inline auto night_sight_applied(const float3 color, const imaging_night_sight sight) -> float3 {
    const metal::float3x3 basis = transform(sight.working.to_xyz);
    const float3 light = metal::max(basis * color, 0.0F);
    const auto scotopic = [](const float3 xyz) { return xyz.y * (1.33F * (1.0F + (xyz.y + xyz.z) / metal::max(xyz.x, FLT_MIN)) - 1.68F); };
    const float rods = scotopic(light) / scotopic(basis * float3(1.0F));
    const float level = metal::log2(metal::max(light.y * sight.candela, FLT_MIN));
    const float dark = 1.0F - metal::smoothstep(metal::log2(sight.rods_alone), metal::log2(sight.cones_alone), level);
    const float3 seen = transform(sight.working.from_xyz) * (float3(shading_tristimulus(sight.cast)) * rods);
    return metal::mix(color, seen, sight.share * dark);
}

#endif
