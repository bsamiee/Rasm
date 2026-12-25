#pragma once

#include "../../shading/projections.h"
#include "../../shading/sampling.h"
#include "../../shading/varying.h"
#include "displacements.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { warp_sample_limit = 256, warp_map_limit = 32, warp_axis_limit = 33 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Coordinate_map_code : uint32_t {
    coordinate_map_code_st_map,
    coordinate_map_code_offsets,
    coordinate_map_code_gradient,
    coordinate_map_code_composed,
    coordinate_map_code_planar,
    coordinate_map_code_reprojection,
    coordinate_map_code_displacement,
    coordinate_map_code_polar,
    coordinate_map_code_shaken,
    coordinate_map_code_grid
} Coordinate_map_code;

typedef struct Warped_parameters {
    metal_varying_parameters share;
    uint32_t samples;
    uint32_t reserved;
} Warped_parameters;

typedef struct Warp_sample_parameters {
    packed_float4 gains;
} Warp_sample_parameters;

typedef struct St_map_parameters {
    uint32_t width;
    uint32_t height;
} St_map_parameters;

typedef struct Fitted_edges {
    metal_projection_parameters lens;
} Fitted_edges;

typedef struct Map_parameters {
    Coordinate_map_code kind;
    metal_sampling_code sampling;
    metal_wrap_mode_code across;
    metal_wrap_mode_code down;
    int32_t reach;
} Map_parameters;

typedef struct St_map_map_parameters {
    Map_parameters map;
    metal_table_texture coordinates;
} St_map_map_parameters;

typedef struct Offsets_map_parameters {
    Map_parameters map;
    metal_table_texture plane;
    metal_packed_float4x4 gain;
} Offsets_map_parameters;

typedef struct Gradient_map_parameters {
    Map_parameters map;
    metal_table_texture height;
    metal_packed_float3x2 gain;
    metal_table_texture plane;
    metal_table_texture light;
    float refraction;
    float dispersion;
} Gradient_map_parameters;

typedef struct Planar_map_parameters {
    Map_parameters map;
    metal_packed_float4x4 homography;
} Planar_map_parameters;

typedef struct Reprojection_map_parameters {
    Map_parameters map;
    metal_projection_parameters output;
    metal_projection_parameters input;
    metal_packed_quaternion turn;
    metal_table_texture output_window;
    metal_table_texture input_window;
} Reprojection_map_parameters;

typedef struct Displacement_map_parameters {
    Map_parameters map;
    packed_float2 center;
    Displacement_code field;
} Displacement_map_parameters;

typedef struct Polar_map_parameters {
    Map_parameters map;
    uint32_t inverse;
    packed_float2 center;
    float feather;
} Polar_map_parameters;

typedef struct Shaken_map_parameters {
    Map_parameters map;
    Pose_shake_parameters shake;
    float time;
    metal_packed_float3x2 motion;
    metal_packed_float3x2 placed;
} Shaken_map_parameters;

typedef struct Grid_map_parameters {
    Map_parameters map;
    metal_table_texture points MEANING("Control points from corner to corner, each the place in the source it shows, 0 to 1");
} Grid_map_parameters;

static_assert(sizeof(Warped_parameters) == 24U && alignof(Warped_parameters) == 8U);
static_assert(sizeof(Warp_sample_parameters) == 16U && alignof(Warp_sample_parameters) == 4U);
static_assert(sizeof(St_map_parameters) == 8U && alignof(St_map_parameters) == 4U);
static_assert(sizeof(Fitted_edges) == 88U && alignof(Fitted_edges) == 4U);
static_assert(sizeof(Map_parameters) == 20U && alignof(Map_parameters) == 4U);
static_assert(sizeof(St_map_map_parameters) == 32U && alignof(St_map_map_parameters) == 8U);
static_assert(sizeof(Offsets_map_parameters) == 96U && alignof(Offsets_map_parameters) == 8U);
static_assert(sizeof(Gradient_map_parameters) == 80U && alignof(Gradient_map_parameters) == 8U);
static_assert(sizeof(Planar_map_parameters) == 84U && alignof(Planar_map_parameters) == 4U);
static_assert(sizeof(Reprojection_map_parameters) == 232U && alignof(Reprojection_map_parameters) == 8U);
static_assert(sizeof(Displacement_map_parameters) == 32U && alignof(Displacement_map_parameters) == 4U);
static_assert(sizeof(Polar_map_parameters) == 36U && alignof(Polar_map_parameters) == 4U);
static_assert(sizeof(Shaken_map_parameters) == 128U && alignof(Shaken_map_parameters) == 4U);
static_assert(sizeof(Grid_map_parameters) == 32U && alignof(Grid_map_parameters) == 8U);
static_assert(__builtin_offsetof(Warped_parameters, share) == 0U && __builtin_offsetof(Warped_parameters, samples) == 16U);
static_assert(__builtin_offsetof(St_map_map_parameters, coordinates) == 24U && __builtin_offsetof(Offsets_map_parameters, plane) == 24U);
static_assert(__builtin_offsetof(Gradient_map_parameters, height) == 24U && __builtin_offsetof(Gradient_map_parameters, plane) == 56U);
static_assert(__builtin_offsetof(Reprojection_map_parameters, output_window) == 216U && __builtin_offsetof(Reprojection_map_parameters, input_window) == 224U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

struct Warp_frame {
    float2 output;
    float2 source;
};

// --- [COORDINATES]

static inline auto shortest_way(const float2 delta, const float2 period, const bool2 periodic) -> float2 {
    return metal::any(periodic) ? metal::select(delta, delta - period * metal::rint(delta / period), periodic) : delta;
}

static inline auto planar_point(const metal::float4x4 matrix, const float2 at) -> float3 {
    const float4 moved = matrix * float4(at, 0.0F, 1.0F);
    return moved.w > 0.0F && present(moved) ? float3(moved.xy / moved.w, 1.0F) : float3(at, 0.0F);
}

template <uint Most, typename Light>
[[gnu::always_inline]] static inline auto footprint_average(const uint2 taps, const Light light) -> float4 {
    return fold(Steps<Most * Most>(taps.x * taps.y), float4(0.0F), [&](const uint index, const float4 held) {
        return held + light((float2(uint2(index % taps.x, index / taps.x)) + 0.5F) / float2(taps) - 0.5F);
    }) / float(taps.x * taps.y);
}

// --- [MAPS]

static inline auto periodic_axes(const Map_parameters map) -> bool2 { return bool2(map.across == metal_wrap_mode_code_periodic, map.down == metal_wrap_mode_code_periodic); }

static inline auto plane_sample(const metal_table_texture plane, const Map_parameters map, const float2 at, const float2 extent) -> float4 {
    return sampled(plane, at / extent * float2(texture_extent(plane)), map.sampling, map.reach, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp);
}

template <typename First, typename... Rest, typename Visit>
static inline auto with_record(const uint code, const device uchar* const record, const Visit visit) {
    if constexpr (sizeof...(Rest) > 0U) {
        return code == 0U ? visit(parameters_of<First>(record)) : with_record<Rest...>(code - 1U, record, visit);
    } else {
        return visit(parameters_of<First>(record));
    }
}

static inline auto traced(const Map_parameters, const float2 at, const Warp_frame frame, const device uchar* const) -> float3 { return float3(at * (frame.source / frame.output), 1.0F); }

static inline auto traced(const St_map_map_parameters record, const float2 at, const Warp_frame frame, const device uchar* const) -> float3 {
    const float2 lookup = at * float2(texture_extent(record.coordinates)) / frame.output;
    const bool2 periodic = periodic_axes(record.map);
    const float2 reference = metal::any(periodic) ? clamped(record.coordinates, int2(metal::floor(lookup))).xy : float2(0.0F);
    const float2 phase = present(reference) ? reference : float2(0.0F);
    const auto unwound = [&](const float4 point) -> float4 {
        const bool2 cyclic = periodic && point.xy >= 0.0F && point.xy <= 1.0F && phase >= 0.0F && phase <= 1.0F;
        return point.w > 0.0F && present(point.xyw) ? float4((phase + shortest_way(point.xy - phase, float2(1.0F), cyclic)) * point.w, 0.0F, point.w) : float4(0.0F);
    };
    const float4 read = bilinear(record.coordinates, lookup, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp, float2(0.0F), unwound);
    const float2 uv = safe_div(read.xy, float2(read.w));
    return float3(float2(uv.x, 1.0F - uv.y) * frame.source, read.w);
}

static inline auto traced(const Offsets_map_parameters record, const float2 at, const Warp_frame frame, const device uchar* const) -> float3 {
    const float4 shift = transform(record.gain) * plane_sample(record.plane, record.map, at, frame.output);
    return float3(at + shift.xy, shift.w);
}

static inline auto traced(const Gradient_map_parameters record, const float2 at, const Warp_frame frame, const device uchar* const) -> float3 {
    const float2 slope = relief_slope([&](const float2 point) { return plane_sample(record.height, record.map, point, frame.output).z; }, at, 1.0F);
    const float4 plane = metal::is_null_texture(record.plane) ? float4(0.0F, 0.0F, 0.0F, 1.0F) : plane_sample(record.plane, record.map, at, frame.output);
    return float3(at + record.refraction * (plane.xy + transform(record.gain) * float3(slope, 1.0F)), plane.w);
}

static inline auto traced(const Planar_map_parameters record, const float2 at, const Warp_frame, const device uchar* const) -> float3 { return planar_point(transform(record.homography), at); }

static inline auto traced(const Reprojection_map_parameters record, const float2 at, const Warp_frame, const device uchar* const) -> float3 {
    return float3(reprojected(record.output, lens_window(record.output, record.output_window), record.input, lens_window(record.input, record.input_window), record.turn, at), 1.0F);
}

static inline auto traced(const Displacement_map_parameters record, const float2 at, const Warp_frame frame, const device uchar* const payload) -> float3 {
    const auto moved = [&](const auto field) { return displaced(at, float2(record.center) * frame.source, metal::min(frame.source.x, frame.source.y), field); };
    return float3(with_record<Twirl_parameters, Bulge_parameters, Wave_parameters, Turbulence_parameters, Kaleidoscope_parameters, Poles>(record.field, payload, moved), 1.0F);
}

static inline auto traced(const Polar_map_parameters record, const float2 at, const Warp_frame frame, const device uchar* const) -> float3 {
    return float3(polar_point(at, frame.source, record.center, record.inverse != 0U), 1.0F);
}

static inline auto traced(const Shaken_map_parameters record, const float2 at, const Warp_frame frame, const device uchar* const) -> float3 {
    const float2 moved = shaken_point(transform(record.motion) * float3(at, 1.0F), frame.source, record.shake, record.time);
    return float3(transform(record.placed) * float3(moved, 1.0F), 1.0F);
}

static inline auto traced(const Grid_map_parameters record, const float2 at, const Warp_frame frame, const device uchar* const) -> float3 {
    const float2 lookup = at / frame.output * float2(texture_extent(record.points) - 1U) + 0.5F;
    return float3(sampled(record.points, lookup, metal_sampling_code_cubic, 2, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp).xy * frame.source, 1.0F);
}

template <typename Visit>
static inline auto with_map(const device uchar* const record, const Visit visit) {
    return with_record<St_map_map_parameters,
        Offsets_map_parameters,
        Gradient_map_parameters,
        Map_parameters,
        Planar_map_parameters,
        Reprojection_map_parameters,
        Displacement_map_parameters,
        Polar_map_parameters,
        Shaken_map_parameters,
        Grid_map_parameters>(parameters_of<Map_parameters>(record).kind, record, visit);
}
#endif
