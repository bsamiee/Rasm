#include <metal_stdlib>

#include "graphics/imaging/grid.h"
#include "graphics/imaging/procedural/patterns.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [SUMS]

inline auto ramp_segment(const metal_table_texture bins, const metal_table_texture within, const metal_table_texture totals, const metal_table_texture groups) {
    const auto place = [](const metal_table_texture table, const uint index) {
        const uint row = index / table.get_width();
        return uint2(index - row * table.get_width(), row % table.get_height());
    };
    return [=](const float low, const float high) __attribute__((always_inline)) -> float4 {
        const uint first = uint(low);
        const uint last = uint(high);
        const uint2 start = place(bins, first);
        const uint2 stop = place(bins, last);
        const uint left = first / bins.get_width();
        const uint right = last / bins.get_width();
        const uint width = groups.get_width();
        const auto block = [&](const uint row, const float4 sum) {
            const uint first_block = metal::max(left, row * width);
            const uint last_block = metal::min(right, (row + 1U) * width) - 1U;
            const uint2 from = place(groups, first_block);
            return sum + (groups.read(place(groups, last_block)) - groups.read(from)) + totals.read(from);
        };
        const float4 endpoints = within.read(stop) - within.read(start);
        const float4 sum = left < right ? fold(left / width, (right - 1U) / width + 1U, 1U, endpoints, block) : endpoints;
        return sum + bins.read(stop) * (high - float(last)) - bins.read(start) * (low - float(first));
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

inline auto gradient_parameter(const Gradient_kind_code kind, const float2 point, const float2 extent) -> float3 {
    const auto radial = [&] {
        const float2 scaled = point / extent;
        const float level = metal::fast::length(scaled);
        return float3(level, level > 0.0F ? scaled / (extent * level) : float2(0.0F, 1.0F / extent.y));
    };
    const auto box = [&] {
        const float2 reach = metal::abs(point / extent);
        const float2 slope = metal::copysign(1.0F / extent, point);
        return reach.x >= reach.y ? float3(reach.x, slope.x, 0.0F) : float3(reach.y, 0.0F, slope.y);
    };
    switch (kind) {
    case gradient_kind_code_linear:
        return float3(0.5F + point.x / (2.0F * extent.x), 1.0F / (2.0F * extent.x), 0.0F);
    case gradient_kind_code_radial:
        return radial();
    case gradient_kind_code_angular: {
        const float radius = metal::length(point);
        return radius > 0.0F ? float3(metal::precise::atan2(point.y, point.x) / math_tau + 0.5F, (float2(-point.y, point.x) / radius) / (math_tau * radius)) : float3(0.5F, INFINITY, 0.0F);
    }
    case gradient_kind_code_box:
        return box();
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void ramp_bins(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> colors [[texture(1)]], constant Ramp_bins& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float at = (float(position.y * output.get_width() + position.x) + 0.5F) / float(output.get_width() * output.get_height());
    const float level = parameters.profile == metal_wave_profile_code_square ? float(at >= 1.0F - parameters.duty) : wave_level(parameters.profile, at);
    const float4 color = ramp_sample(colors, 0U, colors.get_width(), parameters.offset, level);
    output.write(premultiply(color), position);
}

[[kernel]] void ramp_totals(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> bins [[texture(1)]],
    metal::texture2d<float, metal::access::read> within [[texture(2)]]) {
    const uint2 position = grid_position();
    const uint2 last = uint2(bins.get_width() - 1U, position.y * output.get_width() + position.x);
    output.write(within.read(last) + bins.read(last), position);
}

[[kernel]] void ramp_gradient(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> bins [[texture(1)]],
    metal::texture2d<float, metal::access::read> within [[texture(2)]],
    metal::texture2d<float, metal::access::read> totals [[texture(3)]],
    metal::texture2d<float, metal::access::read> groups [[texture(4)]],
    constant Ramp_gradient& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto frame = transform(parameters.frame);
    const float3 gradient = gradient_parameter(parameters.kind, frame * float3(float2(position), 1.0F), float2(parameters.extent));
    const float footprint = metal::all(metal::isfinite(gradient.yz)) ? metal::length(float2(metal::dot(gradient.yz, frame[0]), metal::dot(gradient.yz, frame[1]))) : INFINITY;
    const auto segment = ramp_segment(bins, within, totals, groups);
    const auto wrap = parameters.kind == gradient_kind_code_angular ? metal_wrap_mode_code_periodic : metal_wrap_mode_code_clamp;
    output.write(ramp_mean(bins, segment, float2(gradient.x, footprint), wrap), position);
}

[[kernel]] void stripe_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> bins [[texture(1)]],
    metal::texture2d<float, metal::access::read> within [[texture(2)]],
    metal::texture2d<float, metal::access::read> totals [[texture(3)]],
    metal::texture2d<float, metal::access::read> groups [[texture(4)]],
    constant Stripe_layer& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto frame = transform(parameters.frame);
    const float2 point = frame * float3(float2(position), 1.0F);
    const float2 bend = float2(parameters.bend);
    const float2 direction = float2(metal::select(-bend.y, bend.y, point.x >= 0.0F), bend.x);
    const float radius = metal::fast::length(point);
    const float travel = metal::mix(metal::dot(point, direction), radius, parameters.radial);
    const float2 gradient = metal::mix(direction, radius > 0.0F ? point / radius : direction, parameters.radial);
    const float at = metal::fract(travel / parameters.wavelength) + parameters.start;
    const float width = metal::length(float2(metal::dot(gradient, frame[0]), metal::dot(gradient, frame[1]))) / parameters.wavelength;
    output.write(ramp_mean(bins, ramp_segment(bins, within, totals, groups), float2(at, width), metal_wrap_mode_code_periodic), position);
}

[[kernel]] void corner_colors(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> colors [[texture(1)]], constant float& ease [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 uv = (float2(position) + 0.5F) / float2(texture_extent(output));
    const auto color = [&](const uint index) { return colors.read(uint2(index, 0U)); };
    output.write(corner_shade(uv, ease, color(0U), color(1U), color(2U), color(3U)), position);
}

[[kernel]] void color_field_layer(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> points [[texture(1)]], constant Color_field_layer& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const auto site = [&](const uint index) { return points.read(uint2(2U * index, 0U)).xy; };
    const auto color = [&](const uint index) { return points.read(uint2(2U * index + 1U, 0U)); };
    const float2 phase = unit_draws(int4(0), seeded(parameters.seed)).xy;
    const float noise = parameters.grain * (ign_dither(float2(position) + phase) - 0.5F) / 255.0F;
    const float4 painted =
        color_field_shade((float2(position) + 0.5F) / extent, extent / metal::min(extent.x, extent.y), parameters.falloff, parameters.hue, noise, points.get_width() / 2U, site, color);
    output.write(premultiply(painted), position);
}

[[kernel]] void grid_layer(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> colors [[texture(1)]], constant Grid_layer& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto color = [&](const uint index) { return colors.read(uint2(index, 0U)); };
    output.write(grid_shade(parameters, color(0U), color(1U), color(2U), transform(parameters.frame) * float3(float2(position), 1.0F)), position);
}
