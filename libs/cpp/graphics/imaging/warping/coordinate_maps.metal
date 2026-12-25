#include <metal_stdlib>

#include "graphics/imaging/warping/coordinate_maps.h"
#include "graphics/shading/grid.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

template <uint Most>
struct Coordinate_maps {
    static constexpr constant uint most = Most;

    template <typename Visit>
    static auto with(const device uchar* const record, const Visit visit) {
        return Map_records<Most,
            Map_parameters,
            Planar_map_parameters,
            Reprojection_map_parameters,
            Displacement_map_parameters,
            Polar_map_parameters,
            Map_parameters,
            St_map_map_parameters,
            Offsets_map_parameters,
            Gradient_map_parameters,
            Grid_map_parameters,
            Posed_map_parameters>::with(record, visit);
    }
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

template <uint Most, uint Maps, uint Axis>
[[kernel]] void warped(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> before [[texture(2)]],
    const device uchar* const buffer [[buffer(0)]]) {
    const Warped_parameters record = *reinterpret_cast<const device Warped_parameters*>(buffer);
    const uint2 position = grid_position();
    const float2 pixel = float2(position) + 0.5F;
    const Warp_frame frame{float2(texture_extent(output)), float2(texture_extent(input)), 1.0F, nullptr};
    const Picture picture{input, frame.source};
    const auto share_at = [&](const float2 at) { return varied(record.share, at / frame.output); };
    const auto contribution = [&](const device uchar* const sample) {
        return resampled<Coordinate_maps<Maps>, Axis * Axis>(payload_after<Warp_sample_parameters>(sample), next_record(sample), pixel, frame, share_at, picture);
    };

    struct Gathered {
        float4 light;
        const device uchar* record;
    };

    const Gathered gathered = fold(Steps<Most>(record.samples), Gathered{float4(0.0F), step_after<Warped_parameters>(buffer)}, [&](const uint, const Gathered held) {
        const float4 gains(parameters_of<Warp_sample_parameters>(held.record).gains);
        const bool4 active = gains != 0.0F;
        return Gathered{held.light + (metal::any(active) ? metal::select(float4(0.0F), gains * contribution(held.record), active) : float4(0.0F)), next_record(held.record)};
    });
    output.write((metal::is_null_texture(before) ? float4(0.0F) : before.read(position)) + safe_div(gathered.light, float4(record.weight)), position);
}

template [[host_name("warped")]] [[kernel]] void warped<1U, uint(warp_map_limit), uint(warp_axis_limit)>(
    metal::texture2d<float, metal::access::write>, metal::texture2d<float, metal::access::sample>, metal::texture2d<float, metal::access::read>, const device uchar*);

template [[host_name("warped_group")]] [[kernel]] void warped<uint(warp_group_samples), uint(warp_group_maps), uint(warp_group_axis)>(
    metal::texture2d<float, metal::access::write>, metal::texture2d<float, metal::access::sample>, metal::texture2d<float, metal::access::read>, const device uchar*);

[[kernel]] void st_map(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device uchar* const buffer [[buffer(0)]]) {
    const St_map_parameters record = *reinterpret_cast<const device St_map_parameters*>(buffer);
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const Warp_frame frame{extent, record.width > 0U ? float2(record.width, record.height) : extent, 1.0F, nullptr};
    const device uchar* const maps = step_after<St_map_parameters>(buffer);
    const Mapped sample = mapped<Coordinate_maps<uint(warp_map_limit)>, true>(maps + sizeof(metal_step_header), next_record(maps), float2(position) + 0.5F, frame, 1.0F);
    const auto encoded = [&] {
        const float3 at = record.open != 0U ? sample.point : bounded_point(sample.point, frame.source, parameters_of<Map_parameters>(sample.last));
        return float4(at.x / frame.source.x, 1.0F - at.y / frame.source.y, at.zz);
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
