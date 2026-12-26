#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../../shading/projections.h"
#include "../../shading/sampling.h"
#include "../../shading/varying.h"
#include "displacements.h"

#ifdef __METAL_VERSION__
#include "../lens/lens.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { warp_sample_limit = 256, warp_map_limit = 32, warp_axis_limit = 33, warp_group_samples = 12, warp_group_maps = 3, warp_group_axis = 9 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Coordinate_map_code : uint32_t {
    coordinate_map_code_composed,
    coordinate_map_code_planar,
    coordinate_map_code_reprojection,
    coordinate_map_code_displacement,
    coordinate_map_code_polar,
    coordinate_map_code_shaken,
    coordinate_map_code_st_map,
    coordinate_map_code_offsets,
    coordinate_map_code_gradient,
    coordinate_map_code_grid,
    coordinate_map_code_posed
} Coordinate_map_code;

typedef struct Warped_parameters {
    metal_varying_parameters share;
    packed_float4 weight MEANING("Sum of the gains of all samples, those of other passes included");
    uint32_t samples MEANING("Samples of this pass, one for warped and at most warp_group_samples of warp_group_maps maps for warped_group");
    uint32_t reserved;
} Warped_parameters;

typedef struct Warp_sample_parameters {
    packed_float4 gains;
} Warp_sample_parameters;

typedef struct St_map_parameters {
    uint32_t width MEANING("Pixels of the source across, 0 for the extent of the map");
    uint32_t height;
    uint32_t open MEANING("1 to keep places past the edges, for a map read again by warped");
} St_map_parameters;

typedef struct Fitted_edges {
    metal_projection_parameters lens;
} Fitted_edges;

typedef struct Relief_slopes {
    float reach MEANING("Texels from the middle to the neighbors whose heights are compared");
} Relief_slopes;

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
    metal_table_texture slopes MEANING("Rise to the right and down that the kernel relief_slopes wrote");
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

typedef struct Posed_map_parameters {
    Map_parameters map;
    metal_table_texture pose MEANING("Texel the kernel shake_pose wrote");
    metal_packed_float3x2 motion;
    metal_packed_float3x2 placed;
} Posed_map_parameters;

typedef struct Shake_pose {
    Pose_shake_parameters shake;
    float time;
} Shake_pose;

typedef struct Grid_map_parameters {
    Map_parameters map;
    metal_table_texture points MEANING("Control points from corner to corner, each the place in the source it shows, 0 to 1");
} Grid_map_parameters;

static_assert(sizeof(Warped_parameters) == 40U && alignof(Warped_parameters) == 8U);
static_assert(sizeof(Warp_sample_parameters) == 16U && alignof(Warp_sample_parameters) == 4U);
static_assert(sizeof(St_map_parameters) == 12U && alignof(St_map_parameters) == 4U);
static_assert(sizeof(Fitted_edges) == 88U && alignof(Fitted_edges) == 4U);
static_assert(sizeof(Relief_slopes) == 4U && alignof(Relief_slopes) == 4U);
static_assert(sizeof(Map_parameters) == 20U && alignof(Map_parameters) == 4U);
static_assert(sizeof(St_map_map_parameters) == 32U && alignof(St_map_map_parameters) == 8U);
static_assert(sizeof(Offsets_map_parameters) == 96U && alignof(Offsets_map_parameters) == 8U);
static_assert(sizeof(Gradient_map_parameters) == 80U && alignof(Gradient_map_parameters) == 8U);
static_assert(sizeof(Planar_map_parameters) == 84U && alignof(Planar_map_parameters) == 4U);
static_assert(sizeof(Reprojection_map_parameters) == 232U && alignof(Reprojection_map_parameters) == 8U);
static_assert(sizeof(Displacement_map_parameters) == 32U && alignof(Displacement_map_parameters) == 4U);
static_assert(sizeof(Polar_map_parameters) == 36U && alignof(Polar_map_parameters) == 4U);
static_assert(sizeof(Shaken_map_parameters) == 140U && alignof(Shaken_map_parameters) == 4U);
static_assert(sizeof(Posed_map_parameters) == 80U && alignof(Posed_map_parameters) == 8U);
static_assert(sizeof(Shake_pose) == 72U && alignof(Shake_pose) == 4U);
static_assert(sizeof(Grid_map_parameters) == 32U && alignof(Grid_map_parameters) == 8U);
static_assert(__builtin_offsetof(Warped_parameters, share) == 0U && __builtin_offsetof(Warped_parameters, samples) == 32U);
static_assert(__builtin_offsetof(St_map_map_parameters, coordinates) == 24U && __builtin_offsetof(Offsets_map_parameters, plane) == 24U);
static_assert(__builtin_offsetof(Gradient_map_parameters, slopes) == 24U && __builtin_offsetof(Gradient_map_parameters, plane) == 56U);
static_assert(__builtin_offsetof(Reprojection_map_parameters, output_window) == 216U && __builtin_offsetof(Reprojection_map_parameters, input_window) == 224U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

struct Warp_frame {
    float2 output;
    float2 source;
    float pixel;
    const device uchar* payload;
    float2 drift = 0.0F;
};

struct Mapped {
    float3 point;
    const device uchar* last;
    float2 drift;
};

struct Warp_side {
    float2 before;
    float2 after;
    float2 weights;

    auto reach() const -> float { return 2.0F * metal::sqrt(metal::max(metal::length_squared(before), metal::length_squared(after))); }

    auto edge() const -> float { return metal::max(metal::abs(weights.x), metal::abs(weights.y)); }

    auto moved(const float at) const -> float3 { return at * float3(before + after, weights.x + weights.y) + 2.0F * at * at * float3(after - before, weights.y - weights.x); }
};

struct Dispersed_map {
    Gradient_map_parameters gradient;
};

// --- [COORDINATES]

static inline auto shortest_way(const float2 delta, const float2 period, const bool2 periodic) -> float2 {
    return metal::any(periodic) ? metal::select(delta, delta - period * metal::rint(delta / period), periodic) : delta;
}

static inline auto planar_point(const metal::float4x4 matrix, const float2 at) -> float3 {
    const float4 moved = matrix * float4(at, 0.0F, 1.0F);
    return moved.w > 0.0F && present(moved) ? float3(moved.xy / moved.w, 1.0F) : float3(at, 0.0F);
}

// --- [MAPS]

static inline auto periodic_axes(const Map_parameters map) -> bool2 { return bool2(map.across == metal_wrap_mode_code_periodic, map.down == metal_wrap_mode_code_periodic); }

static inline auto plane_sample(const metal_table_texture plane, const Map_parameters map, const float2 at, const float2 extent) -> float4 {
    return sampled(plane, at / extent * float2(texture_extent(plane)), {map.sampling, map.reach, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp});
}

struct Unmoved {};

static inline auto displaced(const float2 offset, const Unmoved) -> float2 { return offset; }

template <typename First, typename... Rest, typename Visit>
[[gnu::always_inline]] static inline auto with_record(const uint code, const device uchar* const record, const Visit visit) {
    if constexpr (sizeof...(Rest) > 0U) {
        return code == 0U ? visit(parameters_of<First>(record)) : with_record<Rest...>(code - 1U, record, visit);
    } else {
        return visit(parameters_of<First>(record));
    }
}

static inline auto traced(const Map_parameters, const float2 at, const Warp_frame frame) -> float3 { return float3(at * (frame.source / frame.output), 1.0F); }

static inline auto traced(const St_map_map_parameters record, const float2 at, const Warp_frame frame) -> float3 {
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

[[gnu::always_inline]] static inline auto traced(const Offsets_map_parameters record, const float2 at, const Warp_frame frame) -> float3 {
    const float4 shift = transform(record.gain) * plane_sample(record.plane, record.map, at, frame.output);
    return float3(at + shift.xy, shift.w);
}

[[gnu::always_inline]] static inline auto traced(const Gradient_map_parameters record, const float2 at, const Warp_frame frame) -> float3 {
    const float2 slope = plane_sample(record.slopes, record.map, at, frame.output).xy * float2(texture_extent(record.slopes)) / frame.output;
    const float4 plane = metal::is_null_texture(record.plane) ? float4(0.0F, 0.0F, 0.0F, 1.0F) : plane_sample(record.plane, record.map, at, frame.output);
    return float3(at + record.refraction * (plane.xy + transform(record.gain) * float3(slope, 1.0F)), plane.w);
}

[[gnu::always_inline]] static inline auto traced(const Planar_map_parameters record, const float2 at, const Warp_frame) -> float3 { return planar_point(transform(record.homography), at); }

[[gnu::always_inline]] static inline auto traced(const Reprojection_map_parameters record, const float2 at, const Warp_frame frame) -> float3 {
    const float2 pixel = at * (extent_of(record.output) / frame.output);
    const float2 seen = reprojected(record.output, lens_window(record.output, record.output_window), record.input, lens_window(record.input, record.input_window), record.turn, pixel);
    return float3(seen * (frame.source / extent_of(record.input)), 1.0F);
}

static inline auto traced(const Displacement_map_parameters record, const float2 at, const Warp_frame frame) -> float3 {
    const auto moved = [&](const auto field) { return displaced(at, float2(record.center) * frame.source, metal::min(frame.source.x, frame.source.y), field); };
    const auto known = [&] {
        return with_record<Twirl_parameters, Bulge_parameters, Wave_parameters, Unmoved, Kaleidoscope_parameters, Poles, Brush_stroke, Edge_curl>(record.field, frame.payload, moved);
    };
    return float3(record.field == displacement_code_turbulence ? at + frame.drift : known(), 1.0F);
}

static inline auto turbulent_record(const device uchar* const record) -> bool {
    return parameters_of<Map_parameters>(record).kind == coordinate_map_code_displacement && parameters_of<Displacement_map_parameters>(record).field == displacement_code_turbulence;
}

static inline auto turbulence_drift(const device uchar* const record, const float2 at, const float2 extent) -> float2 {
    const float2 center = float2(parameters_of<Displacement_map_parameters>(record).center) * extent;
    return displaced(at, center, metal::min(extent.x, extent.y), parameters_of<Turbulence_parameters>(payload_after<Displacement_map_parameters>(record))) - at;
}

static inline auto traced(const Polar_map_parameters record, const float2 at, const Warp_frame frame) -> float3 {
    return float3(polar_point(at, frame.source, record.center, record.inverse != 0U), 1.0F);
}

[[gnu::always_inline]] static inline auto traced(const Shaken_map_parameters record, const float2 at, const Warp_frame frame) -> float3 {
    const float2 moved = shaken_point(transform(record.motion) * float3(at, 1.0F), frame.source, record.shake, record.time);
    return float3(transform(record.placed) * float3(moved, 1.0F), 1.0F);
}

[[gnu::always_inline]] static inline auto traced(const Posed_map_parameters record, const float2 at, const Warp_frame frame) -> float3 {
    const float2 moved = posed_point(transform(record.motion) * float3(at, 1.0F), frame.source, record.pose.read(uint2(0U)));
    return float3(transform(record.placed) * float3(moved, 1.0F), 1.0F);
}

struct Grid_shifts {
    metal_table_texture points;
    float2 last;

    auto get_width() const -> uint { return points.get_width(); }

    auto get_height() const -> uint { return points.get_height(); }

    auto read(const uint2 at) const -> float4 { return points.read(at) - float4(float2(at) / last, 0.0F, 0.0F); }
};

static inline auto traced(const Grid_map_parameters record, const float2 at, const Warp_frame frame) -> float3 {
    const float2 place = at / frame.output;
    const Grid_shifts shifts{record.points, float2(metal::max(texture_extent(record.points), 2U) - 1U)};
    const float2 shift = sampled(shifts, place * shifts.last + 0.5F, {metal_sampling_code_cubic, 2, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp}).xy;
    return float3((place + shift) * frame.source, 1.0F);
}

template <uint Most, typename... Records>
struct Map_records {
    static constexpr constant uint most = Most;

    template <typename Visit>
    [[gnu::always_inline]] static auto with(const device uchar* const record, const Visit visit) {
        return with_record<Records...>(parameters_of<Map_parameters>(record).kind, record, visit);
    }
};

// --- [CHAINS]

static inline auto bounded_point(const float3 point, const float2 size, const Map_parameters map) -> float3 {
    const float2 across = bounded(map.across, map.sampling, point.x, size.x);
    const float2 down = bounded(map.down, map.sampling, point.y, size.y);
    return float3(across.x, down.x, point.z * across.y * down.y);
}

static inline auto cyclic(const Map_parameters map) -> bool2 {
    return periodic_axes(map) && bool2(map.kind == coordinate_map_code_polar || map.kind == coordinate_map_code_reprojection || map.kind == coordinate_map_code_st_map);
}

template <typename Maps, bool Drifting = false>
[[gnu::noinline]] inline auto mapped(const device uchar* const first, const device uchar* const end, const float2 point, const Warp_frame frame, const float share) -> Mapped {
    struct Cursor {
        Mapped mapped;
        const device uchar* next;
    };

    const float2 still = point * (frame.source / frame.output);
    const auto source_of = [&](const device uchar* const record) { return next_record(record) >= end ? frame.source : frame.output; };
    const auto run = [&](const Cursor start, const bool held_back) {
        const auto step = [&](const uint, const Cursor held) {
            const float3 from = held.mapped.point;
            const auto record = held.next;
            const auto map = parameters_of<Map_parameters>(record);
            const auto next = next_record(record);
            const bool last = next >= end;
            const auto trace = [&](const auto parameters) __attribute__((always_inline)) {
                const Warp_frame within{frame.output, source_of(record), frame.pixel, payload_after<decltype(parameters)>(record), held.mapped.drift};
                return float3(1.0F, 1.0F, from.z) * traced(parameters, from.xy, within);
            };
            const float3 reached = from.z > 0.0F ? Maps::with(record, trace) : from;
            const float3 valid = present(reached) ? reached : float3(still, 0.0F);
            const auto blended = [&] {
                const float2 delta = valid.z > 0.0F ? shortest_way(valid.xy - still, frame.source, cyclic(map)) : float2(0.0F);
                return float3(still + share * delta, map.kind == coordinate_map_code_gradient ? valid.z : metal::mix(1.0F, valid.z, share));
            };
            return Cursor{{!last ? bounded_point(valid, frame.output, map) : share == 1.0F ? valid : blended(), record, held.mapped.drift}, next};
        };
        return fold(Steps<Maps::most>(), start, step, [&](const Cursor held) { return held.next < end && !(held_back && turbulent_record(held.next)); });
    };
    const Cursor start{{float3(point, 1.0F), nullptr, frame.drift}, first};
    if constexpr (Drifting) {
        const Cursor held = run(start, true);
        const auto drifted = [&] { return run({{held.mapped.point, held.mapped.last, turbulence_drift(held.next, held.mapped.point.xy, source_of(held.next))}, held.next}, false); };
        return (held.next < end ? drifted() : held).mapped;
    } else {
        return run(start, false).mapped;
    }
}

// --- [LIGHT]

template <typename Record, typename Picture>
[[gnu::always_inline]] static inline auto shaded(const Record, const Picture picture, const Map_parameters map, const float3 at, const float2, const float) -> float4 {
    return at.z > 0.0F ? at.z * picture(map, at.xy) : float4(0.0F);
}

template <typename Picture>
[[gnu::always_inline]] static inline auto shaded(const Polar_map_parameters record, const Picture picture, const Map_parameters map, const float3 at, const float2, const float share) -> float4 {
    const bool joined = record.inverse != 0U && record.feather > 0.0F && share > 0.0F;
    const auto tap = [&](const float2 point) { return picture(map, point); };
    return at.z <= 0.0F ? float4(0.0F) : at.z * (joined ? polar_sample(at.xy, picture.extent.x, record.feather * share, tap) : tap(at.xy));
}

template <typename Picture, typename Bend>
[[gnu::always_inline]] static inline auto gradient_light(
    const Gradient_map_parameters record, const Picture picture, const Map_parameters map, const float3 at, const float2 still, const float share, const Bend bend) -> float4 {
    const bool lit = !metal::is_null_texture(record.light);
    const auto softened = [&](const float2 point) {
        return sampled_associated(record.light, point * float2(texture_extent(record.light)) / picture.extent, {map.sampling, map.reach, map.across, map.down});
    };
    const auto seen = [&](const float2 point) { return !lit ? picture(map, point) : share >= 1.0F ? softened(point) : metal::mix(picture(map, point), softened(point), metal::saturate(share)); };
    const auto bent = [&] {
        const float4 color = bend(seen);
        return lit ? metal::mix(picture(map, still), color, metal::saturate(at.z)) : at.z * color;
    };
    return share > 0.0F && at.z > 0.0F ? bent() : lit || share == 0.0F ? picture(map, still) : float4(0.0F);
}

template <typename Picture>
[[gnu::always_inline]] static inline auto shaded(const Gradient_map_parameters record, const Picture picture, const Map_parameters map, const float3 at, const float2 still, const float share)
    -> float4 {
    return gradient_light(record, picture, map, at, still, share, [&](const auto seen) { return seen(at.xy); });
}

template <typename Picture>
[[gnu::always_inline]] static inline auto shaded(const Dispersed_map record, const Picture picture, const Map_parameters map, const float3 at, const float2 still, const float share) -> float4 {
    const float2 fringe = record.gradient.dispersion * (still - at.xy);
    return gradient_light(record.gradient, picture, map, at, still, share, [&](const auto seen) { return dispersed_along(seen, at.xy, fringe, 1.0F); });
}

template <uint, typename Record, typename Draw>
[[gnu::always_inline]] static inline auto with_reads(const Record record, const Draw draw) -> float4 {
    return draw(record, metal::integral_constant<uint, 1U>{});
}

template <uint, typename Draw>
[[gnu::always_inline]] static inline auto with_reads(const Polar_map_parameters record, const Draw draw) -> float4 {
    return draw(record, metal::integral_constant<uint, 2U>{});
}

template <uint Most, typename Draw>
[[gnu::always_inline]] static inline auto with_reads(const Gradient_map_parameters record, const Draw draw) -> float4 {
    constexpr uint dispersed = 2U * uint(metal_spectral_most_wavelengths) + 1U;
    if constexpr (Most >= dispersed) {
        return record.dispersion != 0.0F ? draw(Dispersed_map{record}, metal::integral_constant<uint, dispersed>{}) : draw(record, metal::integral_constant<uint, 3U>{});
    } else {
        return draw(record, metal::integral_constant<uint, 3U>{});
    }
}

template <uint Taps, uint Axis = 1U>
constexpr auto widest_axis() -> uint {
    if constexpr ((Axis + 1U) * (Axis + 1U) <= Taps) {
        return widest_axis<Taps, Axis + 1U>();
    } else {
        return Axis;
    }
}

template <uint Most, typename Trace, typename Shade>
[[gnu::always_inline]] static inline auto footprint_light(const Map_parameters map, const float3 center, const float2 point, const Warp_frame frame, const Trace trace, const Shade shade) -> float4 {
    const auto spanned = [&](const float2 axis) {
        constexpr float torn = 4.0F;
        const float3 before = trace(point - 0.5F * frame.pixel * axis);
        const float3 after = trace(point + 0.5F * frame.pixel * axis);
        const float2 left = shortest_way(center.xy - before.xy, frame.source, cyclic(map));
        const float2 right = shortest_way(after.xy - center.xy, frame.source, cyclic(map));
        const float2 lengths(metal::length(left), metal::length(right));
        const bool2 apart = lengths > torn * lengths.yx + frame.pixel;
        return Warp_side{apart.x ? right : left, apart.y ? left : right, float2(center.z - before.z, after.z - center.z)};
    };
    const float most = metal::min(2.0F * float(metal::max(1, map.reach)) + 1.0F, float(Most));
    const auto filtered = [&] {
        const Warp_side across = spanned(float2(1.0F, 0.0F));
        const Warp_side down = spanned(float2(0.0F, 1.0F));
        const auto wanted = [&](const Warp_side side) {
            const float reach = side.reach() / frame.pixel;
            return side.edge() > metal::sqrt(FLT_EPSILON) ? metal::max(reach, 2.0F) : reach;
        };
        const uint2 taps = uint2(metal::clamp(metal::ceil(float2(wanted(across), wanted(down)) - metal::sqrt(FLT_EPSILON)), 1.0F, most));
        const auto averaged = [&] {
            return fold(Steps<Most * Most>(taps.x * taps.y), float4(0.0F), [&](const uint index, const float4 held) {
                const float2 offset = (float2(uint2(index % taps.x, index / taps.x)) + 0.5F) / float2(taps) - 0.5F;
                const float3 seen = center + across.moved(offset.x) + down.moved(offset.y);
                return held + shade(float3(seen.xy, metal::saturate(seen.z)), point + frame.pixel * offset);
            }) / float(taps.x * taps.y);
        };
        return metal::any(taps > 1U) ? averaged() : shade(center, point);
    };
    return map.sampling == metal_sampling_code_nearest ? shade(center, point) : filtered();
}

template <typename Maps, uint Reads, bool Drifting = false, typename Share, typename Picture>
static inline auto resampled(const device uchar* const first, const device uchar* const end, const float2 point, const Warp_frame frame, const Share share_at, const Picture picture) -> float4 {
    const Mapped center = mapped<Maps, Drifting>(first, end, point, frame, share_at(point));
    const Warp_frame drifted{frame.output, frame.source, frame.pixel, frame.payload, center.drift};
    const auto filtered = [&] {
        const auto map = parameters_of<Map_parameters>(center.last);
        const auto trace = [&](const float2 at) { return mapped<Maps>(first, end, at, drifted, share_at(at)).point; };
        const auto drawn = [&](const auto record, const auto reads) __attribute__((always_inline)) {
            const auto shade = [&](const float3 at, const float2 tap) { return shaded(record, picture, map, at, tap * (frame.source / frame.output), share_at(tap)); };
            return footprint_light<widest_axis<Reads / decltype(reads)::value>()>(map, center.point, point, frame, trace, shade);
        };
        return Maps::with(center.last, [&](const auto record) __attribute__((always_inline)) { return with_reads<Reads>(record, drawn); });
    };
    return center.last != nullptr ? filtered() : float4(0.0F);
}
#endif
