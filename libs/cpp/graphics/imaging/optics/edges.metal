#include <metal_stdlib>

#include "graphics/imaging/optics/edges.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/varying.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto edge_source_hue(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 {
    const float value = metal::max3(color.r, color.g, color.b);
    const float range = sat(color.rgb) + FLT_EPSILON;
    const float2 sector = color.r >= value ? float2(color.g - color.b, 0.0F) : color.g >= value ? float2(color.b - color.r, 2.0F) : float2(color.r - color.g, 4.0F);
    const float phase = (sector.x / range + sector.y) / 3.0F;
    return float4(bearing(phase * M_PI_F) * (0.5F * M_1_PI_F), 0.0F, color.a);
}

[[stitchable]] auto edge_source_saturation(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 {
    const float value = metal::max3(color.r, color.g, color.b);
    return float4(float3(sat(color.rgb) / (metal::abs(value) + FLT_EPSILON)), color.a);
}

[[stitchable]] auto edge_source_value(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(metal::max3(color.r, color.g, color.b)), color.a); }

[[stitchable]] auto edge_source_alpha(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return color.aaaa; }

[[stitchable]] auto edge_source_luma(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(float3(metal::dot(float3(parameters_of<Edge_source_luma_parameters>(step).luminance), color.rgb)), color.a);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void edge_fold(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> response [[texture(1)]],
    metal::texture2d<float, metal::access::read> total [[texture(2)]],
    constant Edge_fold& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    output.write(edge_folded(parameters.first != 0U ? float4(0.0F) : total.read(position), response.read(position), parameters), position);
}

[[kernel]] void edge_response(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> total [[texture(1)]],
    constant Edge_response_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    output.write(edge_resolved(total.read(position).rgb, parameters), position);
}

[[kernel]] void edge_seeds(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant Edge_seeds& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float3 edges = source.read(position).rgb;
    output.write(metal::max3(edges.r, edges.g, edges.b) > parameters.threshold ? float4(float2(position), float2(-1.0F)) : float4(-1.0F), position);
}

[[kernel]] void lines(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> labels [[texture(1)]],
    metal::texture2d<float, metal::access::read> strength [[texture(2)]],
    metal::texture2d<float, metal::access::read> line [[texture(3)]],
    metal::texture2d<float, metal::access::read> under [[texture(4)]],
    constant Lines_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float2 seed = labels.read(position).xy;
    const auto painted = [&] {
        const float2 uv = (seed + 0.5F) / float2(texture_extent(output));
        const auto narrowed = [&] {
            const float3 response = strength.read(uint2(seed)).rgb;
            return metal::mix(1.0F, metal::saturate(metal::max3(response.r, response.g, response.b)), parameters.width_by_strength);
        };
        const float width = varied(parameters.width, uv) * (parameters.width_by_strength > 0.0F ? narrowed() : 1.0F);
        const float distance = metal::fast::distance(float2(position), seed);
        return metal::min(metal::saturate(width), metal::saturate(0.5F * width + 0.5F - distance));
    };
    const float coverage = seed.x >= 0.0F ? painted() : 0.0F;
    const float4 ink = float4(line.read(uint2(0U)).rgb, 1.0F) * coverage;
    const float4 paper = float4(under.read(metal::min(position, texture_extent(under) - 1U)).rgb, 1.0F) * parameters.floor;
    output.write(blend_normal_premul(paper, ink), position);
}
