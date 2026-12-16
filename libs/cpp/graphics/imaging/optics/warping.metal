#include <metal_stdlib>

#include "graphics/imaging/optics/maps.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/varying.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Draw>
inline auto lanes(const Draw draw) -> float4 {
    const auto drawn = [&](const auto& self, const float4 held, const uint lane) __attribute__((always_inline)) -> float4 {
        const float4 placed = metal::select(held, float4(draw(lane)), uint4(0U, 1U, 2U, 3U) == lane);
        return lane < 3U ? self(self, placed, lane + 1U) : placed;
    };
    return drawn(drawn, float4(0.0F), 0U);
}

// --- [DISPLACEMENTS]

inline auto displaced(const float2 offset, const Twirl_parameters twirl) -> float2 {
    const float reach = metal::max(metal::fast::length(offset) / twirl.radius, FLT_MIN);
    const float falloff = metal::smoothstep(0.0F, 1.0F, 1.0F - metal::fast::powr(reach, 1.0F / twirl.falloff));
    const float phase = metal::precise::atan2(-offset.y, offset.x) - twirl.arm_offset;
    return rotation(twirl.angle * falloff * (0.5F + 0.5F * metal::cos(float(twirl.arms) * phase))) * offset;
}

inline auto displaced(const float2 offset, const Bulge_parameters bulge) -> float2 {
    const float2 scaled = offset * float2(bulge.axes);
    const float reach = metal::fast::length(scaled) / bulge.radius;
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
    const uint field = seeded(turbulence.seed);
    const float4 point = float4(offset.x, -offset.y, 0.0F, 0.0F);
    const float4 levels = lanes([&](const uint lane) __attribute__((always_inline)) { return noise_sample(turbulence.source, point, branch(field, lane)).value; });
    return offset + float2(turbulence.amount) * (levels.xz - levels.yw);
}

inline auto displaced(const float2 offset, const Kaleidoscope_parameters kaleidoscope) -> float2 {
    const float period = math_tau / float(kaleidoscope.count);
    const float axis = kaleidoscope.rotation + period / 2.0F;
    const float angle = metal::precise::atan2(-offset.y, offset.x) - axis;
    return bearing(metal::abs(angle - period * metal::rint(angle / period)) - axis) * metal::fast::length(offset) / kaleidoscope.zoom;
}

// --- [MAPS]

inline auto traced(const device uchar* const record, const Map_parameters map, const float3 at, const float2 output, const float2 source) -> float3 {
    const float side = metal::min(source.x, source.y);
    const auto plane_sample = [&](const rasm_metal_table_texture plane, const float2 point)
                                  __attribute__((always_inline)) { return sampled(plane, point, map.sampling, map.reach, rasm_metal_wrap_mode_code_clamp, rasm_metal_wrap_mode_code_clamp); };
    const auto st_map = [&] {
        const rasm_metal_table_texture coordinates = parameters_of<St_map_map_parameters>(record).coordinates;
        const float4 read = bilinear(coordinates, at.xy * float2(texture_extent(coordinates)) / output, rasm_metal_wrap_mode_code_clamp, rasm_metal_wrap_mode_code_clamp);
        return float3(float2(read.x, 1.0F - read.y) * source, at.z * read.w);
    };
    const auto offsets = [&] {
        const Offsets_map_parameters parameters = parameters_of<Offsets_map_parameters>(record);
        const float4 shift = transform(parameters.gain) * plane_sample(parameters.plane, at.xy);
        return float3(at.xy + shift.xy, at.z * shift.w);
    };
    const auto gradient = [&] {
        const Gradient_map_parameters parameters = parameters_of<Gradient_map_parameters>(record);
        const auto slope = [&](const auto& self, const float2 sum, const int tap) __attribute__((always_inline)) -> float2 {
            const int2 step = int2(tap % 3 - 1, tap / 3 - 1);
            const float2 weight = float2(step) * (2.0F - float2(metal::abs(step.yx)));
            return tap < 9 ? self(self, sum + weight * plane_sample(parameters.height, at.xy + float2(step)).z, tap + 1 + int(tap == 3)) : sum;
        };
        const float4 plane = metal::is_null_texture(parameters.plane) ? float4(0.0F, 0.0F, 0.0F, 1.0F) : plane_sample(parameters.plane, at.xy);
        return float3(at.xy + plane.xy + transform(parameters.gain) * float3(slope(slope, float2(0.0F), 0), 1.0F), at.z * plane.w);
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
        return float3(center + move() * side, at.z);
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
        const uint field = seeded(parameters.shake.seed);
        const float time = parameters.time * parameters.shake.rate;
        const float4 channels = lanes([&](const uint lane) __attribute__((always_inline)) { return fbm(time, parameters.shake.octaves, branch(field, lane)); });
        const float2 pivot = 0.5F * source;
        const float2 moved = transform(parameters.motion) * float3(at.xy, 1.0F);
        const float2 steadied = rotation(parameters.shake.rotation * channels.z) * (moved - float2(parameters.shake.amplitude) * side * channels.xy - pivot);
        return float3(transform(parameters.placed) * float3(steadied / metal::fast::powr(parameters.shake.zoom, channels.w) + pivot, 1.0F), at.z);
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
    const auto followed = [&](const auto& self, const device uchar* const record, const float3 at) -> float4 {
        const Map_parameters map = parameters_of<Map_parameters>(record);
        const device uchar* const next = next_record(record);
        const float2 size = next < end ? output : source;
        const float3 traveled = traced(record, map, at, output, size);
        const float3 moved = next < end || share == 1.0F ? traveled : share == 0.0F ? still : metal::mix(still, traveled, share);
        const bool valid = metal::all(metal::isfinite(moved));
        const auto bounded_point = [&] {
            const float2 across = bounded(map.across, map.sampling, moved.x, size.x);
            const float2 down = bounded(map.down, map.sampling, moved.y, size.y);
            return float3(across.x, down.x, moved.z * across.y * down.y);
        };
        const float3 sample = valid ? bounded_point() : float3(at.xy, 0.0F);
        return valid && next < end ? self(self, next, sample) : finish(sample, map);
    };
    return first < end ? followed(followed, first, float3(pixel, 1.0F)) : finish(float3(pixel, 0.0F), Map_parameters{});
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void warped(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const device uchar* const buffer [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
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
    const auto resolved = [](const metal::float2x4 sums) {
        const bool4 empty = sums[1] == 0.0F;
        return metal::select(sums[0] / metal::select(sums[1], float4(1.0F), empty), float4(0.0F), empty);
    };
    const auto gathered = [&](const auto& self, const metal::float2x4 sums, const device uchar* const record, const uint index) -> float4 {
        return index < parameters.samples ? self(self, sums + weighed(record), next_record(record), index + 1U) : resolved(sums);
    };
    output.write(gathered(gathered, metal::float2x4(0.0F), step_after<Warped_parameters>(buffer), 0U), position);
}

[[kernel]] void st_map(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device uchar* const buffer [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const St_map_parameters parameters = *reinterpret_cast<const device St_map_parameters*>(buffer);
    const uint2 position = grid_position(within, origin);
    const float2 source = float2(parameters.width, parameters.height);
    const device uchar* const maps = step_after<St_map_parameters>(buffer);
    const auto coordinates = [&](const float3 at, const Map_parameters) -> float4 { return float4(at.x / source.x, 1.0F - at.y / source.y, at.zz); };
    output.write(mapped(maps + sizeof(rasm_metal_step_header), next_record(maps), float2(position) + 0.5F, float2(texture_extent(output)), source, 1.0F, coordinates), position);
}

[[kernel]] void fitted_edges(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Fitted_edges& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const rasm_metal_projection_parameters lens = parameters.lens;
    const float2 extent = extent_of(lens);
    const float along = float(position.x);
    const float2 pixel = position.y < 2U ? float2(float(position.y & 1U) * extent.x, along) : float2(along, float(position.y & 1U) * extent.y);
    const float2 normalized = to_window(lens, window_of(lens), pixel) * float2(1.0F, -1.0F);
    const float2 point = lens.has_distortion != 0U ? undistorted(lens.distortion, normalized) : normalized;
    output.write(metal::all(pixel <= extent) && present(point) ? float4(point, -point) : float4(INFINITY), position);
}
