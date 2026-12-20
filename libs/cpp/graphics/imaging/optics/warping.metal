#include <metal_stdlib>

#include "graphics/imaging/grid.h"
#include "graphics/imaging/optics/warping.h"
#include "graphics/shading/distortion.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/varying.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [MAPS]

inline auto periodic_axes(const Map_parameters map) -> bool2 { return bool2(map.across == metal_wrap_mode_code_periodic, map.down == metal_wrap_mode_code_periodic); }

inline auto source_cycles(const Map_parameters map) -> bool2 {
    return periodic_axes(map) && bool2(map.kind == coordinate_map_code_polar || map.kind == coordinate_map_code_reprojection || map.kind == coordinate_map_code_st_map);
}

inline auto source_delta(const float2 delta, const float2 period, const bool2 periodic) -> float2 {
    return metal::any(periodic) ? metal::select(delta, delta - period * metal::rint(delta / period), periodic) : delta;
}

struct Binary_scale {
    uint significand;
    int exponent;

    static auto of(const uint bits) -> Binary_scale {
        constexpr uint leading = 1U << (FLT_MANT_DIG - 1);
        const uint biased = (bits >> (FLT_MANT_DIG - 1)) & (2U * FLT_MAX_EXP - 1U);
        return {(bits & (leading - 1U)) | (biased != 0U ? leading : 0U), int(metal::max(1U, biased)) - (FLT_MAX_EXP + FLT_MANT_DIG - 2)};
    }
};

inline auto kaleidoscope_coordinate(
    const float ray, const float center, const Binary_scale zoom, const metal_wrap_mode_code wrap, const float size, const float padding) -> float {
#pragma METAL fp math_mode(safe)
    const Binary_scale radial = Binary_scale::of(as_type<uint>(ray));
    const int power = radial.exponent - zoom.exponent;
    const float distance = metal::precise::ldexp(float(radial.significand) / float(zoom.significand), power);
    const float period = wrap_period(wrap, size);
    const auto phase = [&] {
        const ulong divisor = ulong(zoom.significand) << uint(metal::max(0, -power));
        const ulong cycle = divisor * ulong(period);
        const uint shift = uint(metal::max(0, power));
        const uint stride = uint(sizeof(ulong) * CHAR_BIT - 1) - uint(metal::precise::ilogb(float(cycle)));
        const auto append = [&](const uint bit, const ulong held) {
            return (held << metal::min(stride, shift - bit)) % cycle;
        };
        const ulong remainder = fold(0U, shift, stride, ulong(radial.significand) % cycle, append, [](const ulong held) { return held != 0UL; });
        return coordinate_remainder(center, period) + metal::copysign(float(remainder) / float(divisor), ray);
    };
    constexpr float pixel_precision = float(1U << (FLT_MANT_DIG - 2));
    const float point = center + metal::copysign(distance, ray);
    return !metal::isfinite(ray)         ? ray
           : period == 0.0F              ? metal::clamp(point, -padding, size + padding)
           : distance >= pixel_precision ? phase()
                                          : point;
}

inline auto traced(
    const device uchar* const record, const Map_parameters map, const float3 at, const float2 output, const float2 source, const float2 still, const float share) -> float3 {
    constexpr auto edge = metal_wrap_mode_code_clamp;
    const auto plane_sample = [&](const metal_table_texture plane, const float2 point) __attribute__((noinline)) {
        return sampled(plane, point * float2(texture_extent(plane)) / output, map.sampling, map.reach, edge, edge);
    };
    switch (map.kind) {
    case coordinate_map_code_st_map: {
        const metal_table_texture coordinates = parameters_of<St_map_map_parameters>(record).coordinates;
        const float2 lookup = at.xy * float2(texture_extent(coordinates)) / output;
        const bool2 periodic = periodic_axes(map);
        const float2 reference = metal::any(periodic) ? clamped(coordinates, int2(metal::floor(lookup))).xy : float2(0.0F);
        const float2 phase = present(reference) ? reference : float2(0.0F);
        const auto weighted = [&](const float4 point) -> float4 {
            const bool2 cyclic = periodic && point.xy >= 0.0F && point.xy <= 1.0F && phase >= 0.0F && phase <= 1.0F;
            const float2 uv = phase + source_delta(point.xy - phase, float2(1.0F), cyclic);
            return point.w > 0.0F && present(point.xyw) ? float4(uv * point.w, 0.0F, point.w) : float4(0.0F);
        };
        const float4 read = bilinear(coordinates, lookup, edge, edge, float2(0.0F), weighted);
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
        return float3(at.xy * (source / output), at.z);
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
        const auto moved = [&](const float2 point) { return metal::fma(point - offset, float2(side), at.xy); };
        const auto displaced_point = [&]() -> float2 {
            switch (parameters.field) {
            case displacement_code_twirl:
                return moved(displaced(offset, parameters_of<Twirl_parameters>(field)));
            case displacement_code_bulge:
                return moved(displaced(offset, parameters_of<Bulge_parameters>(field)));
            case displacement_code_wave:
                return moved(displaced(offset, parameters_of<Wave_parameters>(field)));
            case displacement_code_turbulence:
                return moved(displaced(offset, parameters_of<Turbulence_parameters>(field)));
            case displacement_code_kaleidoscope: {
                const Kaleidoscope_parameters mirrors = parameters_of<Kaleidoscope_parameters>(field);
                const uint bits = as_type<uint>(mirrors.zoom);
                const auto mirrored = [&] {
                    const Binary_scale zoom = Binary_scale::of(bits);
                    const float2 ray = share * kaleidoscope_ray(at.xy - center, mirrors);
                    const float2 root = metal::mix(still, center, share);
                    const float padding = float(metal::max(0, map.reach)) + 1.0F;
                    return float2(kaleidoscope_coordinate(ray.x, root.x, zoom, map.across, source.x, padding),
                        kaleidoscope_coordinate(ray.y, root.y, zoom, map.down, source.y, padding));
                };
                return mirrors.count > 0 && bits > 0U && bits < as_type<uint>(float(INFINITY)) ? mirrored() : metal::mix(still, at.xy, share);
            }
            }
        };
        return float3(displaced_point(), at.z);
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

[[gnu::noinline]] auto mapped(const device uchar* const first, const device uchar* const end, const float2 pixel, const float2 output, const float2 source, const float share) -> Mapped {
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
        const float3 at = share == 0.0F               ? still
                          : held.mapped.point.z > 0.0F ? traced(record, map, held.mapped.point, output, size, still.xy, last ? share : 1.0F)
                                                        : held.mapped.point;
        const float3 valid = present(at) ? at : float3(still.xy, 0.0F);
        const bool kaleidoscope = map.kind == coordinate_map_code_displacement && parameters_of<Displacement_map_parameters>(record).field == displacement_code_kaleidoscope;
        const auto partial = [&] {
            const float2 delta = valid.z > 0.0F ? source_delta(valid.xy - still.xy, size, source_cycles(map)) : float2(0.0F);
            const float coverage = map.kind == coordinate_map_code_gradient ? valid.z : metal::mix(1.0F, valid.z, share);
            return float3(still.xy + share * delta, coverage);
        };
        return Cursor{{!last ? bounded_point(valid, size, map) : !kaleidoscope && share != 0.0F && share != 1.0F ? partial() : valid, record}, next};
    };
    return fold(0U, uint(ulong(end - first) / sizeof(metal_step_header)), 1U, Cursor{{float3(pixel, 1.0F), nullptr}, first}, step, [&](const Cursor held) { return held.next < end; }).mapped;
}

[[gnu::noinline]] auto warped_sample(const metal::texture2d<float, metal::access::sample> texture, const float2 extent, const Map_parameters map, const float2 point) -> float4 {
    constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
    constexpr metal::sampler linear_mirror(metal::coord::normalized, metal::filter::linear, metal::address::mirrored_repeat);
    constexpr metal::sampler linear_repeat(metal::coord::normalized, metal::filter::linear, metal::address::repeat);
    const bool hardware = map.sampling == metal_sampling_code_linear && map.across == map.down && metal::all(metal::isfinite(point));
    return hardware && map.across == metal_wrap_mode_code_clamp      ? texture.sample(linear_clamp, point)
           : hardware && map.across == metal_wrap_mode_code_mirror   ? texture.sample(linear_mirror, point / extent)
           : hardware && map.across == metal_wrap_mode_code_periodic ? texture.sample(linear_repeat, point / extent)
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
        const auto share_at = [&](const float2 tap) { return varied(parameters.share, tap / destination); };
        const auto trace = [&](const float2 tap, const float share) { return mapped(first, end, tap, destination, source, share); };
        const float center_share = share_at(pixel);
        const Mapped center = trace(pixel, center_share);
        const auto filter = [&] {
            const auto map = parameters_of<Map_parameters>(center.record);
            const auto read = [&](const float2 point) { return warped_sample(input, source, map, point); };
            const auto shade = [&](const float3 at, const float2 tap, const float share) __attribute__((noinline)) -> float4 {
                const auto ordinary = [&] { return at.z > 0.0F ? at.z * read(at.xy) : float4(0.0F); };
                const auto glass = [&] {
                    const auto surface = parameters_of<Gradient_map_parameters>(center.record);
                    const float2 still = tap * (source / destination);
                    const bool lit = !metal::is_null_texture(surface.light);
                    const auto clear = [&] { return read(still); };
                    const auto displaced = [&] {
                        const auto refracted = [&](const float2 point) __attribute__((noinline)) {
                            const auto softened = [&] {
                                const float2 light_at = point * float2(texture_extent(surface.light)) / source;
                                return sampled_associated(surface.light, light_at, map.sampling, map.reach, map.across, map.down);
                            };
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
                    const auto projection = parameters_of<Polar_map_parameters>(center.record);
                    return projection.inverse != 0U && projection.feather > 0.0F && share > 0.0F && at.z > 0.0F ? at.z * polar_sample(at.xy, source.x, projection.feather * share, read) : ordinary();
                };
                switch (map.kind) {
                case coordinate_map_code_gradient:
                    return glass();
                case coordinate_map_code_polar:
                    return polar();
                case coordinate_map_code_st_map:
                case coordinate_map_code_offsets:
                case coordinate_map_code_composed:
                case coordinate_map_code_planar:
                case coordinate_map_code_reprojection:
                case coordinate_map_code_displacement:
                case coordinate_map_code_shaken:
                    return ordinary();
                }
            };
            const auto integrated = [&] {
                const bool2 periodic = source_cycles(map);
                const float limit = 2.0F * float(metal::max(1, map.reach)) + 1.0F;
                const auto projected = [&](const float2 axis) {
                    const auto probe = [&](const float2 at) { return trace(at, share_at(at)).point; };
                    const float3 before = probe(pixel - 0.5F * axis);
                    const float3 after = probe(pixel + 0.5F * axis);
                    const float2 left = source_delta(center.point.xy - before.xy, source, periodic);
                    const float2 right = source_delta(after.xy - center.point.xy, source, periodic);
                    const float coverage = metal::max(metal::abs(before.z - center.point.z), metal::abs(after.z - center.point.z));
                    const float reach = 2.0F * metal::sqrt(metal::max(metal::length_squared(left), metal::length_squared(right)));
                    return coverage > metal::sqrt(FLT_EPSILON) ? metal::max(reach, 2.0F) : reach;
                };
                const bool affine_resize = first == center.record && map.kind == coordinate_map_code_composed;
                const float2 footprint = affine_resize ? source / destination : float2(projected(float2(1.0F, 0.0F)), projected(float2(0.0F, 1.0F)));
                const uint2 taps = uint2(metal::clamp(metal::ceil(footprint - metal::sqrt(FLT_EPSILON)), 1.0F, limit));
                const auto average = [&] {
                    const float2 interval = 1.0F / float2(taps);
                    const float4 sum = fold_grid(taps, float4(0.0F), [&](const uint2 index, const float4 held) {
                        const float2 tap = pixel + ((float2(index) + 0.5F) * interval - 0.5F);
                        const float share = share_at(tap);
                        return held + shade(affine_resize ? float3(tap * (source / destination), 1.0F) : trace(tap, share).point, tap, share);
                    });
                    return sum * (interval.x * interval.y);
                };
                return metal::any(taps > 1U) ? average() : shade(center.point, pixel, center_share);
            };
            return map.sampling == metal_sampling_code_nearest ? shade(center.point, pixel, center_share) : integrated();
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
