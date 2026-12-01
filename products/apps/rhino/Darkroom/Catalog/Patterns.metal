#include <Fields.h>
#include <Grading.h>
#include <Hash.h>
#include <Noise.h>
#include <ShaderTypes.h>

#include "Patterns.h"

// --- [MODELS] --------------------------------------------------------------------------

struct GradientParameter {
    float Position;
    float Slope;
    bool Periodic;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SUMS]

template <typename Texture>
inline auto ramp_bin(const Texture bins, const uint bin) -> float4 {
    return bins.read(uint2(bin % bins.get_width(), bin / bins.get_width()));
}

template <typename Texture>
inline auto ramp_blocks(const Texture totals, const Texture groups, const uint first, const uint last) -> float4 {
    const uint width = totals.get_width();
    const uint lead = metal::min(last, (first / width + 1u) * width);
    const uint tail = metal::max(lead, last / width * width);
    float4 sum = float4(0.0f);
    for (uint block = first; block < lead; ++block) {
        sum += ramp_bin(totals, block);
    }
    for (uint group = lead / width; group < tail / width; ++group) {
        sum += groups.read(uint2(width - 1u, group));
    }
    for (uint block = tail; block < last; ++block) {
        sum += ramp_bin(totals, block);
    }
    return sum;
}

template <typename Texture>
inline auto ramp_span(const Texture bins, const Texture within, const Texture totals, const Texture groups, const uint first, const uint last) -> float4 {
    const uint2 start = uint2(first % bins.get_width(), first / bins.get_width());
    const uint2 end = uint2(last % bins.get_width(), last / bins.get_width());
    if (end.y == start.y) {
        return within.read(end) - within.read(start);
    }
    const float4 tail = end.y < bins.get_height() ? within.read(end) : float4(0.0f);
    return (ramp_bin(totals, start.y) - within.read(start)) + ramp_blocks(totals, groups, start.y + 1u, end.y) + tail;
}

template <typename Texture>
inline auto ramp_segment(const Texture bins, const Texture within, const Texture totals, const Texture groups, const float low, const float high, const float total) -> float4 {
    if (low >= high) {
        return float4(0.0f);
    }
    const uint first = uint(metal::floor(low));
    const uint last = uint(metal::floor(high));
    const float4 lead = ramp_bin(bins, first) * ((metal::min(high, float(first + 1u)) - low) / total);
    const float4 middle = last > first + 1u ? ramp_span(bins, within, totals, groups, first + 1u, last) / total : float4(0.0f);
    const float4 tail = last > first && high > float(last) ? ramp_bin(bins, last) * ((high - float(last)) / total) : float4(0.0f);
    return lead + middle + tail;
}

template <typename Texture>
inline auto ramp_cell_mean(const Texture bins, const float position, const float footprint, const bool periodic) -> float4 {
    const uint count = bins.get_width() * bins.get_height();
    const uint last = count - 1u;
    const float texel = (periodic ? position - metal::floor(position) : metal::saturate(position)) * float(count);
    const uint at = metal::min(uint(texel), last);
    const float fraction = texel - float(at);
    const float width = footprint * float(count);
    const float before = metal::max(0.5f - fraction / width, 0.0f);
    const float after = metal::max(0.5f - (1.0f - fraction) / width, 0.0f);
    const uint previous = at == 0u ? (periodic ? last : 0u) : at - 1u;
    const uint next = at == last ? (periodic ? 0u : last) : at + 1u;
    return ramp_bin(bins, at) * (1.0f - before - after) + ramp_bin(bins, previous) * before + ramp_bin(bins, next) * after;
}

template <typename Texture>
inline auto ramp_mean(const Texture bins, const Texture within, const Texture totals, const Texture groups, const float position, const float footprint) -> float4 {
    const uint count = bins.get_width() * bins.get_height();
    const float4 first = ramp_bin(bins, 0u);
    const float4 last = ramp_bin(bins, count - 1u);
    if (metal::isinf(footprint)) {
        return (first + last) / 2.0f;
    }
    if (footprint > 0.0f && footprint * float(count) <= 1.0f) {
        return ramp_cell_mean(bins, position, footprint, false);
    }
    const float low = position - footprint / 2.0f;
    const float high = position + footprint / 2.0f;
    const float4 below = low < 0.0f ? first * ((metal::min(0.0f, high) - low) / footprint) : float4(0.0f);
    const float4 above = high > 1.0f ? last * ((high - metal::max(low, 1.0f)) / footprint) : float4(0.0f);
    return high <= 0.0f  ? first
           : low >= 1.0f ? last
                         : below + above + ramp_segment(bins, within, totals, groups, metal::max(low, 0.0f) * float(count), metal::min(high, 1.0f) * float(count), footprint * float(count));
}

template <typename Texture>
inline auto ramp_periodic_mean(const Texture bins, const Texture within, const Texture totals, const Texture groups, const float position, const float footprint) -> float4 {
    const uint count = bins.get_width() * bins.get_height();
    if (footprint > 0.0f && footprint * float(count) <= 1.0f) {
        return ramp_cell_mean(bins, position, footprint, true);
    }
    const float4 whole = ramp_blocks(totals, groups, 0u, bins.get_height());
    if (metal::isinf(footprint)) {
        return whole / float(count);
    }
    const float low = position - footprint / 2.0f;
    const float periods = metal::floor(footprint);
    const float start = low - metal::floor(low);
    const float end = start + (footprint - periods);
    const float total = footprint * float(count);
    const float4 wrapped = end > 1.0f ? ramp_segment(bins, within, totals, groups, 0.0f, (end - 1.0f) * float(count), total) : float4(0.0f);
    return whole * (periods / footprint / float(count)) + ramp_segment(bins, within, totals, groups, start * float(count), metal::min(end, 1.0f) * float(count), total) + wrapped;
}

// --- [PATTERNS]

inline auto gradient_parameter(const GradientKindCode kind, const float2 point, const float2 extent) -> GradientParameter {
    switch (kind) {
    case GradientKindCodeLinear:
        return {0.5f + point.x / (2.0f * extent.x), 1.0f / (2.0f * extent.x), false};
    case GradientKindCodeRadial: {
        const float2 scaled = point / extent;
        const float level = metal::length(scaled);
        return {level, level > 0.0f ? metal::length(scaled / (extent * level)) : 1.0f / extent.y, false};
    }
    case GradientKindCodeAngular:
        return {metal::atan2(point.y, point.x) / (2.0f * M_PI_F) + 0.5f, 1.0f / (2.0f * M_PI_F * metal::length(point)), true};
    case GradientKindCodeBox: {
        const float2 reach = metal::abs(point) / extent;
        return reach.x >= reach.y ? GradientParameter{reach.x, 1.0f / extent.x, false} : GradientParameter{reach.y, 1.0f / extent.y, false};
    }
    }
}

template <typename Texture>
inline auto grid_shade(constant GridLayer& parameters, const Texture colors, const float2 point) -> float4 {
    const BrickCell brick = brick_cell(point, parameters.RowHeight, parameters.BrickWidth, parameters.Offset, parameters.OffsetFrequency, parameters.Squash, parameters.SquashFrequency);
    const float3 line = colors.read(uint2(0u, 0u)).rgb;
    const float3 cell = colors.read(uint2(1u, 0u)).rgb;
    const float3 alternate = colors.read(uint2(2u, 0u)).rgb;
    const float mortar = field_stroke(brick.Side, parameters.MortarSize, parameters.Band);
    const float joined = field_coverage(brick.Side, parameters.Band);
    switch (parameters.Pattern) {
    case GridPatternCodeLines:
        return float4(line * mortar, mortar);
    case GridPatternCodeChecker: {
        const float3 own = ((brick.Cell.x + brick.Cell.y) & 1) == 0 ? cell : alternate;
        const float3 across = ((brick.Across.x + brick.Across.y) & 1) == 0 ? cell : alternate;
        return float4(metal::mix(metal::mix(own, across, joined), line, mortar), 1.0f);
    }
    case GridPatternCodeBrick: {
        const uint field = seeded(parameters.Seed);
        const float3 own = metal::mix(cell, alternate, uniforms(int4(brick.Cell, 0, 0), field).x);
        const float3 across = metal::mix(cell, alternate, uniforms(int4(brick.Across, 0, 0), field).x);
        return float4(metal::mix(metal::mix(own, across, joined), line, mortar), 1.0f);
    }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void ramp_bins(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                          metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                          constant RampBins& parameters [[buffer(0)]],
                          const uint2 position [[thread_position_in_grid]]) {
    const float at = (float(position.y * output.get_width() + position.x) + 0.5f) / float(output.get_width() * output.get_height());
    const float4 color = ramp_sample(colors, 0u, colors.get_width(), parameters.Offset, parameters.HasProfile != 0 ? wave_level(parameters.Profile, at) : at);
    output.write(float4(color.rgb * color.a, color.a), position);
}

[[kernel]] void ramp_totals(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> bins [[texture(1)]],
                            metal::texture2d<float, metal::access::read> within [[texture(2)]],
                            const uint2 position [[thread_position_in_grid]]) {
    const uint2 last = uint2(bins.get_width() - 1u, position.y * output.get_width() + position.x);
    output.write(within.read(last) + bins.read(last), position);
}

[[kernel]] void ramp_gradient(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> bins [[texture(1)]],
                              metal::texture2d<float, metal::access::read> within [[texture(2)]],
                              metal::texture2d<float, metal::access::read> totals [[texture(3)]],
                              metal::texture2d<float, metal::access::read> groups [[texture(4)]],
                              constant RampGradient& parameters [[buffer(0)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const GradientParameter parameter = gradient_parameter(parameters.Kind, transform(parameters.Frame) * float3(float2(position), 1.0f), float2(parameters.Extent));
    const float footprint = parameter.Slope / float(metal::min(output.get_width(), output.get_height()));
    output.write(parameter.Periodic ? ramp_periodic_mean(bins, within, totals, groups, parameter.Position, footprint) : ramp_mean(bins, within, totals, groups, parameter.Position, footprint),
                 position);
}

[[kernel]] void stripe_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> bins [[texture(1)]],
                             metal::texture2d<float, metal::access::read> within [[texture(2)]],
                             metal::texture2d<float, metal::access::read> totals [[texture(3)]],
                             metal::texture2d<float, metal::access::read> groups [[texture(4)]],
                             constant StripeLayer& parameters [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const float2 point = transform(parameters.Frame) * float3(float2(position), 1.0f);
    float cosine = 0.0f;
    const float sine = metal::sincos(parameters.Bend, cosine);
    const float at = (point.y * cosine + metal::abs(point.x) * sine) / parameters.Wavelength + parameters.Start;
    output.write(ramp_periodic_mean(bins, within, totals, groups, at, 1.0f / (parameters.Wavelength * float(metal::min(output.get_width(), output.get_height())))), position);
}

[[kernel]] void corner_colors(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const float across = smootherstep(0.0f, float(output.get_width()), float(position.x) + 0.5f);
    const float down = smootherstep(0.0f, float(output.get_height()), float(position.y) + 0.5f);
    const float3 top = metal::mix(colors.read(uint2(0u, 0u)).rgb, colors.read(uint2(1u, 0u)).rgb, across);
    const float3 bottom = metal::mix(colors.read(uint2(3u, 0u)).rgb, colors.read(uint2(2u, 0u)).rgb, across);
    output.write(float4(metal::mix(top, bottom, down), 1.0f), position);
}

[[kernel]] void grid_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                           metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                           constant GridLayer& parameters [[buffer(0)]],
                           const uint2 position [[thread_position_in_grid]]) {
    output.write(grid_shade(parameters, colors, transform(parameters.Frame) * float3(float2(position), 1.0f)), position);
}
