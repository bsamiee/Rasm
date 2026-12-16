#include <metal_stdlib>

#include "graphics/imaging/procedural/patterns.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [SUMS]

inline auto ramp_segment(const metal_table_texture bins, const metal_table_texture within, const metal_table_texture totals, const metal_table_texture groups) {
    const auto place = [](const metal_table_texture table, const uint index) {
        const uint row = index / table.get_width();
        return uint2(index - row * table.get_width(), row % table.get_height());
    };
    const auto blocks = [=](const auto& next, const uint at, const uint last, const float4 sum) -> float4 {
        const uint2 from = place(groups, at);
        const uint span = metal::min(last - at, groups.get_width() - from.x);
        return at < last ? next(next, at + span, last, sum + (groups.read(from + uint2(span - 1U, 0U)) - groups.read(from)) + totals.read(from)) : sum;
    };
    return [=](const float low, const float high) __attribute__((always_inline)) -> float4 {
        const uint first = uint(low);
        const uint last = uint(high);
        const uint2 start = place(bins, first);
        const uint2 stop = place(bins, last);
        return blocks(blocks, first / bins.get_width(), last / bins.get_width(), within.read(stop) - within.read(start)) + bins.read(stop) * (high - float(last))
               - bins.read(start) * (low - float(first));
    };
}

template <typename Segment>
inline auto ramp_mean(const metal_table_texture bins, const Segment segment, const float2 interval, const metal_wrap_mode_code wrap) -> float4 {
    const int count = int(table_size(bins));
    const float width = interval.y * float(count);
    const bool periodic = wrap == metal_wrap_mode_code_periodic;
    const auto entry = [=](const int index) { return table_entry(bins, uint(wrapped_index(wrap, index, count))); };
    const auto narrow = [&] {
        const float texel = (periodic ? metal::fract(interval.x) : metal::saturate(interval.x)) * float(count);
        const int at = int(texel);
        const float fraction = texel - float(at);
        const int neighbor = fraction < 0.5F ? -1 : 1;
        const float distance = metal::min(fraction, 1.0F - fraction);
        const float outside = width > 0.0F ? metal::saturate(0.5F - distance / width) : 0.0F;
        const float4 color = entry(at);
        return outside > 0.0F ? metal::mix(color, entry(at + neighbor), outside) : color;
    };
    const auto repeated = [&] {
        const float periods = metal::floor(interval.y);
        const float4 cycle = periods > 0.0F ? segment(0.0F, float(count)) : float4(0.0F);
        const auto partial = [&] {
            const float start = metal::fract(interval.x - metal::rint(interval.x) - metal::fract(interval.y * 0.5F));
            const float end = start + metal::fract(interval.y);
            return (periods * cycle + segment(start * float(count), end * float(count))) / width;
        };
        return interval.y == periods ? cycle / float(count) : partial();
    };
    const auto extended = [&] {
        const float2 outside = metal::isinf(interval.y) ? float2(0.5F) : metal::saturate(0.5F - float2(interval.x, 1.0F - interval.x) / interval.y);
        const float2 window = metal::saturate(interval.x + interval.y * float2(-0.5F, 0.5F)) * float(count);
        return entry(0) * outside.x + entry(count - 1) * outside.y + segment(window.x, window.y) / width;
    };
    return width <= 1.0F ? narrow() : periodic ? repeated() : extended();
}

// --- [GRADIENTS]

inline auto gradient_parameter(const Gradient_kind_code kind, const float2 point, const float2 extent) -> float2 {
    const auto radial = [&] {
        const float2 scaled = point / extent;
        const float level = metal::fast::length(scaled);
        return float2(level, level > 0.0F ? metal::fast::length(scaled / (extent * level)) : 1.0F / extent.y);
    };
    const auto box = [&] {
        const float2 reach = metal::abs(point / extent);
        return reach.x >= reach.y ? float2(reach.x, 1.0F / extent.x) : float2(reach.y, 1.0F / extent.y);
    };
    switch (kind) {
    case gradient_kind_code_linear:
        return float2(0.5F + point.x / (2.0F * extent.x), 1.0F / (2.0F * extent.x));
    case gradient_kind_code_radial:
        return radial();
    case gradient_kind_code_angular:
        return float2(metal::precise::atan2(point.y, point.x) / math_tau + 0.5F, 1.0F / (math_tau * metal::fast::length(point)));
    case gradient_kind_code_box:
        return box();
    }
}

// --- [GRID]

inline auto grid_shade(constant Grid_layer& parameters, const metal_table_texture colors, const float2 point) -> float4 {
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
    const int4 cells = int4(cell, metal::select(int2(int(metal::floor(course(beside.y).x)), beside.y), int2(beside.x, cell.y), bool2(gap.x <= gap.y)));
    const float side = metal::min(gap.x, gap.y);
    const auto shaded = [&](const float2 drawn) {
        return float4(metal::mix(colors.read(uint2(1U, 0U)).rgb, colors.read(uint2(2U, 0U)).rgb, metal::mix(drawn.x, drawn.y, field_coverage(side, parameters.band))), 1.0F);
    };
    const auto brick = [&] {
        const uint field = seeded(parameters.seed);
        return shaded(float2(unit_draws(int4(cells.xy, 0, 0), field).x, unit_draws(int4(cells.zw, 0, 0), field).x));
    };
    const float4 base = [&]() -> float4 {
        switch (parameters.pattern) {
        case grid_pattern_code_lines:
            return float4(0.0F);
        case grid_pattern_code_checker:
            return shaded(float2((cells.xz ^ cells.yw) & 1));
        case grid_pattern_code_brick:
            return brick();
        }
    }();
    return metal::mix(base, float4(colors.read(uint2(0U, 0U)).rgb, 1.0F), field_stroke(side, parameters.mortar_size, parameters.band));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void ramp_bins(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> colors [[texture(1)]],
    constant Ramp_bins& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float at = (float(position.y * output.get_width() + position.x) + 0.5F) / float(output.get_width() * output.get_height());
    const float4 color = ramp_sample(colors, 0U, colors.get_width(), parameters.offset, wave_level(parameters.profile, at));
    output.write(premultiply(color), position);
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
    const auto wrap = parameters.kind == gradient_kind_code_angular ? metal_wrap_mode_code_periodic : metal_wrap_mode_code_clamp;
    output.write(ramp_mean(bins, segment, float2(at, footprint), wrap), position);
}

[[kernel]] void stripe_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> bins [[texture(1)]],
    metal::texture2d<float, metal::access::read> within [[texture(2)]],
    metal::texture2d<float, metal::access::read> totals [[texture(3)]],
    metal::texture2d<float, metal::access::read> groups [[texture(4)]],
    constant Stripe_layer& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float2 point = transform(parameters.frame) * float3(float2(position), 1.0F);
    const float travel = metal::dot(float2(point.y, metal::abs(point.x)), float2(parameters.bend));
    const float at = metal::fract(travel / parameters.wavelength) + parameters.start;
    const float width = 1.0F / (parameters.wavelength * float(metal::min(output.get_width(), output.get_height())));
    output.write(ramp_mean(bins, ramp_segment(bins, within, totals, groups), float2(at, width), metal_wrap_mode_code_periodic), position);
}

[[kernel]] void corner_colors(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> colors [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 share = smootherstep((float2(position) + 0.5F) / float2(texture_extent(output)));
    const auto edge = [&](const uint left, const uint right) { return metal::mix(colors.read(uint2(left, 0U)).rgb, colors.read(uint2(right, 0U)).rgb, share.x); };
    output.write(float4(metal::mix(edge(0U, 1U), edge(3U, 2U), share.y), 1.0F), position);
}

[[kernel]] void grid_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> colors [[texture(1)]],
    constant Grid_layer& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    output.write(grid_shade(parameters, colors, transform(parameters.frame) * float3(float2(position), 1.0F)), position);
}
