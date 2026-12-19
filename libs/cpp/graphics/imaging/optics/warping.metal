#include <metal_stdlib>

#include "graphics/imaging/grid.h"
#include "graphics/imaging/optics/warping.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/varying.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [MAPS]

inline auto traced(const device uchar* const record, const Map_parameters map, const float3 at, const float2 output, const float2 source) -> float3 {
    const auto plane_sample = [&](const metal_table_texture plane, const float2 point)
                                  __attribute__((always_inline)) { return sampled(plane, point, map.sampling, map.reach, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp); };
    switch (map.kind) {
    case coordinate_map_code_st_map: {
        const metal_table_texture coordinates = parameters_of<St_map_map_parameters>(record).coordinates;
        constexpr auto edge = metal_wrap_mode_code_clamp;
        const auto weighted = [](const float4 point) -> float4 { return point.w > 0.0F && present(point.xyw) ? float4(point.xy * point.w, 0.0F, point.w) : float4(0.0F); };
        const float4 read = bilinear(coordinates, at.xy * float2(texture_extent(coordinates)) / output, edge, edge, float2(0.0F), weighted);
        const float2 uv = safe_div(read.xy, float2(read.w));
        return float3(float2(uv.x, 1.0F - uv.y) * source, at.z * read.w);
    }
    case coordinate_map_code_offsets: {
        const Offsets_map_parameters parameters = parameters_of<Offsets_map_parameters>(record);
        const float4 shift = transform(parameters.gain) * plane_sample(parameters.plane, at.xy);
        return float3(at.xy + shift.xy, at.z * shift.w);
    }
    case coordinate_map_code_gradient: {
        const Gradient_map_parameters parameters = parameters_of<Gradient_map_parameters>(record);
        const auto height = [&](const float2 point) __attribute__((always_inline)) { return plane_sample(parameters.height, point).z; };
        const float2 slope = relief_slope(height, at.xy, 1.0F);
        const float4 plane = metal::is_null_texture(parameters.plane) ? float4(0.0F, 0.0F, 0.0F, 1.0F) : plane_sample(parameters.plane, at.xy);
        return float3(at.xy + parameters.refraction * (plane.xy + transform(parameters.gain) * float3(slope, 1.0F)), at.z * plane.w);
    }
    case coordinate_map_code_composed:
        return at;
    case coordinate_map_code_planar:
        return planar_point(transform(parameters_of<Planar_map_parameters>(record).homography), at.xy) * float3(1.0F, 1.0F, at.z);
    case coordinate_map_code_reprojection: {
        const Reprojection_map_parameters parameters = parameters_of<Reprojection_map_parameters>(record);
        const Window from = lens_window(parameters.output, parameters.output_window);
        const Window into = lens_window(parameters.input, parameters.input_window);
        const float2 moved = reprojected(parameters.output, from, parameters.input, into, parameters.turn, at.xy);
        return present(moved) ? float3(moved, at.z) : float3(at.xy, 0.0F);
    }
    case coordinate_map_code_displacement: {
        const Displacement_map_parameters parameters = parameters_of<Displacement_map_parameters>(record);
        const device uchar* const field = payload_after<Displacement_map_parameters>(record);
        const float side = metal::min(source.x, source.y);
        const float2 center = float2(parameters.center) * source;
        const float2 offset = (at.xy - center) / side;
        const auto move = [&]() -> float2 {
            switch (parameters.field) {
            case displacement_code_twirl:
                return displaced(offset, parameters_of<Twirl_parameters>(field));
            case displacement_code_bulge:
                return displaced(offset, parameters_of<Bulge_parameters>(field));
            case displacement_code_wave:
                return displaced(offset, parameters_of<Wave_parameters>(field));
            case displacement_code_turbulence:
                return displaced(offset, parameters_of<Turbulence_parameters>(field));
            case displacement_code_kaleidoscope:
                return displaced(offset, parameters_of<Kaleidoscope_parameters>(field));
            }
        };
        return float3(metal::fma(move() - offset, float2(side), at.xy), at.z);
    }
    case coordinate_map_code_polar: {
        const Polar_map_parameters parameters = parameters_of<Polar_map_parameters>(record);
        return float3(polar_point(at.xy, source, parameters.center, parameters.inverse != 0U), at.z);
    }
    case coordinate_map_code_shaken: {
        const Shaken_map_parameters parameters = parameters_of<Shaken_map_parameters>(record);
        const float2 moved = transform(parameters.motion) * float3(at.xy, 1.0F);
        return float3(transform(parameters.placed) * float3(shaken_point(moved, source, parameters.shake, parameters.time), 1.0F), at.z);
    }
    }
}

template <typename Finish>
[[gnu::always_inline]] inline auto mapped(
    const device uchar* const first, const device uchar* const end, const float2 pixel, const float2 output, const float2 source, const float share, const Finish finish) -> float4 {
    const float3 still = float3(pixel * (source / output), 1.0F);
    const auto bounded_point = [](const float3 moved, const float2 size, const Map_parameters map) {
        const float2 across = bounded(map.across, map.sampling, moved.x, size.x);
        const float2 down = bounded(map.down, map.sampling, moved.y, size.y);
        return float3(across.x, down.x, moved.z * across.y * down.y);
    };
    const uint records = uint(ulong(end - first) / sizeof(metal_step_header));
    const auto unwarped = [&]() __attribute__((always_inline)) {
        const device uchar* const record =
            fold(0U, records, 1U, first, [](const uint, const device uchar* const at) { return next_record(at); }, [&](const device uchar* const at) { return next_record(at) < end; });
        const Map_parameters map = parameters_of<Map_parameters>(record);
        return finish(record, map, bounded_point(still, source, map));
    };
    const auto followed = [&] {
        struct Travel {
            float3 at;
            const device uchar* record;
            bool active;
        };
        const auto step = [&](const uint, const Travel held) {
            const Map_parameters map = parameters_of<Map_parameters>(held.record);
            const device uchar* const next = next_record(held.record);
            const bool last = next >= end;
            const float2 size = last ? source : output;
            const float3 traveled = traced(held.record, map, held.at, output, size);
            const auto partial = [&] {
                const float3 delta = traveled - still;
                const float x = map.kind == coordinate_map_code_polar && map.across == metal_wrap_mode_code_periodic ? delta.x - size.x * metal::rint(delta.x / size.x) : delta.x;
                return float3(still.xy + share * float2(x, delta.y), map.kind == coordinate_map_code_gradient ? traveled.z : metal::mix(still.z, traveled.z, share));
            };
            const float3 moved = last && share != 1.0F ? partial() : traveled;
            const bool valid = present(moved);
            const bool active = valid && !last;
            return Travel{valid ? bounded_point(moved, size, map) : float3(held.at.xy, 0.0F), active ? next : held.record, active};
        };
        const Travel result = fold(0U, records, 1U, Travel{float3(pixel, 1.0F), first, true}, step, [](const Travel held) { return held.active; });
        return finish(result.record, parameters_of<Map_parameters>(result.record), result.at);
    };
    return first < end ? (share == 0.0F ? unwarped() : followed()) : finish(first, Map_parameters{}, float3(pixel, 0.0F));
}

auto warped_sample(const metal::texture2d<float, metal::access::sample> texture, const float2 extent, const Map_parameters map, const float2 point) -> float4 {
    constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
    constexpr metal::sampler linear_mirror(metal::coord::normalized, metal::filter::linear, metal::address::mirrored_repeat);
    const bool hardware = map.sampling == metal_sampling_code_linear && map.across == map.down && metal::all(metal::isfinite(point));
    return hardware && map.across == metal_wrap_mode_code_clamp    ? texture.sample(linear_clamp, point)
           : hardware && map.across == metal_wrap_mode_code_mirror ? texture.sample(linear_mirror, point / extent)
                                                                   : sampled_associated(texture, point, map.sampling, map.reach, map.across, map.down);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void warped(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> input [[texture(1)]],
    const device uchar* const buffer [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    constexpr metal::sampler linear_mirror(metal::coord::normalized, metal::filter::linear, metal::address::mirrored_repeat);
    const Warped_parameters parameters = *reinterpret_cast<const device Warped_parameters*>(buffer);
    const uint2 position = grid_position(origin);
    const float2 pixel = float2(position) + 0.5F;
    const float2 destination = float2(texture_extent(output));
    const float2 source = float2(texture_extent(input));
    const float share = varied(parameters.share, pixel / destination);
    const auto contribution = [&](const device uchar* const record) __attribute__((noinline)) -> float4 {
        const device uchar* const first = payload_after<Warp_sample_parameters>(record);
        const auto covered = [&](const device uchar* const placed, const Map_parameters map, const float3 at) __attribute__((always_inline)) -> float4 {
            const auto read_input = [&](const float2 point) { return warped_sample(input, source, map, point); };
            const auto sample = [&] { return at.z > 0.0F ? at.z * read_input(at.xy) : float4(0.0F); };
            const auto polar = [&] {
                const Polar_map_parameters projection = parameters_of<Polar_map_parameters>(placed);
                return projection.inverse != 0U && share > 0.0F && at.z > 0.0F ? at.z * polar_sample(at.xy, source.x, projection.feather * share, read_input) : sample();
            };
            const auto glass = [&] {
                const Gradient_map_parameters surface = parameters_of<Gradient_map_parameters>(placed);
                const float2 still = pixel * (source / destination);
                const auto clear = [&] { return metal::all(source == destination) ? input.read(position) : read_input(still); };
                const auto refracted = [&](const float2 point) {
                    const float4 light = sampled_associated(surface.light, point, map.sampling, map.reach, map.across, map.down);
                    return share >= 1.0F ? light : metal::mix(read_input(point), light, metal::saturate(share));
                };
                const auto dispersed = [&] {
                    const float2 fringe = surface.dispersion * (at.xy - still);
                    const float4 center = refracted(at.xy);
                    return metal::any(fringe != 0.0F) ? float4(refracted(at.xy - fringe).r, center.g, refracted(at.xy + fringe).b, center.a) : center;
                };
                return metal::is_null_texture(surface.light) ? sample() : at.z <= 0.0F || share == 0.0F ? clear() : at.z >= 1.0F ? dispersed() : metal::mix(clear(), dispersed(), at.z);
            };
            switch (map.kind) {
            case coordinate_map_code_gradient:
                return glass();
            case coordinate_map_code_polar:
                return polar();
            case coordinate_map_code_offsets:
            case coordinate_map_code_st_map:
            case coordinate_map_code_composed:
            case coordinate_map_code_planar:
            case coordinate_map_code_reprojection:
            case coordinate_map_code_displacement:
            case coordinate_map_code_shaken:
                return sample();
            }
        };
        const device uchar* const end = next_record(record);
        const auto planar = [&] {
            const float3 point = planar_point(transform(parameters_of<Planar_map_parameters>(first).homography), pixel);
            return point.z > 0.0F && present(point) ? input.sample(linear_mirror, point.xy / source) : float4(0.0F);
        };
        const auto mirrored = [&] {
            const Map_parameters map = parameters_of<Map_parameters>(first);
            return map.kind == coordinate_map_code_planar && map.sampling == metal_sampling_code_linear && map.across == metal_wrap_mode_code_mirror && map.down == map.across;
        };
        return share == 1.0F && first < end && next_record(first) == end && mirrored() ? planar() : mapped(first, end, pixel, destination, source, share, covered);
    };

    struct Samples {
        float4 sum;
        float4 weight;
        const device uchar* record;
    };

    const auto gathered = [&](const uint, const Samples held) {
        const float4 gains(parameters_of<Warp_sample_parameters>(held.record).gains);
        const bool4 active = gains != 0.0F;
        const float4 weighted = metal::any(active) ? metal::select(float4(0.0F), gains * contribution(held.record), active) : float4(0.0F);
        return Samples{held.sum + weighted, held.weight + gains, next_record(held.record)};
    };
    const Samples accumulated = fold(0U, parameters.samples, 1U, Samples{float4(0.0F), float4(0.0F), step_after<Warped_parameters>(buffer)}, gathered);
    output.write(safe_div(accumulated.sum, accumulated.weight), position);
}

[[kernel]] void st_map(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device uchar* const buffer [[buffer(0)]], constant metal_grid_origin& origin [[buffer(1)]]) {
    const St_map_parameters parameters = *reinterpret_cast<const device St_map_parameters*>(buffer);
    const uint2 position = grid_position(origin);
    const float2 source = float2(parameters.width, parameters.height);
    const device uchar* const maps = step_after<St_map_parameters>(buffer);
    const auto encode = [source](const device uchar*, const Map_parameters, const float3 at) __attribute__((always_inline)) { return float4(at.x / source.x, 1.0F - at.y / source.y, at.zz); };
    output.write(mapped(maps + sizeof(metal_step_header), next_record(maps), float2(position) + 0.5F, float2(texture_extent(output)), source, 1.0F, encode), position);
}

[[kernel]] void fitted_edges(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Fitted_edges& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const metal_projection_parameters lens = parameters.lens;
    const float2 extent = extent_of(lens);
    const float along = float(position.x);
    const float2 pixel = position.y < 2U ? float2(float(position.y & 1U) * extent.x, along) : float2(along, float(position.y & 1U) * extent.y);
    const float2 normalized = to_window(lens, window_of(lens), pixel) * float2(1.0F, -1.0F);
    const float2 point = lens.has_distortion != 0U ? undistorted(lens.distortion, normalized) : normalized;
    output.write(metal::all(pixel <= extent) && present(point) ? float4(point, -point) : float4(INFINITY), position);
}
