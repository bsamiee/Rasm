#include <Blend.h>
#include <Positional.h>
#include <ShaderTypes.h>
#include <Television.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PULL]

[[stitchable]] auto pull_illumination(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    return pull_illumination_applied(color, position, parameters_of<PullIlluminationParameters>(step));
}

[[stitchable]] auto pull_coverage(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    return pull_coverage_applied(color, position, parameters_of<PullCoverageParameters>(step));
}

// --- [SAVES]

[[stitchable]] auto matte(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 { return matte_applied(color.r, parameters_of<MatteParameters>(step)); }

[[stitchable]] auto world_position(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    return world_position_applied(color.r, position, parameters_of<WorldPositionParameters>(step));
}

[[stitchable]] auto reciprocal(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(1.0F / color.r), 1.0F); }

// --- [NOISE]

[[stitchable]] auto photon_noise(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const float4 straight = unassociated(color);
    return associated(float4(photon_noise_applied(straight.rgb, position, parameters_of<PhotonNoiseParameters>(step)), straight.a));
}

[[stitchable]] auto grain(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    return float4(color.rgb * grain_gain(unassociated(color).rgb, position, parameters_of<GrainParameters>(step)), color.a);
}

// --- [DETAIL]

[[stitchable]] auto sharpen(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    return sharpen_applied(color, position, parameters_of<SharpenParameters>(step));
}

[[stitchable]] auto bright_pass(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return bright_pass_applied(color.rgb, parameters_of<BrightPassParameters>(step));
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
    return channels_applied(color, position, parameters_of<ChannelsParameters>(step));
}

[[stitchable]] auto opaque(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(color.rgb, 1.0F); }

// --- [EDGE_SOURCES]

[[stitchable]] auto edge_source_color(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return color; }

[[stitchable]] auto edge_source_hue(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return edge_source_hue_applied(color); }

[[stitchable]] auto edge_source_saturation(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(hsv_saturation(color.rgb)), color.a); }

[[stitchable]] auto edge_source_value(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(hsv_value(color.rgb)), color.a); }

[[stitchable]] auto edge_source_alpha(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(color.a), color.a); }

[[stitchable]] auto edge_source_luma(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(float3(metal::dot(float3(parameters_of<EdgeSourceLumaParameters>(step).Luminance), color.rgb)), color.a);
}

// --- [BOKEH]

[[stitchable]] auto bokeh_depth(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return bokeh_depth_applied(color.r, parameters_of<BokehDepthParameters>(step));
}
