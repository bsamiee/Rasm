#pragma once

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/projections.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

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

#ifdef __METAL_VERSION__
struct Traced {
    float2 point;
    float coverage;
    Map_parameters map;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto turned(const float2 point, const float angle) -> float2 {
    float cosine = 0.0F;
    const float sine = metal::sincos(angle, cosine);
    return point.x * float2(cosine, sine) + point.y * float2(-sine, cosine);
}

inline auto twirled(const Twirl_parameters twirl, const float2 offset) -> float2 {
    const float falloff = metal::smoothstep(0.0F, 1.0F, 1.0F - metal::powr(metal::length(offset) / twirl.radius, 1.0F / twirl.falloff));
    return turned(offset, twirl.angle * falloff * (0.5F + 0.5F * metal::cos(float(twirl.arms) * (metal::atan2(-offset.y, offset.x) - twirl.arm_offset))));
}

inline auto bulged(const Bulge_parameters bulge, const float2 offset) -> float2 {
    const float2 scaled = offset * float2(bulge.axes);
    const float reach = metal::length(scaled) / bulge.radius;
    if (!(reach > 0.0F && reach < 1.0F)) {
        return offset;
    }
    const float bent = bulge.amount >= 0.0F ? metal::mix(reach, 2.0F / M_PI_F * metal::asin(reach), bulge.amount) : metal::mix(reach, metal::sinpi(reach / 2.0F), -bulge.amount);
    return offset + scaled * (bent / reach - 1.0F);
}

inline auto waved(const Wave_parameters wave, const float2 offset) -> float2 {
    const uint field = seeded(wave.seed);
    const bool rings = wave.has_rings != 0;
    const float reach = rings ? metal::precise::length(offset) : 0.0F;
    if (rings && reach >= wave.radius) {
        return offset;
    }
    const float2 spoke = reach > 0.0F ? offset / reach : float2(1.0F, 0.0F);
    const float2 radial = rings ? turned(spoke, -wave.turn) : float2(0.0F);
    float2 sum = float2(0.0F);
    for (int index = 0; index < wave.count; ++index) {
        const float4 draw = uniforms(int4(0), branch(field, uint(index)));
        float2 axis = spoke;
        if (!rings) {
            const float heading = wave.direction + wave.spread * (float(index) - float(wave.count - 1) / 2.0F) / float(metal::max(wave.count - 1, 1));
            float cosine = 0.0F;
            const float sine = metal::sincos(heading, cosine);
            axis = float2(cosine, -sine);
        }
        const float length = metal::mix(wave.wavelength.x, wave.wavelength.y, draw.x);
        const float level = metal::mix(wave.amplitude.x, wave.amplitude.y, draw.y);
        sum += (rings ? radial : float2(axis.y, -axis.x)) * level * (2.0F * wave_level(wave.profile, metal::dot(offset, axis) / length + draw.z + wave.shift) - 1.0F);
    }
    return offset + float2(wave.amount) * sum * (rings ? 1.0F - reach / wave.radius : 1.0F) / float(wave.count);
}

inline auto turbulent(const Turbulence_parameters turbulence, const float2 offset) -> float2 {
    const uint field = seeded(turbulence.seed);
    const float4 point = float4(offset.x, -offset.y, 0.0F, 0.0F);
    return offset
           + float2(turbulence.amount)
                 * float2(noise_sample(turbulence.source, point, branch(field, 0U)).value - noise_sample(turbulence.source, point, branch(field, 1U)).value,
                          noise_sample(turbulence.source, point, branch(field, 2U)).value - noise_sample(turbulence.source, point, branch(field, 3U)).value);
}

inline auto mirrored(const Kaleidoscope_parameters kaleidoscope, const float2 offset) -> float2 {
    const float axis = kaleidoscope.rotation + M_PI_F / float(kaleidoscope.count);
    const float period = 2.0F * M_PI_F / float(kaleidoscope.count);
    const float angle = metal::atan2(-offset.y, offset.x) - axis;
    const float folded_angle = axis - metal::abs(angle - period * metal::rint(angle / period));
    return float2(metal::cos(folded_angle), -metal::sin(folded_angle)) * metal::length(offset) / kaleidoscope.zoom;
}

inline auto displaced(const device uchar* const field, const Displacement_code code, const float2 offset) -> float2 {
    switch (code) {
    case displacement_code_twirl:
        return twirled(parameters_of<Twirl_parameters>(field), offset);
    case displacement_code_bulge:
        return bulged(parameters_of<Bulge_parameters>(field), offset);
    case displacement_code_wave:
        return waved(parameters_of<Wave_parameters>(field), offset);
    case displacement_code_turbulence:
        return turbulent(parameters_of<Turbulence_parameters>(field), offset);
    case displacement_code_kaleidoscope:
        return mirrored(parameters_of<Kaleidoscope_parameters>(field), offset);
    }
}

inline auto shaken(const Shaken_map_parameters parameters, const float2 point, const float2 size) -> float2 {
    const uint field = seeded(parameters.shake.seed);
    const float4 time = float4(parameters.time * parameters.shake.rate, 0.0F, 0.0F, 0.0F);
    const float4 channels = float4(fbm(1, time, parameters.shake.octaves, branch(field, 0U)),
                                   fbm(1, time, parameters.shake.octaves, branch(field, 1U)),
                                   fbm(1, time, parameters.shake.octaves, branch(field, 2U)),
                                   fbm(1, time, parameters.shake.octaves, branch(field, 3U)));
    const float2 pivot = 0.5F * size;
    const float2 moved = transform(parameters.motion) * float3(point, 1.0F);
    const float2 steadied =
        turned(moved - float2(parameters.shake.amplitude) * metal::min(size.x, size.y) * channels.xy - pivot, parameters.shake.rotation * channels.z) / metal::powr(parameters.shake.zoom, channels.w);
    return transform(parameters.placed) * float3(steadied + pivot, 1.0F);
}

inline auto traced(const device uchar* const record, const Traced at, const float2 output, const float2 source) -> Traced {
    const device Map_parameters& map = parameters_of<Map_parameters>(record);
    switch (map.kind) {
    case coordinate_map_code_st_map: {
        const device St_map_map_parameters& st = parameters_of<St_map_map_parameters>(record);
        const float4 read =
            bilinear(st.coordinates, at.point * float2(st.coordinates.get_width(), st.coordinates.get_height()) / output, rasm_metal_wrap_mode_code_clamp, rasm_metal_wrap_mode_code_clamp);
        return {float2(read.x, 1.0F - read.y) * source, at.coverage * read.w, map};
    }
    case coordinate_map_code_offsets: {
        const device Offsets_map_parameters& offsets = parameters_of<Offsets_map_parameters>(record);
        const float4 shift = transform(offsets.gain) * sampled(offsets.plane, at.point, map.sampling, map.reach, rasm_metal_wrap_mode_code_clamp, rasm_metal_wrap_mode_code_clamp);
        return {at.point + shift.xy, at.coverage * shift.w, map};
    }
    case coordinate_map_code_gradient: {
        const device Gradient_map_parameters& gradient = parameters_of<Gradient_map_parameters>(record);
        float2 sobel = float2(0.0F);
        for (int tap = 0; tap < 9; ++tap) {
            const int2 step = int2(tap % 3 - 1, tap / 3 - 1);
            const float2 weight = float2(step) * (2.0F - float2(metal::abs(step.yx)));
            sobel += tap == 4 ? float2(0.0F) : weight * sampled(gradient.height, at.point + float2(step), map.sampling, map.reach, rasm_metal_wrap_mode_code_clamp, rasm_metal_wrap_mode_code_clamp).z;
        }
        const float4 plane = metal::is_null_texture(gradient.plane) ? float4(0.0F, 0.0F, 0.0F, 1.0F)
                                                                    : sampled(gradient.plane, at.point, map.sampling, map.reach, rasm_metal_wrap_mode_code_clamp, rasm_metal_wrap_mode_code_clamp);
        return {at.point + plane.xy + transform(gradient.gain) * float3(sobel, 1.0F), at.coverage * plane.w, map};
    }
    case coordinate_map_code_composed:
        return {at.point, at.coverage, map};
    case coordinate_map_code_planar: {
        const float4 mapped = transform(parameters_of<Planar_map_parameters>(record).homography) * float4(at.point, 0.0F, 1.0F);
        return {mapped.w > 0.0F ? mapped.xy / mapped.w : at.point, mapped.w > 0.0F ? at.coverage : 0.0F, map};
    }
    case coordinate_map_code_reprojection: {
        const device Reprojection_map_parameters& reprojection = parameters_of<Reprojection_map_parameters>(record);
        const Optional<Window> from =
            reprojection.output.kind == rasm_metal_projection_code_fitted ? fitted_window(reprojection.output, reprojection.output_window) : Optional<Window>{window_of(reprojection.output), true};
        const Optional<Window> into =
            reprojection.input.kind == rasm_metal_projection_code_fitted ? fitted_window(reprojection.input, reprojection.input_window) : Optional<Window>{window_of(reprojection.input), true};
        if (!from.has_value || !into.has_value) {
            return {at.point, 0.0F, map};
        }
        const Optional<float2> moved = reprojected(reprojection.output, from.value, reprojection.input, into.value, reprojection.turn, at.point);
        return {moved.has_value ? moved.value : at.point, moved.has_value ? at.coverage : 0.0F, map};
    }
    case coordinate_map_code_displacement: {
        const device Displacement_map_parameters& displacement = parameters_of<Displacement_map_parameters>(record);
        const float2 center = float2(displacement.center) * source;
        const float side = metal::min(source.x, source.y);
        return {center + displaced(records_after(displacement), displacement.field, (at.point - center) / side) * side, at.coverage, map};
    }
    case coordinate_map_code_polar: {
        const device Polar_map_parameters& polar = parameters_of<Polar_map_parameters>(record);
        const float2 center = float2(polar.center) * source;
        const float side = metal::min(source.x, source.y);
        const float2 offset = (at.point - center) / side;
        const float angle = 2.0F * M_PI_F * at.point.x / source.x;
        return {polar.inverse != 0 ? float2((M_PI_F + metal::atan2(-offset.x, offset.y)) / (2.0F * M_PI_F), 2.0F * metal::length(offset)) * source
                                   : center + float2(metal::sin(angle), -metal::cos(angle)) * side * at.point.y / (2.0F * source.y),
                at.coverage,
                map};
    }
    case coordinate_map_code_shaken:
        return {shaken(parameters_of<Shaken_map_parameters>(record), at.point, source), at.coverage, map};
    }
}

inline auto mapped(const device uchar* const first, const device uchar* const end, const float2 pixel, const float2 output, const float2 source) -> Traced {
    Traced at = {pixel, 1.0F, parameters_of<Map_parameters>(first)};
    for (const device uchar* record = first; record < end;) {
        const device uchar* const next = next_record(record);
        const float2 size = next < end ? output : source;
        const Traced moved = traced(record, at, output, size);
        if (!metal::all(metal::isfinite(moved.point)) || !metal::isfinite(moved.coverage)) {
            return {at.point, 0.0F, moved.map};
        }
        const Folded across = bounded(moved.map.across, moved.map.sampling, moved.point.x, size.x);
        const Folded down = bounded(moved.map.down, moved.map.sampling, moved.point.y, size.y);
        at = {float2(across.point, down.point), moved.coverage * across.weight * down.weight, moved.map};
        record = next;
    }
    return at;
}
#endif
