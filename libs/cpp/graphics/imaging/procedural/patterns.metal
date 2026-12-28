#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "patterns.h"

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
        const uint top = left / width;
        const uint rows = left < right ? (right - 1U) / width + 1U - top : 0U;
        return fold(Steps<grid_longest_side>(metal::min(rows, groups.get_height())), endpoints, [&](const uint index, const float4 sum) { return block(top + index, sum); });
    }

    auto average(const float phase, const float span, const metal_wrap_mode_code wrap) const -> float4 {
        const int count = int(table_size(bins));
        const float cycle = float(count);
        const float width = span * cycle;
        const bool periodic = wrap == metal_wrap_mode_code_periodic;
        const auto entry = [&](const int index) { return table_entry(bins, uint(wrapped_index(wrap, index, count))); };
        const auto narrow = [&] {
            const float site = metal::clamp((periodic ? metal::fract(phase) : phase) * cycle, -1.0F, cycle);
            const int bin = int(metal::floor(site));
            const float fraction = site - float(bin);
            const float edge = width > 0.0F ? metal::saturate(0.5F - metal::min(fraction, 1.0F - fraction) / width) : 0.0F;
            return edge > 0.0F ? metal::mix(entry(bin), entry(bin + (fraction < 0.5F ? -1 : 1)), edge) : entry(bin);
        };
        const auto repeated = [&] {
            const float rest = metal::isfinite(span) ? metal::fract(span) : 0.0F;
            const auto partial = [&] {
                const float start = metal::fract(metal::fract(phase) - metal::fract(0.5F * span));
                const float stop = start + rest;
                return (segment(start * cycle, metal::min(stop, 1.0F) * cycle) + segment(0.0F, metal::max(stop - 1.0F, 0.0F) * cycle)) / width;
            };
            const float4 whole = span >= 1.0F ? ((1.0F - rest / span) / cycle) * segment(0.0F, cycle) : float4(0.0F);
            return rest > 0.0F ? whole + partial() : whole;
        };
        const auto extended = [&] {
            const float2 outside = metal::saturate(0.5F - float2(phase, 1.0F - phase) / span);
            const float2 window = metal::saturate(phase + span * float2(-0.5F, 0.5F)) * cycle;
            return entry(0) * outside.x + entry(count - 1) * outside.y + segment(window.x, window.y) / width;
        };
        return width <= 1.0F ? narrow() : periodic ? repeated() : extended();
    }

    auto operator()(const Dual<2> phase, const metal::float2x2 pixel, const metal_wrap_mode_code wrap) const -> float4 {
        constexpr float gauss_tap = 0.28867513F;
        const float2 widths = metal::abs(phase.slope * pixel);
        const float2 spans = present(widths) ? widths : float2(INFINITY, 0.0F);
        const float across = metal::max(spans.x, spans.y);
        const float along = metal::min(spans.x, spans.y) * gauss_tap;
        return along > 0.0F ? 0.5F * (average(phase.value - along, across, wrap) + average(phase.value + along, across, wrap)) : average(phase.value, across, wrap);
    }
};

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
    const Parameters layer = parameters;
    const auto frame = transform(layer.frame);
    const auto at = placed(frame * float3(shading::sample_position(position), 1.0F)).at;
    output.write(Ramp_integral{bins, within, totals, groups}(layer(at[0], at[1]), metal::float2x2(frame[0], frame[1]), layer.wrap()), position);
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
    const auto color = [&](const uint index) {
        const float4 polar = points.read(uint2(2U * index + 1U, 0U));
        return float4(polar.x, polar.y * bearing(polar.z), polar.w);
    };
    const float noise = parameters.grain * (sample_sequence(position, 0U, seeded(parameters.seed))(0U).square.x - 0.5F) / float(UCHAR_MAX);
    const float4 painted =
        color_field_shade(shading::sample_position(position) / extent, extent / metal::min(extent.x, extent.y), parameters.falloff, parameters.hue, noise, points.get_width() / 2U, site, color);
    output.write(premultiply(painted), position);
}

[[kernel]] void grid_layer(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> colors [[texture(1)]], constant Grid_layer& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto color = [&](const uint index) { return colors.read(uint2(index, 0U)); };
    output.write(grid_shade(parameters, color(0U), color(1U), color(2U), transform(parameters.frame) * float3(shading::sample_position(position), 1.0F)), position);
}
