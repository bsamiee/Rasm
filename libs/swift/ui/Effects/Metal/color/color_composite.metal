#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/color.h"
#include "graphics/imaging/color/gamuts.h"
#include "graphics/imaging/color/luts.h"
#include "graphics/imaging/color/tone.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Transfer : uint {
    source,
    linear,
};

enum class Tone_curve : uint {
    aces,
    pbr_neutral,
    reinhard,
    filmic,
    bt2390,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto display_curve(const float3 rgb, const bool decode) -> float3 {
    return exponent_applied(rgb, {.mon_curve = 1U, .mirror = 1U, .pass_thru = 0U, .forward = uint(decode), .power = packed_float3(2.4F), .offset = packed_float3(0.055F)});
}

template <Transfer Coding, typename Grade>
static inline auto graded(const Site at, const Grade grade) -> half4 {
    const bool encoded = Coding == Transfer::source && transferred(at.encoding);
    return map_straight(at.color, [&](const half3 rgb) {
        const float3 light = grade(encoded ? display_curve(float3(rgb), true) : float3(rgb));
        return encoded ? display_curve(light, false) : light;
    });
}

template <Tone_curve Curve>
static inline auto toned(const float3 light) -> float3 {
    constexpr Tone_curve_parameters channelwise = {.preserve_hue = 0.0F};
    constexpr float white_nits = 203.0F;
    switch (Curve) {
    case Tone_curve::aces:
        return aces_fitted_applied(metal::max(light, 0.0F));
    case Tone_curve::pbr_neutral:
        return pbr_neutral_applied(metal::max(light, 0.0F));
    case Tone_curve::reinhard:
        return tone_curve_reinhard_applied(light, channelwise);
    case Tone_curve::filmic:
        return tone_curve_hable_applied(metal::max(light, 0.0F), {.statistic = {}, .tone_curve = channelwise, .white = 11.2F, .a = 0.15F, .b = 0.5F, .c = 0.1F, .d = 0.2F, .e = 0.02F, .f = 0.3F});
    case Tone_curve::bt2390:
        return eetf_applied(light, {.source = 1000.0F, .peak = white_nits, .black = 0.0F, .knee_offset = 0.5F, .signal = {.white = white_nits, .peak = white_nits}});
    }
}

// --- [GRADES]

struct Gamut_grade {
    shader_gamut_grade record;

    auto operator()(const Site at) const -> half4 {
        return map_straight(at.color, [&](const half3 rgb) {
            const float3 input = float3(rgb);
            const float3 gained = metal::copysign(metal::powr(metal::abs(input), record.gamma), input) * record.gain.rgb;
            const float peak = metal::max(metal::max3(gained.r, gained.g, gained.b), 1.0F);
            const float threshold = 1.0F - 0.35F * record.compression;
            const float3 mapped = record.compression > 0.0F
                                      ? gamut_compression_applied(gained, {.threshold = packed_float3(threshold), .scale = packed_float3(1.0F - threshold), .power = 2.0F, .inverted = 0U})
                                      : gained;
            return mapped * ((1.0F + (peak - 1.0F) / (1.0F + record.compression * (peak - 1.0F))) / peak);
        });
    }
};

struct Primary_grade {
    shader_primary_grade record;

    auto operator()(const Site at) const -> half4 {
        return map_straight(at.color, [&](const half3 rgb) {
            return cdl_applied(float3(rgb),
                {.forward = 1U,
                    .clamps = 0U,
                    .slope = packed_float3(record.slope.rgb),
                    .offset = packed_float3(record.offset.rgb),
                    .power = packed_float3(record.power.rgb),
                    .saturation = record.saturation,
                    .luma = packed_float3(rec709_luma_weights)});
        });
    }
};

template <Transfer Coding>
struct Color_mixer {
    shader_color_mixer record;

    auto operator()(const Site at) const -> half4 {
        return graded<Coding>(at, [&](const float3 linear) {
            const float3 lab = rgb_to_oklab(linear);
            const float3 cylindrical = polar_lab(lab, record.hue * math_tau);
            const float weight = (1.0F - metal::smoothstep(0.0F, M_PI_2_F, metal::abs(cylindrical.z))) * metal::smoothstep(0.005F, 0.2F, cylindrical.y);
            const float3 adjusted = lab * float3(1.0F + record.luminance * weight, float2(1.0F + record.saturation * weight));
            const float4 tint = at.straight(0U);
            const float3 selected = Coding == Transfer::source && transferred(at.encoding) ? display_curve(tint.rgb, true) : tint.rgb;
            return oklab_to_rgb(metal::mix(adjusted, rgb_to_oklab(selected), record.tint * weight * tint.a));
        });
    }
};

struct Tone_shape {
    shader_tone_shape record;

    auto operator()(const Site at) const -> half4 {
        return map_straight(at.color, [&](const half3 rgb) {
            const float3 level = metal::saturate(float3(rgb));
            const float3 lifted = metal::saturate(level + record.lift * (1.0F - level) * (1.0F - level));
            const float3 curved = metal::saturate(metal::powr(lifted, record.gamma) * record.gain);
            return metal::mix(curved, set_lum(float3(rgb), lum(curved)), record.hue_kept);
        });
    }
};

template <Tone_curve Curve, Transfer Coding>
struct Tone_map {
    shader_tone_map record;

    auto operator()(const Site at) const -> half4 {
        return graded<Coding>(at, [&](const float3 light) { return metal::mix(light * record.exposure, toned<Curve>(light * record.exposure), record.amount); });
    }
};

struct Clarity {
    shader_clarity record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 center = at.center();
        const auto clarified = [&](const auto... axis) {
            const float strength = record.amount * (1.0F - metal::abs(2.0F * float(straight_luma(center)) - 1.0F));
            const float3 surround = (... + (float3(at.tap(record.radius * axis).rgb) + float3(at.tap(-record.radius * axis).rgb))) / float(2U * sizeof...(axis));
            return clamp_premultiplied(half4(half3(metal::mix(surround, float3(center.rgb), 1.0F + strength)), center.a));
        };
        return center.a > 0.0H ? clarified(float2(1.0F, 0.0F), float2(0.0F, 1.0F), float2(M_SQRT1_2_F), float2(M_SQRT1_2_F, -M_SQRT1_2_F)) : center;
    }
};

// --- [COMPOSITES]

template <Blending_mode_code Mode>
struct Color_blend {
    shader_color_blend record;

    auto operator()(const Site at) const -> half4 {
        const half4 source = at.colors[0];
        const auto dissolved = [&] { return cell_draws(at.position, record.seed).x < float(source.a) ? half4(unpremultiply(source).rgb, 1.0H) : half4(0.0H); };
        return blend_premultiplied(at.color, Mode == blending_mode_code_dissolve ? dissolved() : source, Mode);
    }
};

struct Thermal {
    shader_thermal record;

    auto operator()(const Site at) const -> half4 {
        return map_straight(at.color, [&](const half3 rgb) {
            constexpr metal::float4x3 palette = metal::float4x3(float3(0.05F, 0.08F, 0.35F), float3(0.10F, 0.55F, 0.78F), float3(0.95F, 0.62F, 0.12F), float3(1.00F, 0.96F, 0.85F));
            const float3 reach = metal::saturate((float(rec709_luma(rgb)) - float3(0.0F, 0.33F, 0.66F)) / float3(0.33F, 0.33F, 0.34F));
            return metal::mix(float3(rgb), palette * (float4(1.0F, reach) - float4(reach, 0.0F)), record.amount);
        });
    }
};

struct Chroma_key {
    shader_chroma_key record;

    auto operator()(const Site at) const -> half4 {
        return at.color * half(metal::smoothstep(record.tolerance, record.tolerance + record.softness, metal::distance(float3(unpremultiply(at.color).rgb), at.straight(0U).rgb)));
    }
};

struct Vignette {
    shader_vignette record;

    auto operator()(const Site at) const -> half4 {
        const float falloff = relative_illumination(1.0F, 2.2F * metal::length_squared((at.uv() - 0.5F) * float2(1.0F, record.roundness)));
        return half4(at.color.rgb * half(metal::mix(1.0F, falloff, record.strength)), at.color.a);
    }
};

struct Threshold_matte {
    shader_matte record;

    auto operator()(const Site at) const -> half4 {
        const half coverage = half(metal::smoothstep(record.threshold - record.softness, record.threshold + record.softness, float(straight_luma(at.color))));
        return metal::mix(clamp_premultiplied(at.colors[1]), clamp_premultiplied(at.colors[0]), coverage) * at.color.a;
    }
};

struct Contour_matte {
    shader_matte record;

    auto operator()(const Site at) const -> half4 {
        const float edge = 2.0F * metal::length(float2(float(rec709_luma(at.slope[0].rgb)), float(rec709_luma(at.slope[1].rgb))));
        return clamp_premultiplied(at.colors[0]) * half(metal::smoothstep(record.threshold - record.softness, record.threshold + record.softness, edge));
    }
};

struct Unchanged {
    uint record;

    auto operator()(const Site at) const -> half4 { return at.color; }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

template [[host_name("unchanged")]] [[stitchable]] decltype(color_effect<Unchanged>) color_effect<Unchanged>;
template [[host_name("gamut_grade")]] [[stitchable]] decltype(color_effect<Gamut_grade>) color_effect<Gamut_grade>;
template [[host_name("primary_grade")]] [[stitchable]] decltype(color_effect<Primary_grade>) color_effect<Primary_grade>;
template [[host_name("color_mixer")]] [[stitchable]] decltype(color_effect<Color_mixer<Transfer::source>>) color_effect<Color_mixer<Transfer::source>>;
template [[host_name("linear_color_mixer")]] [[stitchable]] decltype(color_effect<Color_mixer<Transfer::linear>>) color_effect<Color_mixer<Transfer::linear>>;
template [[host_name("tone_shape")]] [[stitchable]] decltype(color_effect<Tone_shape>) color_effect<Tone_shape>;
template [[host_name("tone_aces")]] [[stitchable]] decltype(color_effect<Tone_map<Tone_curve::aces, Transfer::source>>) color_effect<Tone_map<Tone_curve::aces, Transfer::source>>;
template [[host_name("tone_pbr_neutral")]] [[stitchable]] decltype(color_effect<Tone_map<Tone_curve::pbr_neutral, Transfer::source>>) color_effect<Tone_map<Tone_curve::pbr_neutral, Transfer::source>>;
template [[host_name("tone_reinhard")]] [[stitchable]] decltype(color_effect<Tone_map<Tone_curve::reinhard, Transfer::source>>) color_effect<Tone_map<Tone_curve::reinhard, Transfer::source>>;
template [[host_name("tone_filmic")]] [[stitchable]] decltype(color_effect<Tone_map<Tone_curve::filmic, Transfer::source>>) color_effect<Tone_map<Tone_curve::filmic, Transfer::source>>;
template [[host_name("tone_bt2390")]] [[stitchable]] decltype(color_effect<Tone_map<Tone_curve::bt2390, Transfer::source>>) color_effect<Tone_map<Tone_curve::bt2390, Transfer::source>>;
template [[host_name("linear_tone_aces")]] [[stitchable]] decltype(color_effect<Tone_map<Tone_curve::aces, Transfer::linear>>) color_effect<Tone_map<Tone_curve::aces, Transfer::linear>>;
template [[host_name(
    "linear_tone_pbr_neutral")]] [[stitchable]] decltype(color_effect<Tone_map<Tone_curve::pbr_neutral, Transfer::linear>>) color_effect<Tone_map<Tone_curve::pbr_neutral, Transfer::linear>>;
template [[host_name("linear_tone_reinhard")]] [[stitchable]] decltype(color_effect<Tone_map<Tone_curve::reinhard, Transfer::linear>>) color_effect<Tone_map<Tone_curve::reinhard, Transfer::linear>>;
template [[host_name("linear_tone_filmic")]] [[stitchable]] decltype(color_effect<Tone_map<Tone_curve::filmic, Transfer::linear>>) color_effect<Tone_map<Tone_curve::filmic, Transfer::linear>>;
template [[host_name("linear_tone_bt2390")]] [[stitchable]] decltype(color_effect<Tone_map<Tone_curve::bt2390, Transfer::linear>>) color_effect<Tone_map<Tone_curve::bt2390, Transfer::linear>>;
template [[host_name("clarity")]] [[stitchable]] decltype(layer_effect<Clarity>) layer_effect<Clarity>;
template [[host_name("blend_0")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_normal>>) color_effect<Color_blend<blending_mode_code_normal>>;
template [[host_name("blend_1")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_multiply>>) color_effect<Color_blend<blending_mode_code_multiply>>;
template [[host_name("blend_2")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_screen>>) color_effect<Color_blend<blending_mode_code_screen>>;
template [[host_name("blend_3")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_overlay>>) color_effect<Color_blend<blending_mode_code_overlay>>;
template [[host_name("blend_4")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_darken>>) color_effect<Color_blend<blending_mode_code_darken>>;
template [[host_name("blend_5")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_lighten>>) color_effect<Color_blend<blending_mode_code_lighten>>;
template [[host_name("blend_6")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_color_dodge>>) color_effect<Color_blend<blending_mode_code_color_dodge>>;
template [[host_name("blend_7")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_color_burn>>) color_effect<Color_blend<blending_mode_code_color_burn>>;
template [[host_name("blend_8")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_hard_light>>) color_effect<Color_blend<blending_mode_code_hard_light>>;
template [[host_name("blend_9")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_soft_light>>) color_effect<Color_blend<blending_mode_code_soft_light>>;
template [[host_name("blend_10")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_difference>>) color_effect<Color_blend<blending_mode_code_difference>>;
template [[host_name("blend_11")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_exclusion>>) color_effect<Color_blend<blending_mode_code_exclusion>>;
template [[host_name("blend_12")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_hue>>) color_effect<Color_blend<blending_mode_code_hue>>;
template [[host_name("blend_13")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_saturation>>) color_effect<Color_blend<blending_mode_code_saturation>>;
template [[host_name("blend_14")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_color>>) color_effect<Color_blend<blending_mode_code_color>>;
template [[host_name("blend_15")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_luminosity>>) color_effect<Color_blend<blending_mode_code_luminosity>>;
template [[host_name("blend_16")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_add>>) color_effect<Color_blend<blending_mode_code_add>>;
template [[host_name("blend_17")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_subtract>>) color_effect<Color_blend<blending_mode_code_subtract>>;
template [[host_name("blend_18")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_divide>>) color_effect<Color_blend<blending_mode_code_divide>>;
template [[host_name("blend_19")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_linear_light>>) color_effect<Color_blend<blending_mode_code_linear_light>>;
template [[host_name("blend_20")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_dissolve>>) color_effect<Color_blend<blending_mode_code_dissolve>>;
template [[host_name("blend_21")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_linear_burn>>) color_effect<Color_blend<blending_mode_code_linear_burn>>;
template [[host_name("blend_22")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_darker_color>>) color_effect<Color_blend<blending_mode_code_darker_color>>;
template [[host_name("blend_23")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_lighter_color>>) color_effect<Color_blend<blending_mode_code_lighter_color>>;
template [[host_name("blend_24")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_vivid_light>>) color_effect<Color_blend<blending_mode_code_vivid_light>>;
template [[host_name("blend_25")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_pin_light>>) color_effect<Color_blend<blending_mode_code_pin_light>>;
template [[host_name("blend_26")]] [[stitchable]] decltype(color_effect<Color_blend<blending_mode_code_hard_mix>>) color_effect<Color_blend<blending_mode_code_hard_mix>>;
template [[host_name("thermal")]] [[stitchable]] decltype(color_effect<Thermal>) color_effect<Thermal>;
template [[host_name("chroma_key")]] [[stitchable]] decltype(color_effect<Chroma_key>) color_effect<Chroma_key>;
template [[host_name("vignette")]] [[stitchable]] decltype(color_effect<Vignette>) color_effect<Vignette>;
template [[host_name("threshold_matte")]] [[stitchable]] decltype(color_effect<Threshold_matte>) color_effect<Threshold_matte>;
template [[host_name("contour_matte")]] [[stitchable]] decltype(color_effect<Contour_matte>) color_effect<Contour_matte>;

// --- [TEXTURES]

template [[host_name("image_unchanged")]] [[kernel]] decltype(image_effect<Unchanged>) image_effect<Unchanged>;
template [[host_name("image_gamut_grade")]] [[kernel]] decltype(image_effect<Gamut_grade>) image_effect<Gamut_grade>;
template [[host_name("image_primary_grade")]] [[kernel]] decltype(image_effect<Primary_grade>) image_effect<Primary_grade>;
template [[host_name("image_color_mixer")]] [[kernel]] decltype(image_effect<Color_mixer<Transfer::source>>) image_effect<Color_mixer<Transfer::source>>;
template [[host_name("image_linear_color_mixer")]] [[kernel]] decltype(image_effect<Color_mixer<Transfer::linear>>) image_effect<Color_mixer<Transfer::linear>>;
template [[host_name("image_tone_shape")]] [[kernel]] decltype(image_effect<Tone_shape>) image_effect<Tone_shape>;
template [[host_name("image_tone_aces")]] [[kernel]] decltype(image_effect<Tone_map<Tone_curve::aces, Transfer::source>>) image_effect<Tone_map<Tone_curve::aces, Transfer::source>>;
template
    [[host_name("image_tone_pbr_neutral")]] [[kernel]] decltype(image_effect<Tone_map<Tone_curve::pbr_neutral, Transfer::source>>) image_effect<Tone_map<Tone_curve::pbr_neutral, Transfer::source>>;
template [[host_name("image_tone_reinhard")]] [[kernel]] decltype(image_effect<Tone_map<Tone_curve::reinhard, Transfer::source>>) image_effect<Tone_map<Tone_curve::reinhard, Transfer::source>>;
template [[host_name("image_tone_filmic")]] [[kernel]] decltype(image_effect<Tone_map<Tone_curve::filmic, Transfer::source>>) image_effect<Tone_map<Tone_curve::filmic, Transfer::source>>;
template [[host_name("image_tone_bt2390")]] [[kernel]] decltype(image_effect<Tone_map<Tone_curve::bt2390, Transfer::source>>) image_effect<Tone_map<Tone_curve::bt2390, Transfer::source>>;
template [[host_name("image_linear_tone_aces")]] [[kernel]] decltype(image_effect<Tone_map<Tone_curve::aces, Transfer::linear>>) image_effect<Tone_map<Tone_curve::aces, Transfer::linear>>;
template [[host_name(
    "image_linear_tone_pbr_neutral")]] [[kernel]] decltype(image_effect<Tone_map<Tone_curve::pbr_neutral, Transfer::linear>>) image_effect<Tone_map<Tone_curve::pbr_neutral, Transfer::linear>>;
template [[host_name("image_linear_tone_reinhard")]] [[kernel]] decltype(image_effect<Tone_map<Tone_curve::reinhard, Transfer::linear>>) image_effect<Tone_map<Tone_curve::reinhard, Transfer::linear>>;
template [[host_name("image_linear_tone_filmic")]] [[kernel]] decltype(image_effect<Tone_map<Tone_curve::filmic, Transfer::linear>>) image_effect<Tone_map<Tone_curve::filmic, Transfer::linear>>;
template [[host_name("image_linear_tone_bt2390")]] [[kernel]] decltype(image_effect<Tone_map<Tone_curve::bt2390, Transfer::linear>>) image_effect<Tone_map<Tone_curve::bt2390, Transfer::linear>>;
template [[host_name("image_clarity")]] [[kernel]] decltype(image_effect<Clarity>) image_effect<Clarity>;
template [[host_name("image_blend_0")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_normal>>) image_effect<Color_blend<blending_mode_code_normal>>;
template [[host_name("image_blend_1")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_multiply>>) image_effect<Color_blend<blending_mode_code_multiply>>;
template [[host_name("image_blend_2")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_screen>>) image_effect<Color_blend<blending_mode_code_screen>>;
template [[host_name("image_blend_3")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_overlay>>) image_effect<Color_blend<blending_mode_code_overlay>>;
template [[host_name("image_blend_4")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_darken>>) image_effect<Color_blend<blending_mode_code_darken>>;
template [[host_name("image_blend_5")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_lighten>>) image_effect<Color_blend<blending_mode_code_lighten>>;
template [[host_name("image_blend_6")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_color_dodge>>) image_effect<Color_blend<blending_mode_code_color_dodge>>;
template [[host_name("image_blend_7")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_color_burn>>) image_effect<Color_blend<blending_mode_code_color_burn>>;
template [[host_name("image_blend_8")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_hard_light>>) image_effect<Color_blend<blending_mode_code_hard_light>>;
template [[host_name("image_blend_9")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_soft_light>>) image_effect<Color_blend<blending_mode_code_soft_light>>;
template [[host_name("image_blend_10")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_difference>>) image_effect<Color_blend<blending_mode_code_difference>>;
template [[host_name("image_blend_11")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_exclusion>>) image_effect<Color_blend<blending_mode_code_exclusion>>;
template [[host_name("image_blend_12")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_hue>>) image_effect<Color_blend<blending_mode_code_hue>>;
template [[host_name("image_blend_13")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_saturation>>) image_effect<Color_blend<blending_mode_code_saturation>>;
template [[host_name("image_blend_14")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_color>>) image_effect<Color_blend<blending_mode_code_color>>;
template [[host_name("image_blend_15")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_luminosity>>) image_effect<Color_blend<blending_mode_code_luminosity>>;
template [[host_name("image_blend_16")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_add>>) image_effect<Color_blend<blending_mode_code_add>>;
template [[host_name("image_blend_17")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_subtract>>) image_effect<Color_blend<blending_mode_code_subtract>>;
template [[host_name("image_blend_18")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_divide>>) image_effect<Color_blend<blending_mode_code_divide>>;
template [[host_name("image_blend_19")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_linear_light>>) image_effect<Color_blend<blending_mode_code_linear_light>>;
template [[host_name("image_blend_20")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_dissolve>>) image_effect<Color_blend<blending_mode_code_dissolve>>;
template [[host_name("image_blend_21")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_linear_burn>>) image_effect<Color_blend<blending_mode_code_linear_burn>>;
template [[host_name("image_blend_22")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_darker_color>>) image_effect<Color_blend<blending_mode_code_darker_color>>;
template [[host_name("image_blend_23")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_lighter_color>>) image_effect<Color_blend<blending_mode_code_lighter_color>>;
template [[host_name("image_blend_24")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_vivid_light>>) image_effect<Color_blend<blending_mode_code_vivid_light>>;
template [[host_name("image_blend_25")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_pin_light>>) image_effect<Color_blend<blending_mode_code_pin_light>>;
template [[host_name("image_blend_26")]] [[kernel]] decltype(image_effect<Color_blend<blending_mode_code_hard_mix>>) image_effect<Color_blend<blending_mode_code_hard_mix>>;
template [[host_name("image_thermal")]] [[kernel]] decltype(image_effect<Thermal>) image_effect<Thermal>;
template [[host_name("image_chroma_key")]] [[kernel]] decltype(image_effect<Chroma_key>) image_effect<Chroma_key>;
template [[host_name("image_vignette")]] [[kernel]] decltype(image_effect<Vignette>) image_effect<Vignette>;
template [[host_name("image_threshold_matte")]] [[kernel]] decltype(image_effect<Threshold_matte>) image_effect<Threshold_matte>;
template [[host_name("image_contour_matte")]] [[kernel]] decltype(image_effect<Contour_matte>) image_effect<Contour_matte>;
