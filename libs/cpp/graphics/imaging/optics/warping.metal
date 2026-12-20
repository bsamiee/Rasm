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

struct Mapped {
    float3 point;
    const device uchar* record;
};

inline auto bounded_point(const float3 point, const float2 size, const Map_parameters map) -> float3 {
    const float2 across = bounded(map.across, map.sampling, point.x, size.x);
    const float2 down = bounded(map.down, map.sampling, point.y, size.y);
    return float3(across.x, down.x, point.z * across.y * down.y);
}

inline auto mapped(const device uchar* const first, const device uchar* const end, const float2 pixel, const float2 output, const float2 source, const float share) -> Mapped {
    const float3 still(pixel * (source / output), 1.0F);

    struct Cursor {
        Mapped mapped;
        const device uchar* next;
    };

    const auto step = [&](const uint, const Cursor held) {
        const auto record = held.next;
        const auto map = parameters_of<Map_parameters>(record);
        const auto next = next_record(record);
        const bool last = next >= end;
        const float2 size = last ? source : output;
        const auto moved = [&] {
            const float3 point = traced(record, map, held.mapped.point, output, size);
            const auto partial = [&] {
                const float2 delta = point.xy - still.xy;
                const bool polar = map.kind == coordinate_map_code_polar && map.across == metal_wrap_mode_code_periodic;
                const float dx = polar ? delta.x - size.x * metal::rint(delta.x / size.x) : delta.x;
                const float coverage = map.kind == coordinate_map_code_gradient ? point.z : metal::mix(1.0F, point.z, share);
                return float3(still.xy + share * float2(dx, delta.y), coverage);
            };
            return last && share != 1.0F ? partial() : point;
        };
        const float3 at = share == 0.0F ? still : held.mapped.point.z > 0.0F ? moved() : held.mapped.point;
        const float3 valid = present(at) ? at : float3(held.mapped.point.xy, 0.0F);
        return Cursor{{last ? valid : bounded_point(valid, size, map), record}, next};
    };
    return fold(0U, uint(ulong(end - first) / sizeof(metal_step_header)), 1U, Cursor{{float3(pixel, 1.0F), nullptr}, first}, step, [&](const Cursor held) {
        return held.next < end;
    }).mapped;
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
    const Warped_parameters parameters = *reinterpret_cast<const device Warped_parameters*>(buffer);
    const uint2 position = grid_position(origin);
    const float2 pixel = float2(position) + 0.5F;
    const float2 destination = float2(texture_extent(output));
    const float2 source = float2(texture_extent(input));
    const auto contribution = [&](const device uchar* const record) __attribute__((noinline)) -> float4 {
        const device uchar* const first = payload_after<Warp_sample_parameters>(record);
        const device uchar* const end = next_record(record);
        const auto trace = [&](const float2 tap) {
            return mapped(first, end, tap, destination, source, varied(parameters.share, tap / destination));
        };
        const Mapped center = trace(pixel);
        const auto filter = [&] {
            const auto map = parameters_of<Map_parameters>(center.record);
            const auto read = [&](const float2 point) { return warped_sample(input, source, map, point); };
            const auto shade = [&](const Mapped sample, const float2 tap) -> float4 {
                const float3 at = sample.point;
                const float share = varied(parameters.share, tap / destination);
                const auto ordinary = [&] { return at.z > 0.0F ? at.z * read(at.xy) : float4(0.0F); };
                const auto glass = [&] {
                    const auto surface = parameters_of<Gradient_map_parameters>(sample.record);
                    const float2 still = tap * (source / destination);
                    const bool lit = !metal::is_null_texture(surface.light);
                    const auto clear = [&] { return read(still); };
                    const auto displaced = [&] {
                        const auto refracted = [&](const float2 point) {
                            const auto softened = [&] { return sampled_associated(surface.light, point, map.sampling, map.reach, map.across, map.down); };
                            return !lit ? read(point) : share >= 1.0F ? softened() : metal::mix(read(point), softened(), metal::saturate(share));
                        };
                        const float2 fringe = surface.dispersion * (at.xy - still);
                        const float4 through = refracted(at.xy);
                        const auto disperse = [&] { return float4(refracted(at.xy - fringe).r, through.g, refracted(at.xy + fringe).b, through.a); };
                        const float4 color = metal::any(fringe != 0.0F) ? disperse() : through;
                        return lit ? (at.z >= 1.0F ? color : metal::mix(clear(), color, at.z)) : at.z * color;
                    };
                    return share == 0.0F || at.z <= 0.0F ? (lit || share == 0.0F ? clear() : float4(0.0F)) : displaced();
                };
                const auto polar = [&] {
                    const auto projection = parameters_of<Polar_map_parameters>(sample.record);
                    return projection.inverse != 0U && projection.feather > 0.0F && share > 0.0F && at.z > 0.0F ? at.z * polar_sample(at.xy, source.x, projection.feather * share, read) : ordinary();
                };
                return map.kind == coordinate_map_code_gradient ? glass() : map.kind == coordinate_map_code_polar ? polar() : ordinary();
            };
            const auto integrated = [&] {
                const bool2 periodic(map.across == metal_wrap_mode_code_periodic, map.down == metal_wrap_mode_code_periodic);
                const float limit = 2.0F * float(metal::max(1, map.reach)) + 1.0F;
                const auto projected = [&](const float2 step) {
                    const float3 neighbor = trace(pixel + step).point;
                    const float2 delta = neighbor.xy - center.point.xy;
                    const float2 wrapped = metal::select(delta, delta - source * metal::rint(delta / source), periodic);
                    const bool different = (neighbor.z > 0.0F) != (center.point.z > 0.0F);
                    const float reach = metal::length(wrapped);
                    const float taps = reach <= 1.0F + metal::sqrt(FLT_EPSILON) ? 1.0F : metal::ceil(reach);
                    return uint(metal::clamp(different ? metal::max(taps, 2.0F) : taps, 1.0F, limit));
                };
                const uint2 taps(projected(float2(1.0F, 0.0F)), projected(float2(0.0F, 1.0F)));
                const auto average = [&] {
                    const float2 interval = 1.0F / float2(taps);
                    const float4 sum = fold_grid(taps, float4(0.0F), [&](const uint2 index, const float4 held) {
                        const float2 tap = pixel + ((float2(index) + 0.5F) * interval - 0.5F);
                        return held + shade(trace(tap), tap);
                    });
                    return sum * (interval.x * interval.y);
                };
                return metal::any(taps > 1U) ? average() : shade(center, pixel);
            };
            return map.sampling == metal_sampling_code_nearest ? shade(center, pixel) : integrated();
        };
        return center.record != nullptr ? filter() : float4(0.0F);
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
    const Mapped sample = mapped(maps + sizeof(metal_step_header), next_record(maps), float2(position) + 0.5F, float2(texture_extent(output)), source, 1.0F);
    const auto encode = [&] {
        const float3 at = bounded_point(sample.point, source, parameters_of<Map_parameters>(sample.record));
        return float4(at.x / source.x, 1.0F - at.y / source.y, at.zz);
    };
    output.write(sample.record != nullptr ? encode() : float4(0.0F), position);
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
