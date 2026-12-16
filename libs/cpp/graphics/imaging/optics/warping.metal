#include <metal_stdlib>

#include "graphics/imaging/optics/warping.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/varying.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [DISPLACEMENTS]

template <typename Draw>
inline auto lanes(const metal_seed_parameters seed, const Draw draw) -> float4 {
    const uint field = seeded(seed);
    return [&](const auto... lane) { return float4(draw(branch(field, lane))...); }(0U, 1U, 2U, 3U);
}

inline auto displaced(const float2 offset, const Twirl_parameters twirl) -> float2 {
    const float reach = twirl.radius > 0.0F ? metal::fast::length(offset) / twirl.radius : 1.0F;
    const auto twisted = [&] {
        const float falloff = twirl.falloff > 0.0F ? metal::smoothstep(0.0F, 1.0F, 1.0F - metal::fast::powr(reach, 1.0F / twirl.falloff)) : 1.0F;
        const float arms = twirl.arms == 0 ? 1.0F : 0.5F + 0.5F * metal::cos(float(twirl.arms) * (metal::precise::atan2(-offset.y, offset.x) - twirl.arm_offset));
        return rotation(twirl.angle * falloff * arms) * offset;
    };
    return twirl.angle != 0.0F && reach > 0.0F && reach < 1.0F ? twisted() : offset;
}

inline auto displaced(const float2 offset, const Bulge_parameters bulge) -> float2 {
    const float2 scaled = offset * float2(bulge.axes);
    const float reach = bulge.radius > 0.0F ? metal::fast::length(scaled) / bulge.radius : 1.0F;
    const auto bent = [&] {
        const float level = bulge.amount >= 0.0F ? metal::mix(reach, M_2_PI_F * metal::fast::asin(reach), bulge.amount) : metal::mix(reach, metal::fast::sinpi(reach / 2.0F), -bulge.amount);
        return offset + scaled * (level / reach - 1.0F);
    };
    return reach > 0.0F && reach < 1.0F ? bent() : offset;
}

inline auto displaced(const float2 offset, const Wave_parameters wave) -> float2 {
    const bool rings = wave.has_rings != 0;
    const float reach = rings ? metal::fast::length(offset) : 0.0F;
    const auto banded = [&](const int index) -> float4 {
        const float2 direction = bearing(wave.direction + wave.spread * (float(index) - float(wave.count - 1) / 2.0F) / float(metal::max(wave.count - 1, 1)));
        return float4(direction * float2(1.0F, -1.0F), -direction.yx);
    };
    const auto rippled = [&]() __attribute__((always_inline)) {
        const uint field = seeded(wave.seed);
        const float2 spoke = reach > 0.0F ? offset / reach : float2(1.0F, 0.0F);
        const float4 ring = rings ? float4(spoke, rotation(-wave.turn) * spoke) : float4(0.0F);
        const auto summed = [&](const auto& self, const float2 sum, const int index) __attribute__((always_inline)) -> float2 {
            const float4 draw = unit_draws(int4(0), branch(field, uint(index)));
            const float4 frame = rings ? ring : banded(index);
            const float2 next = sum
                                + frame.zw * metal::mix(wave.amplitude.x, wave.amplitude.y, draw.y)
                                      * (2.0F * wave_level(wave.profile, metal::dot(offset, frame.xy) / metal::mix(wave.wavelength.x, wave.wavelength.y, draw.x) + draw.z + wave.shift) - 1.0F);
            return index + 1 < wave.count ? self(self, next, index + 1) : next;
        };
        return offset + float2(wave.amount) * summed(summed, float2(0.0F), 0) * (rings ? 1.0F - reach / wave.radius : 1.0F) / float(wave.count);
    };
    return wave.count <= 0 || (rings && reach >= wave.radius) ? offset : rippled();
}

inline auto displaced(const float2 offset, const Turbulence_parameters turbulence) -> float2 {
    const float4 point = float4(offset.x, -offset.y, 0.0F, 0.0F);
    const float4 levels = lanes(turbulence.seed, [&](const uint field) { return noise_sample(turbulence.source, point, field).value; });
    return metal::fma(float2(turbulence.amount), levels.xz - levels.yw, offset);
}

inline auto displaced(const float2 offset, const Kaleidoscope_parameters kaleidoscope) -> float2 {
    const auto mirrored = [&] {
        const float period = math_tau / float(kaleidoscope.count);
        const float axis = kaleidoscope.rotation + period / 2.0F;
        const float angle = metal::precise::atan2(-offset.y, offset.x) - axis;
        return bearing(metal::abs(angle - period * metal::rint(angle / period)) - axis) * metal::fast::length(offset) / kaleidoscope.zoom;
    };
    return kaleidoscope.count > 0 && kaleidoscope.zoom > 0.0F ? mirrored() : offset;
}

// --- [MAPS]

inline auto traced(const device uchar* const record, const Map_parameters map, const float3 at, const float2 output, const float2 source) -> float3 {
    const float side = metal::min(source.x, source.y);
    const auto plane_sample = [&](const metal_table_texture plane, const float2 point)
                                  __attribute__((always_inline)) { return sampled(plane, point, map.sampling, map.reach, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp); };
    const auto st_map = [&] {
        const metal_table_texture coordinates = parameters_of<St_map_map_parameters>(record).coordinates;
        const float4 read = bilinear(coordinates, at.xy * float2(texture_extent(coordinates)) / output, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp);
        return float3(float2(read.x, 1.0F - read.y) * source, at.z * read.w);
    };
    const auto offsets = [&] {
        const Offsets_map_parameters parameters = parameters_of<Offsets_map_parameters>(record);
        const float4 shift = transform(parameters.gain) * plane_sample(parameters.plane, at.xy);
        return float3(at.xy + shift.xy, at.z * shift.w);
    };
    const auto gradient = [&] {
        const Gradient_map_parameters parameters = parameters_of<Gradient_map_parameters>(record);
        const auto height = [&](const float2 point) __attribute__((always_inline)) { return plane_sample(parameters.height, point).z; };
        const float2 across = central_difference(height, at.xy, 1.0F);
        const float2 diagonal = float2(1.0F, -1.0F);
        const float2 slope = 2.0F * across + (height(at.xy + 1.0F) - height(at.xy - 1.0F)) + diagonal * (height(at.xy + diagonal) - height(at.xy - diagonal));
        const float4 plane = metal::is_null_texture(parameters.plane) ? float4(0.0F, 0.0F, 0.0F, 1.0F) : plane_sample(parameters.plane, at.xy);
        return float3(at.xy + plane.xy + transform(parameters.gain) * float3(slope, 1.0F), at.z * plane.w);
    };
    const auto planar = [&] {
        const float4 moved = transform(parameters_of<Planar_map_parameters>(record).homography) * float4(at.xy, 0.0F, 1.0F);
        return moved.w > 0.0F ? float3(moved.xy / moved.w, at.z) : float3(at.xy, 0.0F);
    };
    const auto reprojection = [&] {
        const Reprojection_map_parameters parameters = parameters_of<Reprojection_map_parameters>(record);
        const Window from = lens_window(parameters.output, parameters.output_window);
        const Window into = lens_window(parameters.input, parameters.input_window);
        const float2 moved = reprojected(parameters.output, from, parameters.input, into, parameters.turn, at.xy);
        return present(moved) ? float3(moved, at.z) : float3(at.xy, 0.0F);
    };
    const auto displacement = [&] {
        const Displacement_map_parameters parameters = parameters_of<Displacement_map_parameters>(record);
        const device uchar* const field = payload_after<Displacement_map_parameters>(record);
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
    };
    const auto polar = [&] {
        const Polar_map_parameters parameters = parameters_of<Polar_map_parameters>(record);
        const float2 center = float2(parameters.center) * source;
        const float2 offset = (at.xy - center) / side;
        const float phase = 2.0F * at.x / source.x;
        return float3(parameters.inverse != 0U ? float2((M_PI_F + metal::precise::atan2(-offset.x, offset.y)) / math_tau, 2.0F * metal::fast::length(offset)) * source
                                               : center + float2(metal::sinpi(phase), -metal::cospi(phase)) * side * at.y / (2.0F * source.y),
            at.z);
    };
    const auto shaken = [&] {
        const Shaken_map_parameters parameters = parameters_of<Shaken_map_parameters>(record);
        const float time = parameters.time * parameters.shake.rate;
        const float4 channels = lanes(parameters.shake.seed, [&](const uint field) { return fbm(time, parameters.shake.octaves, field); });
        const float2 pivot = 0.5F * source;
        const float2 moved = transform(parameters.motion) * float3(at.xy, 1.0F);
        const float2 steadied = rotation(parameters.shake.rotation * channels.z) * (moved - float2(parameters.shake.amplitude) * side * channels.xy - pivot);
        const float zoom = parameters.shake.zoom > 0.0F && parameters.shake.zoom != 1.0F ? metal::fast::powr(parameters.shake.zoom, channels.w) : 1.0F;
        return float3(transform(parameters.placed) * float3(steadied / zoom + pivot, 1.0F), at.z);
    };
    switch (map.kind) {
    case coordinate_map_code_st_map:
        return st_map();
    case coordinate_map_code_offsets:
        return offsets();
    case coordinate_map_code_gradient:
        return gradient();
    case coordinate_map_code_composed:
        return at;
    case coordinate_map_code_planar:
        return planar();
    case coordinate_map_code_reprojection:
        return reprojection();
    case coordinate_map_code_displacement:
        return displacement();
    case coordinate_map_code_polar:
        return polar();
    case coordinate_map_code_shaken:
        return shaken();
    }
}

template <typename Finish>
inline auto mapped(const device uchar* const first, const device uchar* const end, const float2 pixel, const float2 output, const float2 source, const float share, const Finish finish) -> float4 {
    const float3 still = float3(pixel * (source / output), 1.0F);
    const auto bounded_point = [](const float3 moved, const float2 size, const Map_parameters map) {
        const float2 across = bounded(map.across, map.sampling, moved.x, size.x);
        const float2 down = bounded(map.down, map.sampling, moved.y, size.y);
        return float3(across.x, down.x, moved.z * across.y * down.y);
    };
    const auto tail = [&](const auto& self, const device uchar* const record) -> const device uchar* {
        const device uchar* const next = next_record(record);
        return next < end ? self(self, next) : record;
    };
    const auto unwarped = [&] {
        const Map_parameters map = parameters_of<Map_parameters>(tail(tail, first));
        return finish(bounded_point(still, source, map), map);
    };
    const auto followed = [&](const auto& self, const device uchar* const record, const float3 at) -> float4 {
        const Map_parameters map = parameters_of<Map_parameters>(record);
        const device uchar* const next = next_record(record);
        const bool last = next >= end;
        const float2 size = last ? source : output;
        const float3 traveled = traced(record, map, at, output, size);
        const float3 moved = last && share != 1.0F ? metal::mix(still, traveled, share) : traveled;
        const bool valid = present(moved);
        const float3 sample = valid ? bounded_point(moved, size, map) : float3(at.xy, 0.0F);
        return valid && !last ? self(self, next, sample) : finish(sample, map);
    };
    return first < end ? (share == 0.0F ? unwarped() : followed(followed, first, float3(pixel, 1.0F))) : finish(float3(pixel, 0.0F), Map_parameters{});
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void warped(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const device uchar* const buffer [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const Warped_parameters parameters = *reinterpret_cast<const device Warped_parameters*>(buffer);
    const uint2 position = grid_position(within, origin);
    const float2 pixel = float2(position) + 0.5F;
    const float2 destination = float2(texture_extent(output));
    const float2 source = float2(texture_extent(input));
    const float share = varied(parameters.share, pixel / destination);
    const auto weighed = [&](const device uchar* const record) -> metal::float2x4 {
        const float4 gains = float4(parameters_of<Warp_sample_parameters>(record).gains);
        const auto covered = [&](const float3 at, const Map_parameters map) -> float4 {
            return at.z > 0.0F ? at.z * sampled_associated(input, at.xy, map.sampling, map.reach, map.across, map.down) : float4(0.0F);
        };
        const auto contribution = [&] { return mapped(payload_after<Warp_sample_parameters>(record), next_record(record), pixel, destination, source, share, covered); };
        return metal::float2x4(metal::any(gains != 0.0F) ? metal::select(float4(0.0F), gains * contribution(), gains != 0.0F) : float4(0.0F), gains);
    };
    const auto gathered = [&](const auto& self, const metal::float2x4 sums, const device uchar* const record, const uint index) -> float4 {
        return index < parameters.samples ? self(self, sums + weighed(record), next_record(record), index + 1U) : safe_div(sums[0], sums[1]);
    };
    output.write(gathered(gathered, metal::float2x4(0.0F), step_after<Warped_parameters>(buffer), 0U), position);
}

[[kernel]] void st_map(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device uchar* const buffer [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const St_map_parameters parameters = *reinterpret_cast<const device St_map_parameters*>(buffer);
    const uint2 position = grid_position(within, origin);
    const float2 source = float2(parameters.width, parameters.height);
    const device uchar* const maps = step_after<St_map_parameters>(buffer);
    const auto coordinates = [&](const float3 at, const Map_parameters) -> float4 { return float4(at.x / source.x, 1.0F - at.y / source.y, at.zz); };
    output.write(mapped(maps + sizeof(metal_step_header), next_record(maps), float2(position) + 0.5F, float2(texture_extent(output)), source, 1.0F, coordinates), position);
}

[[kernel]] void fitted_edges(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Fitted_edges& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const metal_projection_parameters lens = parameters.lens;
    const float2 extent = extent_of(lens);
    const float along = float(position.x);
    const float2 pixel = position.y < 2U ? float2(float(position.y & 1U) * extent.x, along) : float2(along, float(position.y & 1U) * extent.y);
    const float2 normalized = to_window(lens, window_of(lens), pixel) * float2(1.0F, -1.0F);
    const float2 point = lens.has_distortion != 0U ? undistorted(lens.distortion, normalized) : normalized;
    output.write(metal::all(pixel <= extent) && present(point) ? float4(point, -point) : float4(INFINITY), position);
}
