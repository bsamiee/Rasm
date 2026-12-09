#include "metal/shaders/procedural/patterns.h"
#include "metal/shaders/shared/fields.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Gradient_parameter {
    float position;
    float slope;
};

struct Brick_cell {
    int2 cell;
    int2 across;
    float side;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SUMS]

inline auto ramp_bin(const rasm_metal_table_texture bins, const uint bin) -> float4 { return bins.read(uint2(bin % bins.get_width(), bin / bins.get_width())); }

inline auto ramp_blocks(const rasm_metal_table_texture totals, const rasm_metal_table_texture groups, const uint first, const uint last) -> float4 {
    const uint width = totals.get_width();
    const uint lead = metal::min(last, (first / width + 1U) * width);
    const uint tail = metal::max(lead, last / width * width);
    float4 sum = float4(0.0F);
    for (uint block = first; block < lead; ++block) {
        sum += ramp_bin(totals, block);
    }
    for (uint group = lead / width; group < tail / width; ++group) {
        sum += groups.read(uint2(width - 1U, group));
    }
    for (uint block = tail; block < last; ++block) {
        sum += ramp_bin(totals, block);
    }
    return sum;
}

inline auto
ramp_span(const rasm_metal_table_texture bins, const rasm_metal_table_texture within, const rasm_metal_table_texture totals, const rasm_metal_table_texture groups, const uint first, const uint last)
    -> float4 {
    const uint2 start = uint2(first % bins.get_width(), first / bins.get_width());
    const uint2 end = uint2(last % bins.get_width(), last / bins.get_width());
    if (end.y == start.y) {
        return within.read(end) - within.read(start);
    }
    const float4 tail = end.y < bins.get_height() ? within.read(end) : float4(0.0F);
    return (ramp_bin(totals, start.y) - within.read(start)) + ramp_blocks(totals, groups, start.y + 1U, end.y) + tail;
}

inline auto ramp_segment(const rasm_metal_table_texture bins,
                         const rasm_metal_table_texture within,
                         const rasm_metal_table_texture totals,
                         const rasm_metal_table_texture groups,
                         const float low,
                         const float high,
                         const float total) -> float4 {
    if (low >= high) {
        return float4(0.0F);
    }
    const uint first = uint(metal::floor(low));
    const uint last = uint(metal::floor(high));
    const float4 lead = ramp_bin(bins, first) * ((metal::min(high, float(first + 1U)) - low) / total);
    const float4 middle = last > first + 1U ? ramp_span(bins, within, totals, groups, first + 1U, last) / total : float4(0.0F);
    const float4 tail = last > first && high > float(last) ? ramp_bin(bins, last) * ((high - float(last)) / total) : float4(0.0F);
    return lead + middle + tail;
}

inline auto ramp_cell_mean(const rasm_metal_table_texture bins, const float position, const float footprint, const bool periodic) -> float4 {
    const uint count = bins.get_width() * bins.get_height();
    const uint last = count - 1U;
    const float texel = (periodic ? position - metal::floor(position) : metal::saturate(position)) * float(count);
    const uint at = metal::min(uint(texel), last);
    const float fraction = texel - float(at);
    const float width = footprint * float(count);
    if (width == 0.0F) {
        return ramp_bin(bins, at);
    }
    const float before = metal::max(0.5F - fraction / width, 0.0F);
    const float after = metal::max(0.5F - (1.0F - fraction) / width, 0.0F);
    const uint previous = at == 0U ? (periodic ? last : 0U) : at - 1U;
    const uint next = at == last ? (periodic ? 0U : last) : at + 1U;
    return ramp_bin(bins, at) * (1.0F - before - after) + ramp_bin(bins, previous) * before + ramp_bin(bins, next) * after;
}

inline auto ramp_mean(const rasm_metal_table_texture bins,
                      const rasm_metal_table_texture within,
                      const rasm_metal_table_texture totals,
                      const rasm_metal_table_texture groups,
                      const float position,
                      const float footprint) -> float4 {
    const uint count = bins.get_width() * bins.get_height();
    if (footprint * float(count) <= 1.0F) {
        return ramp_cell_mean(bins, position, footprint, false);
    }
    const float4 first = ramp_bin(bins, 0U);
    const float4 last = ramp_bin(bins, count - 1U);
    if (metal::isinf(footprint)) {
        return (first + last) / 2.0F;
    }
    const float low = position - footprint / 2.0F;
    const float high = position + footprint / 2.0F;
    const float4 below = low < 0.0F ? first * ((metal::min(0.0F, high) - low) / footprint) : float4(0.0F);
    const float4 above = high > 1.0F ? last * ((high - metal::max(low, 1.0F)) / footprint) : float4(0.0F);
    return high <= 0.0F  ? first
           : low >= 1.0F ? last
                         : below + above + ramp_segment(bins, within, totals, groups, metal::max(low, 0.0F) * float(count), metal::min(high, 1.0F) * float(count), footprint * float(count));
}

inline auto ramp_periodic_mean(const rasm_metal_table_texture bins,
                               const rasm_metal_table_texture within,
                               const rasm_metal_table_texture totals,
                               const rasm_metal_table_texture groups,
                               const float position,
                               const float footprint) -> float4 {
    const uint count = bins.get_width() * bins.get_height();
    if (footprint * float(count) <= 1.0F) {
        return ramp_cell_mean(bins, position, footprint, true);
    }
    const float periods = metal::floor(footprint);
    const float4 whole = periods >= 1.0F ? ramp_blocks(totals, groups, 0U, bins.get_height()) : float4(0.0F);
    if (footprint == periods) {
        return whole / float(count);
    }
    const float low = (position - metal::rint(position)) - metal::fract(footprint / 2.0F);
    const float start = metal::fract(low);
    const float end = start + (footprint - periods);
    const float total = footprint * float(count);
    const float4 wrapped = end > 1.0F ? ramp_segment(bins, within, totals, groups, 0.0F, (end - 1.0F) * float(count), total) : float4(0.0F);
    return whole * (periods / footprint / float(count)) + ramp_segment(bins, within, totals, groups, start * float(count), metal::min(end, 1.0F) * float(count), total) + wrapped;
}

// --- [GRADIENTS]

inline auto gradient_parameter(const Gradient_kind_code kind, const float2 point, const float2 extent) -> Gradient_parameter {
    switch (kind) {
    case gradient_kind_code_linear:
        return {0.5F + point.x / (2.0F * extent.x), 1.0F / (2.0F * extent.x)};
    case gradient_kind_code_radial: {
        const float2 scaled = point / extent;
        const float level = metal::length(scaled);
        return {level, level > 0.0F ? metal::length(scaled / (extent * level)) : 1.0F / extent.y};
    }
    case gradient_kind_code_angular:
        return {metal::atan2(point.y, point.x) / (2.0F * M_PI_F) + 0.5F, 1.0F / (2.0F * M_PI_F * metal::length(point))};
    case gradient_kind_code_box: {
        const float2 reach = metal::abs(point) / extent;
        return reach.x >= reach.y ? Gradient_parameter{reach.x, 1.0F / extent.x} : Gradient_parameter{reach.y, 1.0F / extent.y};
    }
    }
}

// --- [GRID]

inline auto brick_span(constant Grid_layer& parameters, const int row) -> float {
    return parameters.squash_frequency > 0 && row % parameters.squash_frequency == 0 ? parameters.brick_width * parameters.squash : parameters.brick_width;
}

inline auto brick_along(constant Grid_layer& parameters, const float x, const int row, const float span) -> float {
    const float shift = parameters.offset_frequency > 0 && row % parameters.offset_frequency == 0 ? parameters.offset : 0.0F;
    return x / span + shift;
}

inline auto brick_cell(constant Grid_layer& parameters, const float2 point) -> Brick_cell {
    const float down = point.y / parameters.row_height;
    const int row = int(metal::floor(down));
    const float span = brick_span(parameters, row);
    const float along = brick_along(parameters, point.x, row, span);
    const int column = int(metal::floor(along));
    const float horizontal = along - float(column);
    const float vertical = down - float(row);
    const float left = horizontal * span;
    const float right = (1.0F - horizontal) * span;
    const float top = vertical * parameters.row_height;
    const float bottom = (1.0F - vertical) * parameters.row_height;
    const float horizontal_gap = metal::min(left, right);
    const float vertical_gap = metal::min(top, bottom);
    const bool same_row = horizontal_gap <= vertical_gap;
    const int across_row = same_row ? row : row + (top <= bottom ? -1 : 1);
    const int across_column = same_row ? column + (left <= right ? -1 : 1) : int(metal::floor(brick_along(parameters, point.x, across_row, brick_span(parameters, across_row))));
    return Brick_cell{int2(column, row), int2(across_column, across_row), metal::min(horizontal_gap, vertical_gap)};
}

inline auto grid_shade(constant Grid_layer& parameters, const rasm_metal_table_texture colors, const float2 point) -> float4 {
    const Brick_cell brick = brick_cell(parameters, point);
    const float3 line = colors.read(uint2(0U, 0U)).rgb;
    const float3 cell = colors.read(uint2(1U, 0U)).rgb;
    const float3 alternate = colors.read(uint2(2U, 0U)).rgb;
    const float mortar = field_stroke(brick.side, parameters.mortar_size, parameters.band);
    const float joined = field_coverage(brick.side, parameters.band);
    switch (parameters.pattern) {
    case grid_pattern_code_lines:
        return float4(line * mortar, mortar);
    case grid_pattern_code_checker: {
        const float3 own = ((brick.cell.x ^ brick.cell.y) & 1) == 0 ? cell : alternate;
        const float3 across = ((brick.across.x ^ brick.across.y) & 1) == 0 ? cell : alternate;
        return float4(metal::mix(metal::mix(own, across, joined), line, mortar), 1.0F);
    }
    case grid_pattern_code_brick: {
        const uint field = seeded(parameters.seed);
        const float3 own = metal::mix(cell, alternate, uniforms(int4(brick.cell, 0, 0), field).x);
        const float3 across = metal::mix(cell, alternate, uniforms(int4(brick.across, 0, 0), field).x);
        return float4(metal::mix(metal::mix(own, across, joined), line, mortar), 1.0F);
    }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void ramp_bins(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                          metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                          constant Ramp_bins& parameters [[buffer(0)]],
                          const uint2 position [[thread_position_in_grid]]) {
    const float at = (float(position.y * output.get_width() + position.x) + 0.5F) / float(output.get_width() * output.get_height());
    const float4 color = ramp_sample(colors, 0U, colors.get_width(), parameters.offset, parameters.has_profile != 0 ? wave_level(parameters.profile, at) : at);
    output.write(float4(color.rgb * color.a, color.a), position);
}

[[kernel]] void ramp_totals(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> bins [[texture(1)]],
                            metal::texture2d<float, metal::access::read> within [[texture(2)]],
                            const uint2 position [[thread_position_in_grid]]) {
    const uint2 last = uint2(bins.get_width() - 1U, position.y * output.get_width() + position.x);
    output.write(within.read(last) + bins.read(last), position);
}

[[kernel]] void ramp_gradient(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> bins [[texture(1)]],
                              metal::texture2d<float, metal::access::read> within [[texture(2)]],
                              metal::texture2d<float, metal::access::read> totals [[texture(3)]],
                              metal::texture2d<float, metal::access::read> groups [[texture(4)]],
                              constant Ramp_gradient& parameters [[buffer(0)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const Gradient_parameter parameter = gradient_parameter(parameters.kind, transform(parameters.frame) * float3(float2(position), 1.0F), float2(parameters.extent));
    const float footprint = parameter.slope / float(metal::min(output.get_width(), output.get_height()));
    output.write(parameters.kind == gradient_kind_code_angular ? ramp_periodic_mean(bins, within, totals, groups, parameter.position, footprint)
                                                               : ramp_mean(bins, within, totals, groups, parameter.position, footprint),
                 position);
}

[[kernel]] void stripe_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> bins [[texture(1)]],
                             metal::texture2d<float, metal::access::read> within [[texture(2)]],
                             metal::texture2d<float, metal::access::read> totals [[texture(3)]],
                             metal::texture2d<float, metal::access::read> groups [[texture(4)]],
                             constant Stripe_layer& parameters [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const float2 point = transform(parameters.frame) * float3(float2(position), 1.0F);
    float cosine = 0.0F;
    const float sine = metal::sincos(parameters.bend, cosine);
    const float travel = point.y * cosine + metal::abs(point.x) * sine;
    const float at = metal::fmod(travel, parameters.wavelength) / parameters.wavelength + parameters.start;
    output.write(ramp_periodic_mean(bins, within, totals, groups, at, 1.0F / (parameters.wavelength * float(metal::min(output.get_width(), output.get_height())))), position);
}

[[kernel]] void corner_colors(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const float across = smootherstep(0.0F, float(output.get_width()), float(position.x) + 0.5F);
    const float down = smootherstep(0.0F, float(output.get_height()), float(position.y) + 0.5F);
    const float3 top = metal::mix(colors.read(uint2(0U, 0U)).rgb, colors.read(uint2(1U, 0U)).rgb, across);
    const float3 bottom = metal::mix(colors.read(uint2(3U, 0U)).rgb, colors.read(uint2(2U, 0U)).rgb, across);
    output.write(float4(metal::mix(top, bottom, down), 1.0F), position);
}

[[kernel]] void grid_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                           metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                           constant Grid_layer& parameters [[buffer(0)]],
                           const uint2 position [[thread_position_in_grid]]) {
    output.write(grid_shade(parameters, colors, transform(parameters.frame) * float3(float2(position), 1.0F)), position);
}
