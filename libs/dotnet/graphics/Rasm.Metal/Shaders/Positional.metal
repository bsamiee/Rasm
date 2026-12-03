#include <Blend.h>
#include <Positional.h>
#include <ShaderTypes.h>
#include <Television.h>

#define STITCH_POS(name, params) \
    [[stitchable]] auto name(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 { return name##_applied(color, position, parameters_of<params>(step)); }

#define STITCH_EXT(name, params) \
    [[stitchable]] auto name(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 { \
        return name##_applied(color, position, extent, parameters_of<params>(step)); \
    }

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PULL]

STITCH_POS(pull_illumination, PullIlluminationParameters)
STITCH_POS(pull_coverage, PullCoverageParameters)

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

STITCH_POS(sharpen, SharpenParameters)

[[stitchable]] auto bright_pass(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return bright_pass_applied(color.rgb, parameters_of<BrightPassParameters>(step));
}

// --- [TELEVISION]

[[stitchable]] auto raster(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    return float4(color.rgb * raster_gain(parameters_of<RasterParameters>(step), position, extent.y), color.a);
}

STITCH_EXT(snow, SnowParameters)
STITCH_EXT(cross_color, CrossColorParameters)

// --- [CHANNELS]

STITCH_POS(channels, ChannelsParameters)

[[stitchable]] auto opaque(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(color.rgb, 1.0F); }

// --- [EDGE_SOURCES]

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

#undef STITCH_POS
#undef STITCH_EXT
