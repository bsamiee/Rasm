#include "metal/shaders/compute/procedural/patterns.h"
#include "metal/shaders/shared/fields.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SUMS]

inline auto ramp_segment(const rasm_metal_table_texture bins, const rasm_metal_table_texture within, const rasm_metal_table_texture totals, const rasm_metal_table_texture groups) {
    const auto entry = [](const rasm_metal_table_texture table, const uint index) { return table_entry(table, index % table_size(table)); };
    const auto blocks = [=](const auto& next, const uint at, const uint last, const float4 sum) -> float4 {
        const uint end = metal::min(last, (at / groups.get_width() + 1U) * groups.get_width());
        return at < last ? next(next, end, last, sum + (entry(groups, end - 1U) - entry(groups, at)) + entry(totals, at)) : sum;
    };
    return [=](const float low, const float high) -> float4 {
        const uint first = uint(low);
        const uint last = uint(high);
        return blocks(blocks, first / bins.get_width(), last / bins.get_width(), entry(within, last) - entry(within, first)) + entry(bins, last) * (high - float(last))
               - entry(bins, first) * (low - float(first));
    };
}

template <typename F>
inline auto ramp_cell_mean(const F entry, const float texel, const float width) -> float4 {
    const int at = int(texel);
    const float fraction = texel - float(at);
    const float2 outside = metal::saturate(0.5F - float2(fraction, 1.0F - fraction) / width);
    return entry(at) * (1.0F - outside.x - outside.y) + entry(at - 1) * outside.x + entry(at + 1) * outside.y;
}

template <typename F>
inline auto ramp_mean(const rasm_metal_table_texture bins, const F segment, const float position, const float footprint) -> float4 {
    const int count = int(table_size(bins));
    const float total = footprint * float(count);
    const auto entry = [=](const int index) { return table_entry(bins, uint(metal::clamp(index, 0, count - 1))); };
    const float2 outside = metal::select(metal::saturate(0.5F - float2(position, 1.0F - position) / footprint), float2(0.5F), bool2(metal::isinf(footprint)));
    const float2 window = metal::saturate(position + footprint * float2(-0.5F, 0.5F)) * float(count);
    return total <= 1.0F ? ramp_cell_mean(entry, metal::saturate(position) * float(count), total) : entry(0) * outside.x + entry(count - 1) * outside.y + segment(window.x, window.y) / total;
}

template <typename F>
inline auto ramp_periodic_mean(const rasm_metal_table_texture bins, const F segment, const float position, const float footprint) -> float4 {
    const uint count = table_size(bins);
    const float total = footprint * float(count);
    const float periods = metal::floor(footprint);
    const float start = metal::fract(position - metal::rint(position) - metal::fract(footprint / 2.0F));
    const auto entry = [=](const int index) { return table_entry(bins, (uint(index) + count) % count); };
    return total <= 1.0F          ? ramp_cell_mean(entry, metal::fract(position) * float(count), total)
           : footprint == periods ? segment(0.0F, float(count)) / float(count)
                                  : segment(0.0F, metal::min(periods, 1.0F) * float(count)) * (periods / total) + segment(start * float(count), (start + (footprint - periods)) * float(count)) / total;
}

// --- [GRADIENTS]

inline auto gradient_parameter(const Gradient_kind_code kind, const float2 point, const float2 extent) -> float2 {
    const float2 scaled = point / extent;
    switch (kind) {
    case gradient_kind_code_linear:
        return float2(0.5F + point.x / (2.0F * extent.x), 1.0F / (2.0F * extent.x));
    case gradient_kind_code_radial: {
        const float level = metal::length(scaled);
        return float2(level, metal::select(1.0F / extent.y, metal::length(scaled / (extent * level)), level > 0.0F));
    }
    case gradient_kind_code_angular:
        return float2(metal::atan2(point.y, point.x) / (2.0F * M_PI_F) + 0.5F, 1.0F / (2.0F * M_PI_F * metal::length(point)));
    case gradient_kind_code_box: {
        const float2 reach = metal::abs(scaled);
        return metal::select(float2(reach.y, 1.0F / extent.y), float2(reach.x, 1.0F / extent.x), bool2(reach.x >= reach.y));
    }
    }
}

// --- [GRID]

template <typename F>
inline auto brick_cell(constant Grid_layer& parameters, const float2 point, const F shade) -> float4 {
    const auto course = [&](const int row) {
        const int2 frequency = int2(parameters.squash_frequency, parameters.offset_frequency);
        const bool2 altered = frequency > 0 && row % metal::max(frequency, 1) == 0;
        const float span = parameters.brick_width * metal::select(1.0F, parameters.squash, altered.x);
        return float2(point.x / span + metal::select(0.0F, parameters.offset, altered.y), span);
    };
    const float down = point.y / parameters.row_height;
    const auto [along, span] = course(int(metal::floor(down)));
    const int2 cell = int2(metal::floor(float2(along, down)));
    const float2 local = float2(along, down) - float2(cell);
    const float2 before = local * float2(span, parameters.row_height);
    const float2 after = (1.0F - local) * float2(span, parameters.row_height);
    const float2 gap = metal::min(before, after);
    const int2 beside = cell + metal::select(int2(1), int2(-1), before <= after);
    const int2 across = metal::select(int2(int(metal::floor(course(beside.y).x)), beside.y), int2(beside.x, cell.y), bool2(gap.x <= gap.y));
    const float side = metal::min(gap.x, gap.y);
    return float4(metal::mix(shade(cell), shade(across), field_coverage(side, parameters.band)), side);
}

inline auto grid_shade(constant Grid_layer& parameters, const rasm_metal_table_texture colors, const float2 point) -> float4 {
    const float4 brick = brick_cell(parameters, point, [&, plain = colors.read(uint2(1U, 0U)).rgb, alternate = colors.read(uint2(2U, 0U)).rgb](const int2 cell) {
        const float drawn = uniforms(int4(cell, 0, 0), seeded(parameters.seed)).x;
        return metal::mix(plain, alternate, metal::select(drawn, float((cell.x ^ cell.y) & 1), parameters.pattern == grid_pattern_code_checker));
    });
    return metal::mix(
        float4(brick.rgb, 1.0F) * float(parameters.pattern != grid_pattern_code_lines), float4(colors.read(uint2(0U, 0U)).rgb, 1.0F), field_stroke(brick.w, parameters.mortar_size, parameters.band));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void ramp_bins(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                          metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                          constant Ramp_bins& parameters [[buffer(0)]],
                          const uint2 position [[thread_position_in_grid]]) {
    const float at = (float(position.y * output.get_width() + position.x) + 0.5F) / float(output.get_width() * output.get_height());
    const float4 color = ramp_sample(colors, 0U, colors.get_width(), parameters.offset, metal::select(at, wave_level(parameters.profile, at), parameters.has_profile != 0));
    output.write(color * float4(color.aaa, 1.0F), position);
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
    const auto [at, slope] = gradient_parameter(parameters.kind, transform(parameters.frame) * float3(float2(position), 1.0F), float2(parameters.extent));
    const float footprint = slope / float(metal::min(output.get_width(), output.get_height()));
    const auto segment = ramp_segment(bins, within, totals, groups);
    output.write(parameters.kind == gradient_kind_code_angular ? ramp_periodic_mean(bins, segment, at, footprint) : ramp_mean(bins, segment, at, footprint), position);
}

[[kernel]] void stripe_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> bins [[texture(1)]],
                             metal::texture2d<float, metal::access::read> within [[texture(2)]],
                             metal::texture2d<float, metal::access::read> totals [[texture(3)]],
                             metal::texture2d<float, metal::access::read> groups [[texture(4)]],
                             constant Stripe_layer& parameters [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const float2 point = transform(parameters.frame) * float3(float2(position), 1.0F);
    const float travel = metal::dot(float2(point.y, metal::abs(point.x)), float2(metal::cos(parameters.bend), metal::sin(parameters.bend)));
    const float at = metal::fmod(travel, parameters.wavelength) / parameters.wavelength + parameters.start;
    output.write(ramp_periodic_mean(bins, ramp_segment(bins, within, totals, groups), at, 1.0F / (parameters.wavelength * float(metal::min(output.get_width(), output.get_height())))), position);
}

[[kernel]] void corner_colors(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                              metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                              const uint2 position [[thread_position_in_grid]]) {
    const float down = smootherstep(0.0F, float(output.get_height()), float(position.y) + 0.5F);
    const auto edge = [=, across = smootherstep(0.0F, float(output.get_width()), float(position.x) + 0.5F)](const uint left, const uint right) {
        return metal::mix(colors.read(uint2(left, 0U)).rgb, colors.read(uint2(right, 0U)).rgb, across);
    };
    output.write(float4(metal::mix(edge(0U, 1U), edge(3U, 2U), down), 1.0F), position);
}

[[kernel]] void grid_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                           metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                           constant Grid_layer& parameters [[buffer(0)]],
                           const uint2 position [[thread_position_in_grid]]) {
    output.write(grid_shade(parameters, colors, transform(parameters.frame) * float3(float2(position), 1.0F)), position);
}
