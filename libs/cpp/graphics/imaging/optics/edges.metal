#include <metal_stdlib>

#include "graphics/imaging/grid.h"
#include "graphics/imaging/optics/edges.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/varying.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto edge_source_hue(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 {
    const float value = metal::max3(color.r, color.g, color.b);
    const float range = sat(color.rgb);
    const float2 sector = color.r >= value ? float2(color.g - color.b, 0.0F) : color.g >= value ? float2(color.b - color.r, 2.0F) : float2(color.r - color.g, 4.0F);
    const float phase = (safe_div(sector.x, range) + sector.y) / 3.0F;
    const float chroma = safe_div(range, metal::max(metal::abs(value), range));
    return float4(float2(metal::cospi(phase), metal::sinpi(phase)) * (chroma / math_tau), 0.0F, color.a);
}

[[stitchable]] auto edge_source_saturation(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 {
    const float value = metal::max3(color.r, color.g, color.b);
    const float range = sat(color.rgb);
    return float4(float3(safe_div(range, metal::max(metal::abs(value), range))), color.a);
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
    constant Edge_fold& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(edge_folded(parameters.first != 0U ? float4(0.0F) : total.read(position), response.read(position), parameters.strongest), position);
}

[[kernel]] void edge_response(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> total [[texture(1)]],
    constant Edge_response_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(edge_resolved(total.read(position).rgb, parameters), position);
}

[[kernel]] void edge_seeds(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Edge_seeds& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float3 edges = source.read(position).rgb;
    output.write(metal::max3(edges.r, edges.g, edges.b) > parameters.threshold ? float4(float2(position), float2(-1.0F)) : float4(-1.0F), position);
}

[[kernel]] void lines(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> labels [[texture(1)]],
    metal::texture2d<float, metal::access::read> strength [[texture(2)]],
    metal::texture2d<float, metal::access::read> line [[texture(3)]],
    metal::texture2d<float, metal::access::read> under [[texture(4)]],
    constant Lines_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 seed = labels.read(position).xy;
    const auto painted = [&] {
        const float2 uv = (seed + 0.5F) / float2(texture_extent(output));
        const auto narrowed = [&] {
            const float3 response = strength.read(uint2(seed)).rgb;
            return metal::mix(1.0F, metal::saturate(metal::max3(response.r, response.g, response.b)), parameters.width_by_strength);
        };
        const float width = varied(parameters.width, uv) * (parameters.width_by_strength > 0.0F ? narrowed() : 1.0F);
        const float2 offset = float2(position) - seed;
        return stroke_coverage(offset, metal::length(offset), width);
    };
    const float coverage = seed.x >= 0.0F ? painted() : 0.0F;
    const float4 ink = line.read(uint2(0U)) * coverage;
    const float4 paper = under.read(metal::min(position, texture_extent(under) - 1U)) * parameters.floor;
    output.write(blend_normal_premul(paper, ink), position);
}
