#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/field.h"
#include "graphics/effects/materials/profiles.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Fabric {
    struct Yarns {
        Surface_material surface;
        float2 areas;
        float2 dye;
        float2 roughness;
        metal::float2x2 orientation;
        metal::float2x2 slope;
    };

    shader_fabric record;

    auto crossing(const float2 cell) const -> float {
        constexpr uint bits = metal::numeric_limits<uint32_t>::digits;
        const uint index = cell_index(cell.y, record.rows) * record.columns + cell_index(cell.x, record.columns);
        return float(metal::extract_bits(record.warp_on_top[index / bits], index % bits, 1U));
    }

    template <typename Measure>
    auto gather(const float2 first, const uint2 count, const float2 widths, const Measure measure) const -> metal::float3x3 {
        const auto cell = [&](const uint index, const metal::float3x3 held) {
            const float2 offset(index % count.x, index / count.x);
            const float over = crossing(first + offset);
            const auto area = measure(offset, float2(1.0F));
            const auto warp = widths.x == 1.0F ? area : measure(offset, float2(widths.x, 1.0F));
            const auto weft = widths.y == 1.0F ? area : measure(offset, float2(1.0F, widths.y));
            const auto overlap = widths.x == 1.0F ? weft : widths.y == 1.0F ? warp : measure(offset, widths);
            return held + metal::float3x3(warp[0] - (1.0F - over) * overlap[0], weft[1] - over * overlap[1], float3(over * area[0].x, 0.0F, 0.0F));
        };
        return fold(0U, count.x * count.y, 1U, metal::float3x3(0.0F), cell);
    }

    auto distribution(const Chart_footprint footprint, const float2 widths) const -> metal::float3x3 {
        const float2 repeat(record.columns, record.rows);
        const auto rectangular = [&] {
#pragma METAL fp math_mode(safe)
            const float2 span = footprint.span();
            const float2 start = metal::fract(footprint.center) - metal::fmod(0.5F * span, repeat);
            const float2 offset = metal::floor(start);
            const float2 remaining = metal::fmod(span, repeat);
            const float2 cycles = metal::floor(span / repeat);
            const uint2 count = uint2(metal::clamp(metal::ceil(start + span) - offset, float2(1.0F), repeat));
            const auto measure = [&](const float2 cell, const float2 width) {
                const float2 inset = 0.5F * (1.0F - width);
                const auto clipped = [&](const float2 shift) {
                    const float2 edge = offset + shift;
                    const float2 a = metal::clamp(edge + inset - start, float2(0.0F), remaining);
                    const float2 b = metal::clamp(edge + 1.0F - inset - start, float2(0.0F), remaining);
                    const float2 length = b - a;
                    const float2 mid = start - edge - 0.5F + 0.5F * (a + b);
                    return metal::float3x2(length, length * mid, length * (mid * mid + length * length / 12.0F));
                };
                const auto part = clipped(cell) + clipped(cell + repeat);
                const float2 value = start - (offset + cell) - 0.5F;
                const float2 point = float2((value >= -0.5F * width) & (value < 0.5F * width));
                const float2 area = safe_div(cycles * width + part[0], span, point);
                const float2 first = safe_div(part[1], span, point * value);
                const float2 second = safe_div(cycles * width * width * width / 12.0F + part[2], span, point * value * value);
                return metal::float2x3(area.y * float3(area.x, first.x, second.x), area.x * float3(area.y, first.y, second.y));
            };
            return gather(metal::floor(footprint.center) + offset, count, widths, measure);
        };
        const auto oblique = [&] {
#pragma METAL fp math_mode(safe)
            const float2 reach = 0.5F * footprint.span();
            const bool horizontal = reach.x >= reach.y;
            const float2 center = horizontal ? footprint.center : footprint.center.yx;
            const float2 dx = horizontal ? footprint.dx : footprint.dx.yx;
            const float2 dy = horizontal ? footprint.dy : footprint.dy.yx;
            const float2 axis = metal::abs(dx.x) >= metal::abs(dy.x) ? dx : dy;
            const float run = metal::max(reach.x, reach.y);
            const float slope = axis.y / axis.x;
            const float padding = 0.5F * metal::abs(wedge(dx, dy) / axis.x);
            const float start = metal::floor(center.x - run);
            const auto strip = [&](const uint index, const metal::float3x3 held) {
                const float x = start + float(index);
                const float2 range = center.y + slope * metal::clamp(x + float2(0.0F, 1.0F) - center.x, -run, run);
                const float y = metal::floor(metal::min(range.x, range.y) - padding);
                const uint rows = uint(metal::max(1.0F, metal::ceil(metal::max(range.x, range.y) + padding) - y));
                const float2 first = horizontal ? float2(x, y) : float2(y, x);
                const auto measure = [&](const float2 cell, const float2 width) {
                    return Chart_footprint{footprint.center - first - cell - 0.5F, footprint.dx, footprint.dy}.moments(-0.5F * width, 0.5F * width);
                };
                return held + gather(first, horizontal ? uint2(1U, rows) : uint2(rows, 1U), widths, measure);
            };
            return fold(0U, uint(metal::max(1.0F, metal::ceil(center.x + run) - start)), 1U, metal::float3x3(0.0F), strip);
        };
        const float2 resolved = detail_weight(0.25F * footprint.span() / repeat);
        const auto broad = [&] {
            const auto mean = [&] {
                const float2 area = widths - widths.x * widths.y * float2(1.0F - record.warp_share, record.warp_share);
                const float2 square = area * widths * widths / 12.0F;
                return metal::float3x3(float3(area.x, 0.0F, square.x), float3(area.y, 0.0F, square.y), float3(record.warp_share, 0.0F, 0.0F));
            };
            return crossfade(metal::max(resolved.x, resolved.y), rectangular, mean);
        };
        return footprint.rectangular() ? rectangular() : crossfade(metal::min(resolved.x, resolved.y), oblique, broad);
    }

    auto evaluate(const Material_field field, const Surface_location at) const -> Yarns {
        const Chart_footprint footprint{at.point.xy * record.threads, at.dx.xy * record.threads, at.dy.xy * record.threads};
        const float2 p = footprint.center;
        const float2 span = footprint.span();
        const float2 local = metal::fract(p) - 0.5F;
        const float2 widths = metal::select(float2(1.0F), metal::saturate(record.yarn_widths), record.yarn_widths > 0.0F);
        const float2 phase = metal::fmod(p, float2(record.columns, record.rows));
        const metal::float3x3 sample = distribution({phase, footprint.dx, footprint.dy}, widths);
        const float2 areas = metal::saturate(float2(sample[0].x, sample[1].x));
        const float2 visible = areas * float2(record.warp.a, record.weft.a);
        const float2 weights = safe_div(visible, float2(visible.x + visible.y));
        const float2 mean = metal::clamp(2.0F * safe_div(float2(sample[0].y, sample[1].y), areas * widths), -1.0F, 1.0F);
        const float2 square = metal::clamp(4.0F * safe_div(float2(sample[0].z, sample[1].z), areas * widths * widths), mean * mean, 1.0F);
        const float share = metal::saturate(sample[2].x);
        const float crimp = metal::saturate(record.crimp);
        const float2 sign(1.0F, -1.0F);
        const float2 crimp_resolution = 1.0F - metal::smoothstep(float2(0.25F), float2(1.5F), span.yx);
        const float2 cell = metal::floor(phase);
        const float over = crossing(cell);
        const float2 neighbor(crossing(cell + float2(0.0F, metal::sign(local.y))), crossing(cell + float2(metal::sign(local.x), 0.0F)));
        const float2 change = neighbor - over;
        const float2 middle = over + change * (0.5F - 0.5F * metal::cospi(local.yx));
        const float2 bend = metal::mix(float2(share), middle, crimp_resolution);
        const float2 lift = 1.0F + crimp * (2.0F * bend - 1.0F) * sign;
        const float2 section = (1.0F - square) * lift;
        const float2 slub_frequency(3.0F, 0.42F);
        const float spin_frequency = 0.775F + metal::abs(record.twist) * M_1_PI_F;
        const float2 spin_phase = float2(period_product(spin_frequency, p.y), period_product(spin_frequency, p.x)) + M_1_PI_F * metal::asin(mean);
        const auto turn_span = [&](const float2 step) {
            const float2 cross = step / widths;
            const float2 low = metal::asin(metal::clamp(mean - cross, -1.0F, 1.0F));
            const float2 high = metal::asin(metal::clamp(mean + cross, -1.0F, 1.0F));
            return metal::abs(spin_frequency * step.yx + (high - low) * M_1_PI_F);
        };
        const float2 step_x = turn_span(footprint.dx);
        const float2 step_y = turn_span(footprint.dy);
        const float2 response = detail_sinc(step_x) * detail_sinc(step_y);
        const float2 turn = record.twist * metal::sinpi(2.0F * spin_phase);
        const float2 chord = 2.0F / (1.0F + turn * turn);
        const float2 turn_cos = metal::mix(float2(2.0F * metal::rsqrt(1.0F + record.twist * record.twist) - 1.0F), chord - 1.0F, detail_sinc(2.0F * step_x) * detail_sinc(2.0F * step_y));
        const float2 turn_sin = turn * chord * response;
        const metal::float2x2 directions(float2(-turn_cos.x, turn_sin.x), float2(turn_cos.y, turn_sin.y));
        const float variation = metal::saturate(crimp + metal::abs(record.twist));
        const auto slub = [&](const float2 frequency, const uint lane) {
            const float resolved = detail_weight(planar_width(at, record.threads * frequency));
            return resolved > 0.0F && variation > 0.0F ? resolved * gradient_noise_slope(p * frequency, branch(field.finish.seed, lane)).xyw : float3(0.0F);
        };
        const float3 warp = slub(slub_frequency, 0U);
        const float3 weft = slub(slub_frequency.yx, 1U);
        const float2 grain(warp.z, weft.z);
        const float2 fiber = variation * grain + 0.25F * turn * response;
        const float2 dye = metal::max(0.0F, 1.0F + 0.06F * fiber);
        const float2 amplitude = record.thread_height * (1.0F + 0.09F * fiber);
        const float2 max_slope = 4.0F * amplitude * lift * record.threads / widths;
        const float2 across = -max_slope * mean;
        const float2 longitudinal = amplitude * (1.0F - square) * (crimp * M_PI_F * sign * change * metal::sinpi(local.yx) * crimp_resolution * record.threads.yx);
        const float2 spin_height = (0.045F * record.thread_height * record.twist) * section;
        const float2 spin_long = (M_PI_F * spin_frequency) * record.threads.yx * spin_height;
        const float2 spin_across = safe_div(2.0F * record.threads * spin_height, widths * metal::sqrt(1.0F - mean * mean));
        const float2 spin_slope = metal::cospi(2.0F * spin_phase) * response;
        const float2 slub_slope = 0.09F * record.thread_height * variation * section;
        const metal::float2x2 slope(float2(across.x + spin_across.x * spin_slope.x, longitudinal.x + spin_long.x * spin_slope.x) + slub_slope.x * warp.xy * slub_frequency * record.threads,
            float2(longitudinal.y + spin_long.y * spin_slope.y, across.y + spin_across.y * spin_slope.y) + slub_slope.y * weft.xy * slub_frequency.yx * record.threads);
        const float2 variance = max_slope * max_slope * (square - mean * mean) + 0.5F * (spin_long * spin_long + spin_across * spin_across) * (1.0F - response * response);
        const float2 intrinsic = field.finish.surface.roughness * (1.0F + 0.15F * fiber);
        const float2 fitted = roughness_variance(intrinsic) + variance;
        const float4 warp_color = premultiply(record.warp * float4(float3(dye.x), 1.0F), areas.x);
        const float4 weft_color = premultiply(record.weft * float4(float3(dye.y), 1.0F), areas.y);
        const float height = metal::dot(areas, amplitude * section);
        const float spread = weights.x * weights.y * metal::length_squared(slope[0] - slope[1]);
        const auto surface = field.built(unpremultiply(warp_color + weft_color), height, variance_roughness(metal::dot(weights, fitted) + spread))
                                 .marked(float4(share, areas, metal::dot(weights, grain)))
                                 .oriented(directions * weights, float(visible.x + visible.y > 0.0F))
                                 .sloped(float3(slope * areas, 0.0F));
        return {surface, areas, dye, variance_roughness(fitted), directions, slope};
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material { return evaluate(field, at).surface; }
};

#endif
