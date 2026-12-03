#pragma once

#include <Fields.h>
#include <Hash.h>
#include <Projections.h>
#include <ShaderTypes.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum ChannelSourceCode {
    ChannelSourceCodeInputRed,
    ChannelSourceCodeInputGreen,
    ChannelSourceCodeInputBlue,
    ChannelSourceCodeInputAlpha,
    ChannelSourceCodeSourceRed,
    ChannelSourceCodeSourceGreen,
    ChannelSourceCodeSourceBlue,
    ChannelSourceCodeSourceAlpha,
} ChannelSourceCode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct PullParameters {
    TableTexture Color;
    float Alpha;
} PullParameters;

typedef struct PullIlluminationParameters {
    PullParameters Pull;
    ProjectionParameters Lens;
} PullIlluminationParameters;

typedef struct PullCoverageParameters {
    PullParameters Pull;
    FieldProgramParameters Program;
    float Band;
} PullCoverageParameters;

typedef struct MatteParameters {
    TableTexture Table;
} MatteParameters;

typedef struct WorldPositionParameters {
    CameraParameters Camera;
    packed_float4x4 Axes;
} WorldPositionParameters;

typedef struct PhotonNoiseParameters {
    float Shot;
    float Read;
    packed_float4 Mix;
    packed_float3 Luminance;
    SeedParameters Seed;
} PhotonNoiseParameters;

typedef struct GrainParameters {
    TableTexture Draws;
    packed_float4 Mix;
    float Bias;
    packed_float3 Luminance;
    float Shadows;
    float Midtones;
    float Highlights;
    float Edge;
    float Span;
    float Width;
    float Exposure;
} GrainParameters;

typedef struct SharpenParameters {
    TableTexture Laplacian;
    TableTexture Rise;
    float Amount;
    float Scale;
} SharpenParameters;

typedef struct BrightPassParameters {
    float Threshold;
    float Knee;
} BrightPassParameters;

typedef struct ChannelsParameters {
    TableTexture Source;
    ChannelSourceCode Red;
    ChannelSourceCode Green;
    ChannelSourceCode Blue;
    ChannelSourceCode Alpha;
} ChannelsParameters;

typedef struct EdgeSourceLumaParameters {
    packed_float3 Luminance;
} EdgeSourceLumaParameters;

typedef struct BokehDepthParameters {
    ProjectionParameters Lens;
    float FocalLength;
    float FocusDistance;
    float FNumber;
    float Cap;
} BokehDepthParameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
// --- [PULL]

inline auto pull_applied(const float4 color, const device PullParameters& pull, const float weight) -> float4 {
    return float4(metal::mix(color.rgb, pull.Color.read(uint2(0)).rgb * color.a, float3(pull.Alpha * (1.0F - weight))), color.a);
}

inline auto pull_illumination_applied(const float4 color, const uint2 position, const device PullIlluminationParameters& parameters) -> float4 {
    const Optional<float> lit = illumination(parameters.Lens, float2(position) + 0.5F);
    return pull_applied(color, parameters.Pull, lit.HasValue ? lit.Value : 1.0F);
}

inline auto pull_coverage_applied(const float4 color, const uint2 position, const device PullCoverageParameters& parameters) -> float4 {
    return pull_applied(color, parameters.Pull, field_coverage(field_sample(records_after(parameters), parameters.Program, float2(position) + 0.5F).Distance, parameters.Band));
}

// --- [SAVES]

inline auto matte_applied(const float id, const device MatteParameters& parameters) -> float4 {
    const uint width = parameters.Table.get_width();
    const bool listed = id >= 0.0F && id < float(width * parameters.Table.get_height()) && id == metal::floor(id);
    const uint index = listed ? uint(id) : 0U;
    return listed ? parameters.Table.read(uint2(index % width, index / width)) : float4(0.0F);
}

inline auto world_position_applied(const float depth, const uint2 position, const device WorldPositionParameters& parameters) -> float4 {
    return float4((transform(parameters.Axes) * float4(world_point(parameters.Camera, float2(position) + 0.5F, depth), 1.0F)).xyz, 1.0F);
}

// --- [NOISE]

inline auto photon_noise_applied(const float3 color, const uint2 position, const device PhotonNoiseParameters& parameters) -> float3 {
    const float4 draws = float4(parameters.Mix) * normal_draws(int4(int2(position), 0, 0), seeded(parameters.Seed));
    const float shared = draws.w * metal::sqrt(parameters.Shot * metal::max(metal::dot(float3(parameters.Luminance), color), 0.0F) + parameters.Read);
    return color + draws.xyz * metal::sqrt(parameters.Shot * metal::max(color, float3(0.0F)) + parameters.Read) + shared;
}

inline auto grain_weight(const device GrainParameters& parameters, const float luma) -> float {
    const float scale = parameters.Width > 0.0F ? parameters.Width : metal::max(parameters.Edge, parameters.Span);
    const float stops = metal::log2(metal::max(luma, 0.0F)) + parameters.Exposure;
    const float dark = parameters.Edge == 0.0F ? (luma > 0.0F ? 0.0F : 1.0F) : 1.0F - metal::smoothstep(0.0F, 1.0F, metal::exp2(stops - metal::log2(parameters.Edge)));
    const float distance = scale == 0.0F ? luma : metal::exp2(stops - metal::log2(scale)) - parameters.Edge / scale - parameters.Span / scale;
    const float bright = parameters.Width == 0.0F ? (distance > 0.0F ? 1.0F : 0.0F) : metal::smoothstep(0.0F, 1.0F, distance);
    return parameters.Shadows * dark + parameters.Midtones * (1.0F - dark - bright) + parameters.Highlights * bright;
}

inline auto grain_gain(const float3 color, const uint2 position, const device GrainParameters& parameters) -> float3 {
    const float4 exponents = float4(parameters.Mix) * parameters.Draws.read(position);
    return metal::mix(float3(1.0F), metal::exp(exponents.xyz + (exponents.w - parameters.Bias)), float3(grain_weight(parameters, metal::dot(float3(parameters.Luminance), color))));
}

// --- [DETAIL]

inline auto sharpen_applied(const float4 color, const uint2 position, const device SharpenParameters& parameters) -> float4 {
    const float2 rise = parameters.Rise.read(position).xy;
    const float3 delta = parameters.Laplacian.read(position).rgb;
    return color.a > 0.0F ? float4(color.rgb - delta * metal::max(1.0F - parameters.Scale * metal::max(rise.x, rise.y), 0.0F) * parameters.Amount / 6.0F, color.a) : color;
}

inline auto bright_pass_applied(const float3 light, const device BrightPassParameters& parameters) -> float4 {
    const float soft = metal::min(parameters.Knee, parameters.Threshold);
    const float peak = metal::max3(light.r, light.g, light.b);
    const float rise = metal::max(soft - metal::abs(peak - parameters.Threshold), 0.0F);
    return peak > 0.0F ? float4(light * ((metal::max(peak, parameters.Threshold) - parameters.Threshold + (soft > 0.0F ? rise * rise / (4.0F * soft) : 0.0F)) / peak), 0.0F) : float4(0.0F);
}

// --- [CHANNELS]

inline auto channel_of(const ChannelSourceCode code, const float4 input, const float4 source) -> float {
    switch (code) {
    case ChannelSourceCodeInputRed:
        return input.r;
    case ChannelSourceCodeInputGreen:
        return input.g;
    case ChannelSourceCodeInputBlue:
        return input.b;
    case ChannelSourceCodeInputAlpha:
        return input.a;
    case ChannelSourceCodeSourceRed:
        return source.r;
    case ChannelSourceCodeSourceGreen:
        return source.g;
    case ChannelSourceCodeSourceBlue:
        return source.b;
    case ChannelSourceCodeSourceAlpha:
        return source.a;
    }
}

inline auto channels_applied(const float4 color, const uint2 position, const device ChannelsParameters& parameters) -> float4 {
    const float4 source = parameters.Source.read(position);
    return float4(channel_of(parameters.Red, color, source), channel_of(parameters.Green, color, source), channel_of(parameters.Blue, color, source), channel_of(parameters.Alpha, color, source));
}

// --- [EDGE_SOURCES]

inline auto hsv_value(const float3 color) -> float { return metal::max3(color.r, color.g, color.b); }

inline auto hsv_saturation(const float3 color) -> float {
    const float value = hsv_value(color);
    return (value - metal::min3(color.r, color.g, color.b)) / (metal::abs(value) + FLT_EPSILON);
}

inline auto hsv_hue(const float3 color) -> float {
    const float value = hsv_value(color);
    const float scale = 60.0F / (value - metal::min3(color.r, color.g, color.b) + FLT_EPSILON);
    const float hue = value == color.r ? (color.g - color.b) * scale : value == color.g ? (color.b - color.r) * scale + 120.0F : (color.r - color.g) * scale + 240.0F;
    return hue < 0.0F ? hue + 360.0F : hue;
}

inline auto edge_source_hue_applied(const float4 color) -> float4 {
    const float hue = hsv_hue(color.rgb);
    return float4(metal::cospi(hue / 180.0F) / (2.0F * M_PI_F), metal::sinpi(hue / 180.0F) / (2.0F * M_PI_F), 0.0F, color.a);
}

// --- [BOKEH]

inline auto bokeh_depth_applied(const float depth, const device BokehDepthParameters& parameters) -> float4 {
    const float scale = parameters.FocalLength * float(metal::min(parameters.Lens.Width, parameters.Lens.Height))
                        / (2.0F * parameters.FNumber * (parameters.FocusDistance - parameters.FocalLength) * metal::min(parameters.Lens.Size.x, parameters.Lens.Size.y));
    return float4(float3(metal::clamp(scale * (1.0F - parameters.FocusDistance / depth), -parameters.Cap, parameters.Cap)), 1.0F);
}
#endif
