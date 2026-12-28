#include <metal_stdlib>

#include "distance_transform.h"
#include "edges.h"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/varying.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr constant float line_deviation = 0.7F;
constexpr constant float surround_deviation = 1.6F * line_deviation;
constexpr constant float surround_reach = 2.5F * surround_deviation;
constexpr constant float line_response_gain = 1.0F / 0.177F;
constexpr constant float bilinear_variance = 1.0F / 6.0F;

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto hexcone_saturation(const float3 rgb) -> float {
    const float2 range = channel_range(rgb);
    return safe_div(range.y - range.x, metal::max(metal::abs(range.y), range.y - range.x));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] auto edge_source_hue(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 {
    const float value = channel_range(color.rgb).y;
    const float2 sector = color.r >= value ? float2(color.g - color.b, 0.0F) : color.g >= value ? float2(color.b - color.r, 2.0F) : float2(color.r - color.g, 4.0F);
    const float phase = (safe_div(sector.x, chroma(color.rgb)) + sector.y) / 3.0F;
    return float4(float2(metal::cospi(phase), metal::sinpi(phase)) * (hexcone_saturation(color.rgb) / math_tau), 0.0F, color.a);
}

[[stitchable]] auto edge_source_saturation(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(hexcone_saturation(color.rgb)), color.a); }

[[stitchable]] auto edge_source_value(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(channel_range(color.rgb).y), color.a); }

[[stitchable]] auto edge_source_alpha(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return color.aaaa; }

[[stitchable]] auto edge_source_luma(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(float3(metal::dot(float3(parameters_of<Edge_source_luma_parameters>(step).luminance), color.rgb)), color.a);
}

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

[[kernel]] void lines(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> labels [[texture(1)]],
    metal::texture2d<float, metal::access::read> strength [[texture(2)]],
    metal::texture2d<float, metal::access::read> line [[texture(3)]],
    metal::texture2d<float, metal::access::read> under [[texture(4)]],
    constant Lines_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int2 seed = labeled_sites(labels.read(position)).xy;
    const auto painted = [&] {
        const float2 uv = shading::sample_position(uint2(seed)) / float2(texture_extent(output));
        const auto narrowed = [&] {
            const float3 response = strength.read(uint2(seed)).rgb;
            return metal::mix(1.0F, metal::saturate(channel_range(response).y), parameters.width_by_strength);
        };
        const float width = varied(parameters.width, uv) * (parameters.width_by_strength > 0.0F ? narrowed() : 1.0F);
        const float2 offset = float2(int2(position) - seed);
        return stroke_coverage(offset, metal::length(offset), width);
    };
    const float coverage = seed.x >= 0 ? painted() : 0.0F;
    const float4 ink = line.read(uint2(0U)) * coverage;
    const float4 paper = under.read(metal::min(position, texture_extent(under) - 1U)) * parameters.floor;
    output.write(source_over(paper, ink), position);
}

[[kernel]] void edge_matte(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float> source [[texture(1)]], constant Edge_matte& edge [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(edge_matted([&](const float2 at) { return source.sample(linear_clamp, at); }, shading::sample_position(position), edge), position);
}

[[kernel]] void line_response(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> tensor [[texture(2)]],
    constant Coherent_lines& lines [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float3 form = tensor.read(position).xyz;
    const float2 along = Orientation::of(form).along;
    const float2 center = shading::sample_position(position);
    const float reach = surround_reach * lines.width;
    const float spacing = metal::max(metal::min(0.5F * lines.width, 1.0F), reach / float(line_profile_taps));
    const float2 stated = lines.width * lines.width * float2(line_deviation * line_deviation, surround_deviation * surround_deviation);
    const float2 variance = metal::max(stated - bilinear_variance, 0.25F * stated);
    const auto weighted = [&](const float distance) {
        const float4 texel = source.sample(linear_clamp, center + distance * float2(-along.y, along.x));
        const float2 weights = metal::exp(-0.5F * distance * distance / variance);
        return float4(weights * metal::clamp(rec709_luma(texel.rgb), 0.0F, texel.a), weights * texel.a);
    };
    const float4 sum = fold(Steps<line_profile_taps>(metal::ceil(reach / spacing)), weighted(0.0F), [&](const uint tap, const float4 held) {
        const float distance = float(tap + 1U) * spacing;
        return held + weighted(distance) + weighted(-distance);
    });
    const float2 light = safe_div(sum.xy, sum.zw);
    output.write(float4(line_response_gain * (light.y - light.x), Orientation::doubled(form), light.y), position);
}

[[kernel]] void coherent_lines(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float> response [[texture(2)]],
    constant Coherent_lines& lines [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 local = response.read(position);
    const Orientation form = Orientation::of(local.yz);
    const float reach = lines.width * lines.coherence * form.coherence;
    const Steps<line_trace_taps> taps(metal::ceil(reach));

    struct Trace {
        Streamline path;
        float2 sum;
    };

    const auto traced = [&](const float side, const float2 start) {
        const float spacing = reach / float(metal::max(taps.count, 1U));
        return fold(taps, Trace{{shading::sample_position(position), side * form.along}, start}, [&](const uint tap, const Trace held) {
            const float3 found = response.sample(linear_clamp, held.path.ahead(spacing)).xyz;
            const float distance = float(tap + 1U) * spacing;
            return Trace{held.path.turned(spacing, Orientation::of(found.yz)), held.sum + gaussian_weight(distance * distance, 0.5F * reach) * float2(found.x, 1.0F)};
        }).sum;
    };
    const float2 mean = traced(-1.0F, traced(1.0F, float2(local.x, 1.0F)));
    const float2 marks = metal::smoothstep(0.0F, 1.0F, float2(mean.x / mean.y - lines.threshold, lines.fill - local.w) / metal::max(lines.softness, FLT_MIN));
    output.write(metal::mix(float4(lines.paper), float4(lines.ink), metal::max(marks.x, marks.y)) * source.read(position).a, position);
}
