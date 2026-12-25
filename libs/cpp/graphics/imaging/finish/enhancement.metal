#include <metal_stdlib>

#include "graphics/imaging/finish/enhancement.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler half_step(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr constant uint airlight_side = 32U;

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto guide_level(const float4 color, const packed_float3 weights) -> float { return metal::dot(float3(weights), unpremultiply_translucent(color).rgb); }

auto field_at(const metal::texture2d_array<float, metal::access::sample> fields, const float2 at, const float level, const Local_tone tone, const uint first) -> float2 {
    const uint last = enhancement::reference_count(tone) - 1U;
    const float place = metal::clamp((level - tone.first_reference) / tone.reference_spacing, 0.0F, float(last));
    const uint low = metal::min(uint(place), last - 1U);
    const float4 near = fields.sample(half_step, at, first + low / 2U);
    return low % 2U == 0U ? metal::mix(near.xy, near.zw, place - float(low)) : metal::mix(near.zw, fields.sample(half_step, at, first + low / 2U + 1U).xy, place - float(low));
}

auto local_change(const metal::texture2d_array<float, metal::access::sample> fields, const float2 at, const float level, const Local_tone tone) -> float2 {
    return field_at(fields, at, level, tone, 1U) / metal::max(fields.sample(half_step, at, 0U).y, FLT_MIN);
}

auto air_toward(const metal::texture2d<float, metal::access::sample> measured, const float2 uv, const Local_tone tone) -> float3 {
    return tone.measured_air != 0U ? cubic_bspline(measured, uv).rgb : float3(tone.haze.air);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [GUIDED_FILTER]

[[kernel]] void guided_moments(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> input [[texture(1)]],
    metal::texture2d<float> guide [[texture(2)]],
    constant Guided_moments& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 extent(output.get_width(), parameters.rows);
    const uint2 source = texture_extent(input);
    const bool external = parameters.external_guide != 0U;
    const uint2 guidance = external ? texture_extent(guide) : source;
    const auto moments = [&](const uint2 at, const uint2 guided) {
        const float4 color = input.read(at);
        const float level = guide_level(external ? guide.read(guided) : color, parameters.luminance);
        return metal::float3x4(color, color * level, float4(level, level * level, 0.0F, 0.0F));
    };
    const auto averaged = [&] {
        const auto gathered = [&](const metal::float3x4 sum, const uint2 at, const uint2 guided, const float area) { return sum + moments(at, guided) * area; };
        return enhancement::footprint(position, extent, source, guidance, metal::float3x4(0.0F), gathered);
    };
    each(Steps<1U>(uint(position.y < parameters.rows)), [&](const uint) {
        const metal::float3x4 mean = metal::all(source == extent && guidance == extent) ? moments(position, position) : averaged();
        return each(Steps<4U>(parameters.channels), [&](const uint band) {
            output.write(float4(mean[2].x, mean[0][band], mean[1][band], mean[2].y), position + uint2(0U, band * parameters.rows));
        });
    });
}

[[kernel]] void guided_average(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> input [[texture(1)]],
    constant Guided_average& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const bool column = parameters.column != 0U;
    const uint length = column ? metal::max(parameters.rows, 1U) : input.get_width();
    const uint index = column ? position.y % length : position.x;
    const uint before = metal::min(parameters.radius, index);
    const uint after = metal::min(parameters.radius, length - 1U - index);
    const uint span = before + after + 1U;
    const auto tap = [&](const float offset) { return input.sample(half_step, shading::sample_position(position) + (column ? float2(0.0F, offset) : float2(offset, 0.0F))); };
    const auto averaged = [&] {
        const float start = -float(before);
        const float4 borders = float(parameters.radius - before) * tap(start) + float(parameters.radius - after + span % 2U) * tap(float(after));
        const float4 sum = fold(Steps<enhancement::widest_side / 2U>(span / 2U), borders, [&](const uint pair, const float4 held) { return held + 2.0F * tap(start + 0.5F + 2.0F * float(pair)); });
        return sum / (2.0F * float(parameters.radius) + 1.0F);
    };
    const float4 mean = span > 1U ? averaged() : input.read(position);
    const auto fitted = [&] {
        const float variance = metal::max(0.0F, metal::fma(-mean.x, mean.x, mean.w));
        const float slope = metal::fma(-mean.x, mean.y, mean.z) / (variance + parameters.tolerance);
        return float4(slope, metal::fma(-slope, mean.x, mean.y), 0.0F, 0.0F);
    };
    output.write(parameters.tolerance > 0.0F ? fitted() : mean, position);
}

[[kernel]] void guided_reconstruction(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> guide [[texture(1)]],
    metal::texture2d<float> fitted [[texture(2)]],
    constant Guided_reconstruction& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(output);
    const uint2 guidance = texture_extent(guide);
    const float2 uv = shading::sample_position(position) / float2(extent);
    const float4 guided = metal::all(guidance == extent) ? guide.read(position) : bilinear(guide, uv * float2(guidance), metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp);
    const float level = guide_level(guided, parameters.luminance);
    const float rows = float(parameters.rows);
    const float row = metal::clamp(uv.y * rows, 0.5F, rows - 0.5F);
    const auto channel = [&](const uint band) {
        const float2 model = fitted.sample(half_step, float2(uv.x * float(fitted.get_width()), row + float(band) * rows)).xy;
        return metal::fma(model.x, level, model.y);
    };
    const auto color = [&] {
        const float alpha = channel(3U);
        const float share = 1.0F / metal::max(alpha, 1.0F);
        return alpha > 0.0F ? float4(float3(channel(0U), channel(1U), channel(2U)) * share, metal::min(alpha, 1.0F)) : float4(0.0F);
    };
    output.write(parameters.channels == 1U ? float4(channel(0U), 0.0F, 0.0F, 1.0F) : color(), position);
}

// --- [DEHAZING]

[[kernel, required_threads_per_threadgroup(airlight_side, airlight_side, 1U)]] void airlight(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> input [[texture(1)]],
    constant Airlight& parameters [[buffer(0)]],
    const uint2 cell [[thread_position_in_threadgroup]],
    const uint index [[thread_index_in_threadgroup]]) {
    constexpr uint cells = airlight_side * airlight_side;
    constexpr uint taps = 8U;
    threadgroup float4 lights[cells];
    const float2 extent = float2(texture_extent(input));
    const float2 stride = extent / float(airlight_side * taps);
    struct Cell {
        float4 light;
        float2 stops;
        float veil;
    };
    const Cell seen = fold(Steps<taps * taps>(), Cell{float4(0.0F), float2(0.0F), INFINITY}, [&](const uint tap, const Cell held) {
        const float4 color = unpremultiply(input.sample(half_step, shading::sample_position(cell * taps + uint2(tap % taps, tap / taps)) * stride));
        const bool usable = color.a > 0.0F && metal::max3(color.r, color.g, color.b) < parameters.clipping;
        const float stop = metal::log2(metal::max(color.r + color.g + color.b, FLT_MIN));
        return usable ? Cell{held.light + float4(color.rgb, 1.0F), held.stops + float2(stop, stop * stop), metal::min(held.veil, metal::min3(color.r, color.g, color.b))} : held;
    });
    const auto placed = [&] {
        const float2 stops = seen.stops / seen.light.a;
        const float texture = metal::max(metal::fma(-stops.x, stops.x, stops.y), 0.0F) / (parameters.smoothness * parameters.smoothness);
        return float4(seen.light.rgb / seen.light.a, metal::fma(parameters.selectivity, metal::log2(metal::max(seen.veil, FLT_MIN)), -0.5F * M_LOG2E_F * texture));
    };
    lights[index] = seen.light.a > 0.0F ? placed() : float4(0.0F, 0.0F, 0.0F, -INFINITY);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const float2 reach = extent / (metal::min(extent.x, extent.y) * parameters.spread * float(airlight_side));
    struct Direction {
        float4 light;
        float peak;
    };
    const Direction air = fold(Steps<cells>(), Direction{float4(0.0F), -INFINITY}, [&](const uint other, const Direction held) {
        const float4 light = lights[other];
        const float2 offset = (float2(uint2(other % airlight_side, other / airlight_side)) - float2(cell)) * reach;
        const float score = light.a - 2.0F * metal::log2(1.0F + metal::length_squared(offset));
        const float peak = metal::max(held.peak, score);
        const auto joined = [&] { return held.light * metal::exp2(held.peak - peak) + float4(light.rgb, 1.0F) * metal::exp2(score - peak); };
        return Direction{metal::isfinite(peak) ? joined() : held.light, peak};
    });
    output.write(float4(air.light.a > 0.0F ? air.light.rgb / air.light.a : float3(1.0F), 1.0F), cell);
}

[[kernel]] void depth_haze(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> depth [[texture(1)]],
    metal::texture2d<float, metal::access::read> picture [[texture(2)]],
    constant Depth_haze& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float distance = depth.read(position).r;
    const auto veiled = [&] {
        const float passed = enhancement::least_transmission(unpremultiply_translucent(picture.read(position)).rgb, float3(parameters.air));
        return metal::min(optical_coverage(distance * parameters.density), 1.0F - passed);
    };
    output.write(float4(surface_depth(distance) ? metal::max(veiled(), 0.0F) : 0.0F, 0.0F, 0.0F, 1.0F), position);
}

[[kernel]] void remove_haze(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> veil [[texture(2)]],
    constant Haze& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(enhancement::dehazed(input.read(position), 1.0F - metal::saturate(veil.read(position).r), parameters), position);
}

// --- [PYRAMIDS]

[[kernel]] void image_pyramid(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(enhancement::pyramid_reduced(input, texture_extent(output), position, enhancement::Pyramid_reduction::average), position);
}

// --- [LOCAL_TONE]

[[kernel]] void local_tone_fields(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::sample> air [[texture(2)]],
    constant Local_tone& parameters [[buffer(0)]]) {
    constexpr float4 across(0.125F, 0.375F, 0.375F, 0.125F);
    const uint2 position = grid_position();
    const Local_tone tone = parameters;
    const bool hazy = tone.haze.strength != 0.0F;
    const float3 light = hazy ? air_toward(air, 2.0F * shading::sample_position(position) / float2(texture_extent(picture)), tone) : float3(1.0F);
    const auto placed = [&](const float4 stored) {
        const float4 color = unpremultiply_translucent(stored);
        const float passed = hazy ? metal::powr(enhancement::least_transmission(color.rgb, light), tone.veil_power) : 0.0F;
        return float3(enhancement::light_level(color.rgb, tone), metal::saturate(color.a), passed);
    };
    const auto row = [&](const int y, const float weight) {
        const auto [a, b] = clamped_pair<2, 1>(picture, int2(2U * position), int2(-1, y));
        const auto [c, d] = clamped_pair<2, 1>(picture, int2(2U * position), int2(1, y));
        const metal::float3x4 taps = metal::transpose(metal::float4x3(placed(a), placed(b), placed(c), placed(d)));
        return metal::float3x4(taps[0], taps[1] * across * weight, taps[2]);
    };
    const metal::float3x4 window[] = {row(-1, across.x), row(0, across.y), row(1, across.z), row(2, across.w)};
    const auto summed = [&](const auto value) { return value(window[0]) + value(window[1]) + value(window[2]) + value(window[3]); };
    const float4 whole(1.0F);
    output.write(float4(summed([&](const metal::float3x4 taps) { return float2(metal::dot(taps[0], taps[1]), metal::dot(taps[1], whole)); }), 0.0F, 0.0F), position, 0U);
    const auto filtered = [&](const uint index) {
        const float reference = enhancement::reference_level(index, tone);
        return summed([&](const metal::float3x4 taps) {
            const auto field = enhancement::remapped(taps[0], reference, tone);
            const float4 near = taps[1] * field.nearness;
            return float4(metal::dot(field.tone, taps[1]), metal::dot(field.detail, taps[1]), metal::dot(taps[2], near), metal::dot(near, whole));
        });
    };
    const uint pairs = enhancement::reference_pairs(tone);
    each(Steps<local_tone_references / 2U>(pairs), [&](const uint pair) {
        const float4 low = filtered(2U * pair);
        const float4 high = filtered(2U * pair + 1U);
        output.write(float4(low.xy, high.xy), position, 1U + pair);
        return each(Steps<1U>(uint(hazy)), [&](const uint) { output.write(float4(low.zw, high.zw), position, 1U + pairs + pair); });
    });
}

[[kernel]] void local_tone_reduce(metal::texture2d_array<float, metal::access::write> output [[texture(0)]], metal::texture2d_array<float, metal::access::sample> finer [[texture(1)]]) {
    const uint2 position = grid_position();
    each(Steps<1U + local_tone_references>(output.get_array_size()), [&](const uint slice) {
        const auto tap = [&](const float x, const float y) { return finer.sample(half_step, 2.0F * float2(position) + 1.0F + 0.75F * float2(x, y), slice); };
        output.write(0.25F * (tap(-1.0F, -1.0F) + tap(1.0F, -1.0F) + tap(-1.0F, 1.0F) + tap(1.0F, 1.0F)), position, slice);
    });
}

[[kernel]] void local_tone_collapse(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> fields [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> coarser [[texture(2)]],
    metal::texture2d<float, metal::access::sample> change [[texture(3)]],
    constant Local_tone& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Local_tone tone = parameters;
    const float2 at = shading::sample_position(position);
    const float2 mean = fields.read(position, 0U).xy;
    const auto changed = [&] {
        const float level = mean.x / mean.y;
        const float2 fine = local_change(fields, at, level, tone);
        const auto detailed = [&] {
            const float2 band = fine - local_change(coarser, 0.5F * at, level, tone);
            return change.sample(half_step, 0.5F * at).r + band.x + tone.gain * band.y;
        };
        return tone.coarsest != 0U ? fine.x : detailed();
    };
    output.write(float4(mean.y > 0.0F ? changed() : 0.0F), position);
}

[[kernel]] void local_tone(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> fields [[texture(2)]],
    metal::texture2d<float, metal::access::sample> change [[texture(3)]],
    metal::texture2d_array<float, metal::access::sample> veils [[texture(4)]],
    metal::texture2d<float, metal::access::sample> air [[texture(5)]],
    constant Local_tone& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Local_tone tone = parameters;
    const float4 color = picture.read(position);
    const auto adjusted = [&] {
        const float2 at = shading::sample_position(position);
        const float level = enhancement::light_level(unpremultiply_translucent(color).rgb, tone);
        const float2 surround = local_change(fields, 0.5F * at, level, tone);
        const float stops = change.sample(half_step, 0.5F * at).r + enhancement::tone_change(level, tone) - surround.x - tone.gain * surround.y;
        const auto cleared = [&] {
            const float2 passed = field_at(veils, metal::exp2(-float(tone.veil_level)) * at, level, tone, 1U + enhancement::reference_pairs(tone));
            const float transmission = passed.y > 0.0F ? metal::powr(metal::saturate(passed.x / passed.y), 1.0F / tone.veil_power) : 1.0F;
            const packed_float3 light(air_toward(air, at / float2(texture_extent(picture)), tone));
            return enhancement::dehazed(color, transmission, {light, tone.haze.strength, tone.haze.minimum_transmission, tone.haze.air_tolerance});
        };
        const float4 clear = tone.haze.strength != 0.0F ? cleared() : color;
        return float4(clear.rgb * metal::exp2(stops), clear.a);
    };
    output.write(color.a > 0.0F ? adjusted() : color, position);
}
