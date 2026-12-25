#include <metal_stdlib>

#include "graphics/imaging/warping/coordinate_maps.h"
#include "graphics/shading/grid.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Samples {
    float4 light;
    float4 weight;
    const device uchar* record;
};

struct Picture {
    metal::texture2d<float, metal::access::sample> texture;
    float2 extent;

    auto operator()(const Map_parameters map, const float2 point) const -> float4 {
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

[[kernel]] void warped(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> input [[texture(1)]], const device uchar* const buffer [[buffer(0)]]) {
    const Warped_parameters record = *reinterpret_cast<const device Warped_parameters*>(buffer);
    const float2 pixel = float2(grid_position()) + 0.5F;
    const Warp_frame frame{float2(texture_extent(output)), float2(texture_extent(input)), 1.0F, nullptr};
    const Picture picture{input, frame.source};
    const auto share_at = [&](const float2 at) { return varied(record.share, at / frame.output); };
    const Steps<uint(warp_sample_limit)> samples(record.samples);
    const auto contribution = [&](const device uchar* const sample) {
        return resampled<Map_records<Map_parameters,
                             Planar_map_parameters,
                             Reprojection_map_parameters,
                             Displacement_map_parameters,
                             Polar_map_parameters,
                             Shaken_map_parameters,
                             St_map_map_parameters,
                             Offsets_map_parameters,
                             Gradient_map_parameters,
                             Grid_map_parameters>,
            uint(warp_axis_limit)>(payload_after<Warp_sample_parameters>(sample), next_record(sample), pixel, frame, share_at, picture, uint(warp_trace_limit) / samples.count);
    };
    const Samples start{float4(0.0F), float4(0.0F), step_after<Warped_parameters>(buffer)};
    const Samples total = fold(samples, start, [&](const uint, const Samples held) {
        const float4 gains(parameters_of<Warp_sample_parameters>(held.record).gains);
        const bool4 active = gains != 0.0F;
        return Samples{held.light + (metal::any(active) ? metal::select(float4(0.0F), gains * contribution(held.record), active) : float4(0.0F)), held.weight + gains, next_record(held.record)};
    });
    output.write(safe_div(total.light, total.weight), grid_position());
}

[[kernel]] void st_map(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device uchar* const buffer [[buffer(0)]]) {
    const St_map_parameters record = *reinterpret_cast<const device St_map_parameters*>(buffer);
    const uint2 position = grid_position();
    const Warp_frame frame{float2(texture_extent(output)), float2(record.width, record.height), 1.0F, nullptr};
    const device uchar* const maps = step_after<St_map_parameters>(buffer);
    const Mapped sample = mapped<Map_records<Map_parameters,
        Planar_map_parameters,
        Reprojection_map_parameters,
        Displacement_map_parameters,
        Polar_map_parameters,
        Shaken_map_parameters,
        St_map_map_parameters,
        Offsets_map_parameters,
        Gradient_map_parameters,
        Grid_map_parameters>>(maps + sizeof(metal_step_header), next_record(maps), float2(position) + 0.5F, frame, 1.0F);
    const auto encoded = [&] {
        const float3 at = bounded_point(sample.point, frame.source, parameters_of<Map_parameters>(sample.last));
        return float4(at.x / frame.source.x, 1.0F - at.y / frame.source.y, at.zz);
    };
    output.write(sample.last != nullptr ? encoded() : float4(0.0F), position);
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
