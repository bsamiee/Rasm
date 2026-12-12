#pragma once

#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Coordinate_map_code {
    coordinate_map_code_st_map,
    coordinate_map_code_offsets,
    coordinate_map_code_gradient,
    coordinate_map_code_composed,
    coordinate_map_code_planar,
    coordinate_map_code_reprojection,
    coordinate_map_code_displacement,
    coordinate_map_code_polar,
    coordinate_map_code_shaken,
} Coordinate_map_code;

typedef enum Displacement_code {
    displacement_code_twirl,
    displacement_code_bulge,
    displacement_code_wave,
    displacement_code_turbulence,
    displacement_code_kaleidoscope,
} Displacement_code;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Warped_parameters {
    uint32_t samples;
} Warped_parameters;

typedef struct Warp_sample_parameters {
    packed_float4 gains;
} Warp_sample_parameters;

typedef struct Map_parameters {
    Coordinate_map_code kind;
    rasm_metal_sampling_code sampling;
    rasm_metal_wrap_mode_code across;
    rasm_metal_wrap_mode_code down;
    int32_t reach;
} Map_parameters;

typedef struct St_map_map_parameters {
    Map_parameters map;
    rasm_metal_table_texture coordinates;
} St_map_map_parameters;

typedef struct Offsets_map_parameters {
    Map_parameters map;
    rasm_metal_table_texture plane;
    rasm_metal_packed_float4x4 gain;
} Offsets_map_parameters;

typedef struct Gradient_map_parameters {
    Map_parameters map;
    rasm_metal_table_texture height;
    rasm_metal_packed_float3x2 gain;
    rasm_metal_table_texture plane;
} Gradient_map_parameters;

typedef struct Planar_map_parameters {
    Map_parameters map;
    rasm_metal_packed_float4x4 homography;
} Planar_map_parameters;

typedef struct Reprojection_map_parameters {
    Map_parameters map;
    rasm_metal_projection_parameters output;
    rasm_metal_projection_parameters input;
    rasm_metal_packed_quaternion turn;
    rasm_metal_table_texture output_window;
    rasm_metal_table_texture input_window;
} Reprojection_map_parameters;

typedef struct Fitted_edges {
    rasm_metal_projection_parameters lens;
} Fitted_edges;

typedef struct Displacement_map_parameters {
    Map_parameters map;
    packed_float2 center;
    Displacement_code field;
} Displacement_map_parameters;

typedef struct Polar_map_parameters {
    Map_parameters map;
    uint32_t inverse;
    packed_float2 center;
} Polar_map_parameters;

typedef struct Pose_shake_parameters {
    float rate;
    packed_float2 amplitude;
    float rotation;
    float zoom;
    rasm_metal_octaves_parameters octaves;
    rasm_metal_seed_parameters seed;
} Pose_shake_parameters;

typedef struct Shaken_map_parameters {
    Map_parameters map;
    Pose_shake_parameters shake;
    float time;
    rasm_metal_packed_float3x2 motion;
    rasm_metal_packed_float3x2 placed;
} Shaken_map_parameters;

typedef struct Twirl_parameters {
    float angle;
    float radius;
    float falloff;
    int32_t arms;
    float arm_offset;
} Twirl_parameters;

typedef struct Bulge_parameters {
    float amount;
    packed_float2 axes;
    float radius;
} Bulge_parameters;

typedef struct Wave_parameters {
    rasm_metal_wave_profile_code profile;
    int32_t count;
    packed_float2 wavelength;
    packed_float2 amplitude;
    packed_float2 amount;
    float direction;
    float spread;
    float shift;
    uint32_t has_rings;
    float turn;
    float radius;
    rasm_metal_seed_parameters seed;
} Wave_parameters;

typedef struct Turbulence_parameters {
    rasm_metal_noise_source_parameters source;
    packed_float2 amount;
    rasm_metal_seed_parameters seed;
} Turbulence_parameters;

typedef struct Kaleidoscope_parameters {
    int32_t count;
    float rotation;
    float zoom;
} Kaleidoscope_parameters;

typedef struct St_map_parameters {
    uint32_t width;
    uint32_t height;
} St_map_parameters;

typedef struct Surface_parameters {
    float scale;
    float time;
    rasm_metal_seed_parameters seed;
} Surface_parameters;

typedef struct Surface_raindrops_parameters {
    Surface_parameters surface;
    float density;
    float size;
    float variation;
    float softness;
    float lens;
    float trails;
    float direction;
    float fall;
} Surface_raindrops_parameters;

typedef struct Surface_frosted_parameters {
    Surface_parameters surface;
    rasm_metal_octaves_parameters octaves;
} Surface_frosted_parameters;

typedef struct Spread_block {
    int32_t width;
    int32_t height;
    int32_t left;
    int32_t top;
} Spread_block;

#ifdef __METAL_VERSION__
struct Traced {
    float2 point;
    float coverage;
    Map_parameters map;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto displaced(const float2 offset, const Twirl_parameters twirl) -> float2 {
    const float falloff = metal::smoothstep(0.0F, 1.0F, 1.0F - metal::powr(metal::length(offset) / twirl.radius, 1.0F / twirl.falloff));
    const float phase = metal::precise::atan2(-offset.y, offset.x) - twirl.arm_offset;
    return rotation(twirl.angle * falloff * (0.5F + 0.5F * metal::cos(float(twirl.arms) * phase))) * offset;
}

inline auto displaced(const float2 offset, const Bulge_parameters bulge) -> float2 {
    const float2 scaled = offset * float2(bulge.axes);
    const float reach = metal::length(scaled) / bulge.radius;
    const auto bent = [&] {
        const float level = bulge.amount >= 0.0F ? metal::mix(reach, M_2_PI_F * metal::asin(reach), bulge.amount) : metal::mix(reach, metal::sinpi(reach / 2.0F), -bulge.amount);
        return offset + scaled * (level / reach - 1.0F);
    };
    return reach > 0.0F && reach < 1.0F ? bent() : offset;
}

inline auto displaced(const float2 offset, const Wave_parameters wave) -> float2 {
    const bool rings = wave.has_rings != 0;
    const float reach = rings ? metal::precise::length(offset) : 0.0F;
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
    const auto drawn = [&](const auto& self, const float4 held, const uint lane) __attribute__((always_inline)) -> float4 {
        const float4 placed = metal::select(held, float4(noise_sample(turbulence.source, point, branch(field, lane)).value), uint4(0U, 1U, 2U, 3U) == lane);
        return lane < 3U ? self(self, placed, lane + 1U) : placed;
    };
    const float4 levels = drawn(drawn, float4(0.0F), 0U);
    return offset + float2(turbulence.amount) * (levels.xz - levels.yw);
}

inline auto displaced(const float2 offset, const Kaleidoscope_parameters kaleidoscope) -> float2 {
    const float axis = kaleidoscope.rotation + M_PI_F / float(kaleidoscope.count);
    const float period = 2.0F * M_PI_F / float(kaleidoscope.count);
    const float angle = metal::precise::atan2(-offset.y, offset.x) - axis;
    const float folded_angle = axis - metal::abs(angle - period * metal::rint(angle / period));
    return bearing(-folded_angle) * metal::length(offset) / kaleidoscope.zoom;
}

inline auto displaced(const device uchar* const payload, const Displacement_code code, const float2 offset) -> float2 {
    switch (code) {
    case displacement_code_twirl:
        return displaced(offset, parameters_of<Twirl_parameters>(payload));
    case displacement_code_bulge:
        return displaced(offset, parameters_of<Bulge_parameters>(payload));
    case displacement_code_wave:
        return displaced(offset, parameters_of<Wave_parameters>(payload));
    case displacement_code_turbulence:
        return displaced(offset, parameters_of<Turbulence_parameters>(payload));
    case displacement_code_kaleidoscope:
        return displaced(offset, parameters_of<Kaleidoscope_parameters>(payload));
    }
    return offset;
}

inline auto traced(const device uchar* const record, const float3 at, const float2 output, const float2 source) -> Traced {
    const Map_parameters map = parameters_of<Map_parameters>(record);
    const float side = metal::min(source.x, source.y);
    const auto kept = [&](const float2 point, const bool valid) -> Traced { return {metal::select(at.xy, point, bool2(valid)), metal::select(0.0F, at.z, valid), map}; };
    switch (map.kind) {
    case coordinate_map_code_st_map: {
        const St_map_map_parameters st = parameters_of<St_map_map_parameters>(record);
        const float4 read =
            bilinear(st.coordinates, at.xy * float2(st.coordinates.get_width(), st.coordinates.get_height()) / output, rasm_metal_wrap_mode_code_clamp, rasm_metal_wrap_mode_code_clamp);
        return {float2(read.x, 1.0F - read.y) * source, at.z * read.w, map};
    }
    case coordinate_map_code_offsets: {
        const Offsets_map_parameters offsets = parameters_of<Offsets_map_parameters>(record);
        const float4 shift = transform(offsets.gain) * sampled(offsets.plane, at.xy, map.sampling, map.reach, rasm_metal_wrap_mode_code_clamp, rasm_metal_wrap_mode_code_clamp);
        return {at.xy + shift.xy, at.z * shift.w, map};
    }
    case coordinate_map_code_gradient: {
        const Gradient_map_parameters gradient = parameters_of<Gradient_map_parameters>(record);
        const auto slope = [&](const auto& self, const float2 sum, const int tap) __attribute__((always_inline)) -> float2 {
            const int2 step = int2(tap % 3 - 1, tap / 3 - 1);
            const float2 weight = float2(step) * (2.0F - float2(metal::abs(step.yx)));
            return tap < 9 ? self(self,
                                 sum + weight * sampled(gradient.height, at.xy + float2(step), map.sampling, map.reach, rasm_metal_wrap_mode_code_clamp, rasm_metal_wrap_mode_code_clamp).z,
                                 tap + 1 + int(tap == 3))
                           : sum;
        };
        const float4 plane = metal::is_null_texture(gradient.plane) ? float4(0.0F, 0.0F, 0.0F, 1.0F)
                                                                    : sampled(gradient.plane, at.xy, map.sampling, map.reach, rasm_metal_wrap_mode_code_clamp, rasm_metal_wrap_mode_code_clamp);
        return {at.xy + plane.xy + transform(gradient.gain) * float3(slope(slope, float2(0.0F), 0), 1.0F), at.z * plane.w, map};
    }
    case coordinate_map_code_composed:
        return {at.xy, at.z, map};
    case coordinate_map_code_planar: {
        const float4 mapped = transform(parameters_of<Planar_map_parameters>(record).homography) * float4(at.xy, 0.0F, 1.0F);
        return kept(mapped.xy / mapped.w, mapped.w > 0.0F);
    }
    case coordinate_map_code_reprojection: {
        const Reprojection_map_parameters reprojection = parameters_of<Reprojection_map_parameters>(record);
        const Optional<Window> from = lens_window(reprojection.output, reprojection.output_window);
        const Optional<Window> into = lens_window(reprojection.input, reprojection.input_window);
        const Optional<float2> moved =
            from.has_value && into.has_value ? reprojected(reprojection.output, from.value, reprojection.input, into.value, reprojection.turn, at.xy) : Optional<float2>{at.xy, false};
        return kept(moved.value, moved.has_value);
    }
    case coordinate_map_code_displacement: {
        const Displacement_map_parameters displacement = parameters_of<Displacement_map_parameters>(record);
        const float2 center = float2(displacement.center) * source;
        return {center + displaced(payload_after<Displacement_map_parameters>(record), displacement.field, (at.xy - center) / side) * side, at.z, map};
    }
    case coordinate_map_code_polar: {
        const Polar_map_parameters polar = parameters_of<Polar_map_parameters>(record);
        const float2 center = float2(polar.center) * source;
        const float2 offset = (at.xy - center) / side;
        const float phase = 2.0F * at.x / source.x;
        return {polar.inverse != 0 ? float2((M_PI_F + metal::precise::atan2(-offset.x, offset.y)) / (2.0F * M_PI_F), 2.0F * metal::length(offset)) * source
                                   : center + float2(metal::sinpi(phase), -metal::cospi(phase)) * side * at.y / (2.0F * source.y),
            at.z,
            map};
    }
    case coordinate_map_code_shaken: {
        const Shaken_map_parameters shaken = parameters_of<Shaken_map_parameters>(record);
        const uint field = seeded(shaken.shake.seed);
        const float4 time = float4(shaken.time * shaken.shake.rate, 0.0F, 0.0F, 0.0F);
        const auto drawn = [&](const auto& self, const float4 held, const uint lane) __attribute__((always_inline)) -> float4 {
            const float4 placed = metal::select(held, float4(fbm(1, time, shaken.shake.octaves, branch(field, lane))), uint4(0U, 1U, 2U, 3U) == lane);
            return lane < 3U ? self(self, placed, lane + 1U) : placed;
        };
        const float4 channels = drawn(drawn, float4(0.0F), 0U);
        const float2 pivot = 0.5F * source;
        const float2 moved = transform(shaken.motion) * float3(at.xy, 1.0F);
        const float2 steadied = (rotation(shaken.shake.rotation * channels.z) * (moved - float2(shaken.shake.amplitude) * side * channels.xy - pivot)) / metal::powr(shaken.shake.zoom, channels.w);
        return {transform(shaken.placed) * float3(steadied + pivot, 1.0F), at.z, map};
    }
    }
}

inline auto mapped(const device uchar* const first, const device uchar* const end, const float2 pixel, const float2 output, const float2 source) -> Traced {
    const auto traced_steps = [&](const auto& self, const device uchar* record, const float3 at) -> uint4 {
        const device uchar* const next = next_record(record);
        const float2 size = next < end ? output : source;
        const Traced moved = traced(record, at, output, size);
        const bool valid = metal::all(metal::isfinite(moved.point)) && metal::isfinite(moved.coverage);
        const auto bounded_point = [&] {
            const float2 across = bounded(moved.map.across, moved.map.sampling, moved.point.x, size.x);
            const float2 down = bounded(moved.map.down, moved.map.sampling, moved.point.y, size.y);
            return float3(across.x, down.x, moved.coverage * across.y * down.y);
        };
        const float3 sample = valid ? bounded_point() : float3(at.xy, 0.0F);
        return valid && next < end ? self(self, next, sample) : uint4(as_type<uint3>(sample), uint(record - first));
    };
    const auto resolved = [&]() -> Traced {
        const uint4 last = traced_steps(traced_steps, first, float3(pixel, 1.0F));
        const float3 sample = as_type<float3>(last.xyz);
        return {sample.xy, sample.z, parameters_of<Map_parameters>(first + last.w)};
    };
    return first < end ? resolved() : Traced{pixel, 0.0F, {}};
}
#endif
