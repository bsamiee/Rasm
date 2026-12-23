#include <metal_stdlib>

#include "graphics/imaging/grid.h"
#include "graphics/imaging/procedural/patterns.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/sampling.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Ramp_integral {
    metal_table_texture bins;
    metal_table_texture within;
    metal_table_texture totals;
    metal_table_texture groups;

    auto segment(const float low, const float high) const -> float4 {
        const uint first = uint(low);
        const uint last = uint(high);
        const uint left = first / bins.get_width();
        const uint right = last / bins.get_width();
        const uint width = groups.get_width();
        const auto block = [&](const uint row, const float4 sum) {
            const uint first_block = metal::max(left, row * width);
            const uint last_block = metal::min(right, (row + 1U) * width) - 1U;
            return sum + (table_entry(groups, last_block) - table_entry(groups, first_block)) + table_entry(totals, first_block);
        };
        const auto endpoint = [&](const uint bin, const float coordinate) {
            return bin == table_size(bins) ? float4(0.0F) : metal::fma(table_entry(bins, bin), float4(coordinate - float(bin)), table_entry(within, bin));
        };
        const float4 endpoints = endpoint(last, high) - endpoint(first, low);
        return left < right ? fold(left / width, (right - 1U) / width + 1U, 1U, endpoints, block) : endpoints;
    }

    auto average(const float phase, const float span, const metal_wrap_mode_code wrap) const -> float4 {
        const int count = int(table_size(bins));
        const float bins_per_cycle = float(count);
        const float width = span * bins_per_cycle;
        const bool periodic = wrap == metal_wrap_mode_code_periodic;
        const auto entry = [&](const int index) { return table_entry(bins, uint(wrapped_index(wrap, index, count))); };
        const auto narrow = [&] {
            const float site = (periodic ? metal::fract(phase) : phase) * bins_per_cycle;
            const float confined = metal::clamp(site, -1.0F, bins_per_cycle);
            const int bin = int(metal::floor(confined));
            const float fraction = confined - float(bin);
            const float distance = metal::min(fraction, 1.0F - fraction);
            const float edge = width > 0.0F ? metal::saturate(0.5F - distance / width) : 0.0F;
            return edge > 0.0F ? metal::mix(entry(bin), entry(bin + (fraction < 0.5F ? -1 : 1)), edge) : entry(bin);
        };
        const auto repeated = [&] {
            const float rest = metal::isfinite(span) ? metal::fract(span) : 0.0F;
            const auto partial = [&] {
                const float start = metal::fract(metal::fract(phase) - metal::fract(0.5F * span));
                const float stop = start + rest;
                return (segment(start * bins_per_cycle, metal::min(stop, 1.0F) * bins_per_cycle) + segment(0.0F, metal::max(stop - 1.0F, 0.0F) * bins_per_cycle)) / width;
            };
            const float4 whole = span >= 1.0F ? ((1.0F - rest / span) / bins_per_cycle) * segment(0.0F, bins_per_cycle) : float4(0.0F);
            return rest > 0.0F ? whole + partial() : whole;
        };
        const auto extended = [&] {
            const float2 outside = metal::saturate(0.5F - float2(phase, 1.0F - phase) / span);
            const float2 window = metal::saturate(phase + span * float2(-0.5F, 0.5F)) * bins_per_cycle;
            return entry(0) * outside.x + entry(count - 1) * outside.y + segment(window.x, window.y) / width;
        };
        return width <= 1.0F ? narrow() : periodic ? repeated() : extended();
    }

    auto average(const float phase, const float2 span, const metal_wrap_mode_code wrap) const -> float4 {
        const float across = metal::max(span.x, span.y);
        const float along = metal::min(span.x, span.y) * (0.5F * metal::rsqrt(3.0F));
        return along > 0.0F ? 0.5F * (average(phase - along, across, wrap) + average(phase + along, across, wrap)) : average(phase, across, wrap);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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

inline auto projected_width(const metal::float3x2 frame, const float2 gradient) -> float2 {
    return present(gradient) ? metal::abs(float2(metal::dot(gradient, frame[0]), metal::dot(gradient, frame[1]))) : float2(INFINITY, 0.0F);
}

inline auto ramp_average(const Ramp_integral ramp, constant Ramp_gradient& parameters, const metal::float3x2 frame, const float2 point) -> float4 {
    const float3 gradient = gradient_parameter(parameters.kind, point, float2(parameters.extent));
    const auto wrap = parameters.kind == gradient_kind_code_angular ? metal_wrap_mode_code_periodic : metal_wrap_mode_code_clamp;
    return ramp.average(gradient.x, projected_width(frame, gradient.yz), wrap);
}

inline auto ramp_average(const Ramp_integral ramp, constant Stripe_layer& parameters, const metal::float3x2 frame, const float2 point) -> float4 {
    const float2 bend = float2(parameters.bend);
    const float2 direction = float2(metal::select(-bend.y, bend.y, point.x >= 0.0F), bend.x);
    const float radius = metal::fast::length(point);
    const float travel = metal::mix(metal::dot(point, direction), radius, parameters.radial);
    const float2 gradient = metal::mix(direction, radius > 0.0F ? point / radius : direction, parameters.radial);
    const float at = coordinate_remainder(travel, parameters.wavelength) / parameters.wavelength + metal::fract(parameters.start);
    return ramp.average(at, projected_width(frame, gradient) / parameters.wavelength, metal_wrap_mode_code_periodic);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void ramp_bins(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> colors [[texture(1)]], constant Ramp_bins& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float index = float(position.y * output.get_width() + position.x);
    const float count = float(output.get_width() * output.get_height());
    const auto color = [&](const float level) { return premultiply(ramp_sample(colors, 0U, colors.get_width(), parameters.offset, level)); };
    const auto square = [&] {
        const float high = metal::saturate(metal::fma(parameters.duty, count, (index - count) + 1.0F));
        return metal::mix(color(0.0F), color(1.0F), high);
    };
    output.write(parameters.profile == metal_wave_profile_code_square ? square() : color(wave_level(parameters.profile, (index + 0.5F) / count)), position);
}

[[kernel]] void ramp_totals(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> bins [[texture(1)]],
    metal::texture2d<float, metal::access::read> within [[texture(2)]]) {
    const uint2 position = grid_position();
    const uint2 last = uint2(bins.get_width() - 1U, position.y * output.get_width() + position.x);
    output.write(within.read(last) + bins.read(last), position);
}

template <typename Parameters>
[[kernel]] void ramp_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> bins [[texture(1)]],
    metal::texture2d<float, metal::access::read> within [[texture(2)]],
    metal::texture2d<float, metal::access::read> totals [[texture(3)]],
    metal::texture2d<float, metal::access::read> groups [[texture(4)]],
    constant Parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto frame = transform(parameters.frame);
    output.write(ramp_average(Ramp_integral{bins, within, totals, groups}, parameters, frame, frame * float3(float2(position), 1.0F)), position);
}

INSTANTIATE_KERNEL("ramp_gradient", ramp_layer, Ramp_gradient);
INSTANTIATE_KERNEL("stripe_layer", ramp_layer, Stripe_layer);

[[kernel]] void corner_colors(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> colors [[texture(1)]], constant float& ease [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 uv = shading::sample_position(position) / float2(texture_extent(output));
    const float2 t = metal::mix(uv, smootherstep(uv), ease);
    const auto color = [&](const uint index) { return premultiply(colors.read(uint2(index, 0U))); };
    output.write(metal::mix(metal::mix(color(0U), color(1U), t.x), metal::mix(color(3U), color(2U), t.x), t.y), position);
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
