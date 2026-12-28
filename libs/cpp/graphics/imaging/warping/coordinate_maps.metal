#include <metal_stdlib>

#include "coordinate_maps.h"
#include "displacements.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/distortion.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Source_sampler {
    metal::texture2d<float, metal::access::sample> texture;
    float2 extent;

    [[gnu::noinline]] auto operator()(const Map_parameters map, const float2 point) const -> float4 {
        constexpr metal::sampler clamp(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
        constexpr metal::sampler mirror(metal::coord::normalized, metal::filter::linear, metal::address::mirrored_repeat);
        constexpr metal::sampler repeat(metal::coord::normalized, metal::filter::linear, metal::address::repeat);
        const bool hardware = map.sampling == metal_sampling_code_linear && map.across == map.down && map.across != metal_wrap_mode_code_black;
        const bool repeats = map.across == metal_wrap_mode_code_periodic;
        const auto filtered = [&] { return texture.sample(repeats ? repeat : map.across == metal_wrap_mode_code_mirror ? mirror : clamp, point / extent); };
        return !present(point) ? float4(0.0F) : hardware ? filtered() : sampled_associated(texture, point, {map.sampling, map.reach, map.across, map.down});
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [IMAGE_RESAMPLING]

template <uint Most, uint Maps, uint Axis>
[[kernel]] void warped(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> before [[texture(2)]],
    const device uchar* const buffer [[buffer(0)]]) {
    const Warped_parameters record = *reinterpret_cast<const device Warped_parameters*>(buffer);
    const uint2 position = grid_position();
    const float2 pixel = shading::sample_position(position);
    const Warp_domain frame{float2(texture_extent(output)), float2(texture_extent(input)), 1.0F, nullptr, position};
    const Source_sampler picture{input, frame.source};
    const auto coverage = record.share.coverage;
    const bool masked = record.share.value != 0.0F && record.share.least != 1.0F && !metal::is_null_texture(coverage);
    const float2 scale = masked ? float2(texture_extent(coverage)) / frame.output : float2(0.0F);
    const int2 center = int2(pixel * scale);
    const float2 offset = pixel * scale - (float2(center) + 0.5F);
    const bool local = masked && metal::all(scale <= 1.0F);
    const auto neighborhood = [&] {
        const auto samples = clamped_window(coverage, center, coverage.read(uint2(center)));
        const bool2 lower = offset < 0.5F * scale;
        const bool2 upper = offset > -0.5F * scale;
        const auto row = [&](const uint y) {
            const uint column = 3U * y + 1U;
            return float3(samples[column - uint(lower.x)].r, samples[column].r, samples[column + uint(upper.x)].r);
        };
        return metal::float3x3(row(1U - uint(lower.y)), row(1U), row(1U + uint(upper.y)));
    };
    const metal::float3x3 window = local ? neighborhood() : metal::float3x3(0.0F);
    const float level = window[1].y;
    const bool spatial_weight = masked && (!local || metal::any(window[0] != level || window[1] != level || window[2] != level));
    const auto share_at = [&](const float2 at) {
        const auto interpolated = [&] {
            const float2 distance = offset + (at - pixel) * scale;
            const auto row = [&](const float3 samples) { return metal::mix(samples.y, distance.x < 0.0F ? samples.x : samples.z, metal::abs(distance.x)); };
            return metal::mix(row(window[1]), row(distance.y < 0.0F ? window[0] : window[2]), metal::abs(distance.y));
        };
        return local ? varied(record.share.value, record.share.least, metal::saturate(spatial_weight ? interpolated() : level)) : varied(record.share, at / frame.output);
    };
    const float strength = share_at(pixel);
    const bool applies = spatial_weight || strength != 0.0F;
    const auto contribution = [&](const device uchar* const sample) {
        const device uchar* const first = payload_after<Warp_sample_parameters>(sample);
        const device uchar* const end = next_record(sample);
        const auto trace = [&](const float2 at) { return map_coordinate<Coordinate_map_visitor<Maps>>(first, end, float3(at, 1.0F), frame, applies); };
        return resample_warp<Coordinate_map_visitor<Maps>, Axis * Axis>(
            first, pixel, frame, trace(pixel), [&](const float2 at) { return trace(at).point; }, share_at, picture, strength, spatial_weight);
    };

    struct Warp_accumulator {
        float4 light;
        const device uchar* record;
    };

    const Warp_accumulator gathered = fold(Steps<Most>(record.samples), Warp_accumulator{float4(0.0F), step_after<Warped_parameters>(buffer)}, [&](const uint, const Warp_accumulator held) {
        const float4 gains(parameters_of<Warp_sample_parameters>(held.record).gains);
        const bool4 active = gains != 0.0F;
        return Warp_accumulator{held.light + (metal::any(active) ? metal::select(float4(0.0F), gains * contribution(held.record), active) : float4(0.0F)), next_record(held.record)};
    });
    output.write((metal::is_null_texture(before) ? float4(0.0F) : before.read(position)) + safe_div(gathered.light, float4(record.weight)), position);
}

template [[host_name("warped")]] [[kernel]] void warped<1U, uint(warp_map_limit), uint(warp_axis_limit)>(
    metal::texture2d<float, metal::access::write>, metal::texture2d<float, metal::access::sample>, metal::texture2d<float, metal::access::read>, const device uchar*);

template [[host_name("warped_group")]] [[kernel]] void warped<uint(warp_group_samples), uint(warp_group_maps), uint(warp_group_axis)>(
    metal::texture2d<float, metal::access::write>, metal::texture2d<float, metal::access::sample>, metal::texture2d<float, metal::access::read>, const device uchar*);

// --- [MAP_GENERATION]

[[kernel]] void st_map(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device uchar* const buffer [[buffer(0)]]) {
    const St_map_parameters record = *reinterpret_cast<const device St_map_parameters*>(buffer);
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const Warp_domain frame{extent, record.width > 0U ? float2(record.width, record.height) : extent, 1.0F, nullptr, position};
    const device uchar* const maps = step_after<St_map_parameters>(buffer);
    const device uchar* const end = next_record(maps);
    const float3 start = metal::is_null_texture(record.previous) ? float3(shading::sample_position(position) + float2(record.offset), 1.0F) : record.previous.read(position).xyz;
    const Mapped_coordinate held = map_coordinate<Coordinate_map_visitor<uint(warp_map_limit)>>(maps + sizeof(metal_step_header), end, start, frame);
    const auto moved = [&] {
        const float2 shift = held.point.z > 0.0F ? turbulent_shift(held, end, frame) : float2(0.0F);
        return after_turbulence<Coordinate_map_visitor<uint(warp_map_limit)>>(held, end, frame, shift);
    };
    const Mapped_coordinate sample = held.next < end ? moved() : held;
    const auto encoded = [&] {
        const float3 at = record.open != 0U ? sample.point : bounded_point(sample.point, frame.source, parameters_of<Map_parameters>(sample.last));
        return record.raw != 0U ? float4(at, 1.0F) : float4(at.x / frame.source.x, 1.0F - at.y / frame.source.y, at.zz);
    };
    output.write(sample.last != nullptr ? encoded() : float4(0.0F), position);
}

[[kernel]] void shake_pose(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Shake_pose& record [[buffer(0)]]) {
    output.write(shake_pose(record.shake, record.time), grid_position());
}

[[kernel]] void relief_slopes(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> height [[texture(1)]], constant Relief_slopes& record [[buffer(0)]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const float2 rise = relief_slope([&](const float2 at) { return height.sample(linear, at).z; }, float2(position) + 0.5F, record.reach) / record.reach;
    output.write(float4(rise, 0.0F, 0.0F), position);
}

[[kernel]] void fitted_edges(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Fitted_edges& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const metal_projection_parameters lens = record.lens;
    const float2 extent = extent_of(lens);
    const float2 edge = float2(position.y & 1U) * extent;
    const float2 pixel = position.y < 2U ? float2(edge.x, float(position.x)) : float2(float(position.x), edge.y);
    const float2 seen = to_window(lens, window_of(lens), pixel) * image_to_view_axis;
    const float2 point = lens.has_distortion != 0U ? undistorted(lens.distortion, seen) : seen;
    output.write(metal::all(pixel <= extent) && present(point) ? float4(point, -point) : float4(INFINITY), position);
}
