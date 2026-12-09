#include "metal/shaders/finish/television.h"
#include "metal/shaders/render/positional.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [PULL]

auto pulled(const float4 color, const device PullParameters& pull, const float coverage) -> float4 {
    const float amount = pull.Alpha * (1.0F - coverage);
    if (amount == 0.0F) {
        return color;
    }
    const float3 tint = color.a == 0.0F ? float3(0.0F) : pull.Color.read(uint2(0)).rgb * color.a;
    return float4(amount == 1.0F ? tint : metal::mix(color.rgb, tint, float3(amount)), color.a);
}

// --- [NOISE]

auto grain_weight(const device GrainParameters& parameters, const float luma) -> float {
    const float scale = parameters.Width > 0.0F ? parameters.Width : metal::max(parameters.Edge, parameters.Span);
    const float stops = metal::log2(metal::max(luma, 0.0F)) + parameters.Exposure;
    const float dark = parameters.Edge == 0.0F ? (luma > 0.0F ? 0.0F : 1.0F) : 1.0F - metal::smoothstep(0.0F, 1.0F, metal::exp2(stops - metal::log2(parameters.Edge)));
    const float distance = scale == 0.0F ? luma : metal::exp2(stops - metal::log2(scale)) - parameters.Edge / scale - parameters.Span / scale;
    const float bright = parameters.Width == 0.0F ? (distance > 0.0F ? 1.0F : 0.0F) : metal::smoothstep(0.0F, 1.0F, distance);
    return parameters.Shadows * dark + parameters.Midtones * (1.0F - dark - bright) + parameters.Highlights * bright;
}

// --- [CHANNELS]

auto channel_of(const uint index, const float4 input, const float4 source) -> float {
    return index < uint(ChannelSourceCodeSourceRed) ? input[index] : source[index - uint(ChannelSourceCodeSourceRed)];
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [PULL]

[[stitchable]] auto pull_illumination(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const device PullIlluminationParameters& parameters = parameters_of<PullIlluminationParameters>(step);
    if (parameters.Pull.Alpha == 0.0F) {
        return color;
    }
    const Optional<float> lit = illumination(parameters.Lens, float2(position) + 0.5F);
    return lit.HasValue ? pulled(color, parameters.Pull, lit.Value) : color;
}

[[stitchable]] auto pull_coverage(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const device PullCoverageParameters& parameters = parameters_of<PullCoverageParameters>(step);
    if (parameters.Pull.Alpha == 0.0F) {
        return color;
    }
    const FieldSample field = field_sample(records_after(parameters), parameters.Program, float2(position) + 0.5F);
    return pulled(color, parameters.Pull, field_coverage(field.Distance, parameters.Band));
}

// --- [SAVES]

[[stitchable]] auto matte(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const device MatteParameters& parameters = parameters_of<MatteParameters>(step);
    const uint width = parameters.Table.get_width();
    const uint count = width * parameters.Table.get_height();
    const float id = color.r;
    if (!(id >= 0.0F && id <= float(count) && metal::fract(id) == 0.0F)) {
        return float4(0.0F);
    }
    const uint index = uint(id);
    return index < count ? parameters.Table.read(uint2(index % width, index / width)) : float4(0.0F);
}

[[stitchable]] auto world_position(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const device WorldPositionParameters& parameters = parameters_of<WorldPositionParameters>(step);
    const float3 point = world_point(parameters.Camera, float2(position) + 0.5F, color.r);
    return float4((transform(parameters.Axes) * float4(point, 1.0F)).xyz, 1.0F);
}

[[stitchable]] auto reciprocal(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(1.0F / color.r), 1.0F); }

// --- [NOISE]

[[stitchable]] auto photon_noise(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const device PhotonNoiseParameters& parameters = parameters_of<PhotonNoiseParameters>(step);
    const float4 straight = unassociated(color);
    const float4 draws = float4(parameters.Mix) * normal_draws(int4(int2(position), 0, 0), seeded(parameters.Seed));
    const float shared = draws.w * metal::sqrt(parameters.Shot * metal::max(metal::dot(float3(parameters.Luminance), straight.rgb), 0.0F) + parameters.Read);
    const float3 noisy = straight.rgb + draws.xyz * metal::sqrt(parameters.Shot * metal::max(straight.rgb, float3(0.0F)) + parameters.Read) + shared;
    return associated(float4(noisy, straight.a));
}

[[stitchable]] auto grain(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const device GrainParameters& parameters = parameters_of<GrainParameters>(step);
    const float weight = grain_weight(parameters, metal::dot(float3(parameters.Luminance), unassociated(color).rgb));
    if (weight == 0.0F) {
        return color;
    }
    const float4 exponents = float4(parameters.Mix) * parameters.Draws.read(position);
    const float3 gain = metal::mix(float3(1.0F), metal::exp(exponents.xyz + (exponents.w - parameters.Bias)), float3(weight));
    return float4(color.rgb * gain, color.a);
}

// --- [DETAIL]

[[stitchable]] auto sharpen(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const device SharpenParameters& parameters = parameters_of<SharpenParameters>(step);
    if (!(color.a > 0.0F) || parameters.Amount == 0.0F) {
        return color;
    }
    float strength = 1.0F;
    if (parameters.Scale != 0.0F) {
        const float2 rise = parameters.Rise.read(position).xy;
        strength = metal::max(1.0F - parameters.Scale * metal::max(rise.x, rise.y), 0.0F);
    }
    if (strength == 0.0F) {
        return color;
    }
    const float3 delta = parameters.Laplacian.read(position).rgb;
    return float4(color.rgb - delta * strength * parameters.Amount / 6.0F, color.a);
}

[[stitchable]] auto bright_pass(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const device BrightPassParameters& parameters = parameters_of<BrightPassParameters>(step);
    const float3 light = color.rgb;
    const float peak = metal::max3(light.r, light.g, light.b);
    if (!(peak > 0.0F)) {
        return float4(0.0F);
    }
    const float threshold = parameters.Threshold;
    if (metal::isinf(peak) && metal::isfinite(threshold)) {
        return float4(light, 0.0F);
    }
    const float soft = metal::min(parameters.Knee, threshold);
    const float rise = metal::max(soft - metal::abs(peak - threshold), 0.0F);
    const float kneeContribution = soft > 0.0F ? rise * (0.25F * (rise / soft)) : 0.0F;
    const float passed = metal::max(peak, threshold) - threshold + kneeContribution;
    return passed == 0.0F ? float4(0.0F) : float4(light * (passed / peak), 0.0F);
}

// --- [TELEVISION]

[[stitchable]] auto raster(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    return float4(color.rgb * raster_gain(parameters_of<RasterParameters>(step), position, extent.y), color.a);
}

[[stitchable]] auto snow(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    return snow_applied(color, position, extent, parameters_of<SnowParameters>(step));
}

[[stitchable]] auto cross_color(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    return cross_color_applied(color, position, extent, parameters_of<CrossColorParameters>(step));
}

// --- [CHANNELS]

[[stitchable]] auto channels(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const device ChannelsParameters& parameters = parameters_of<ChannelsParameters>(step);
    const uint4 indices = uint4(uint(parameters.Red), uint(parameters.Green), uint(parameters.Blue), uint(parameters.Alpha));
    const float4 source = metal::any(indices >= uint(ChannelSourceCodeSourceRed)) ? parameters.Source.read(position) : float4(0.0F);
    return float4(channel_of(indices.x, color, source), channel_of(indices.y, color, source), channel_of(indices.z, color, source), channel_of(indices.w, color, source));
}

[[stitchable]] auto opaque(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(color.rgb, 1.0F); }

// --- [EDGE_SOURCES]

[[stitchable]] auto edge_source_hue(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 {
    const float value = metal::max3(color.r, color.g, color.b);
    const float scale = 60.0F / (value - metal::min3(color.r, color.g, color.b) + FLT_EPSILON);
    const float hue = color.r >= value ? (color.g - color.b) * scale : color.g >= value ? (color.b - color.r) * scale + 120.0F : (color.r - color.g) * scale + 240.0F;
    const float phase = (hue < 0.0F ? hue + 360.0F : hue) / 180.0F;
    return float4(metal::cospi(phase) / (2.0F * M_PI_F), metal::sinpi(phase) / (2.0F * M_PI_F), 0.0F, color.a);
}

[[stitchable]] auto edge_source_saturation(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 {
    const float value = metal::max3(color.r, color.g, color.b);
    const float saturation = (value - metal::min3(color.r, color.g, color.b)) / (metal::abs(value) + FLT_EPSILON);
    return float4(float3(saturation), color.a);
}

[[stitchable]] auto edge_source_value(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(metal::max3(color.r, color.g, color.b)), color.a); }

[[stitchable]] auto edge_source_alpha(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(color.a), color.a); }

[[stitchable]] auto edge_source_luma(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(float3(metal::dot(float3(parameters_of<EdgeSourceLumaParameters>(step).Luminance), color.rgb)), color.a);
}

// --- [BOKEH]

[[stitchable]] auto bokeh_depth(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const device BokehDepthParameters& parameters = parameters_of<BokehDepthParameters>(step);
    const float relativeDepth = metal::isinf(color.r) ? 1.0F : ((color.r - parameters.FocusDistance) - parameters.FocusDistanceResidual) / color.r;
    return float4(float3(metal::clamp(parameters.RadiusScale * relativeDepth, -parameters.Cap, parameters.Cap)), 1.0F);
}
