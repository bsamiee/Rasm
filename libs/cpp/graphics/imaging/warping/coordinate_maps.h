#pragma once

#include "displacements.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/camera/lens.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { warp_sample_limit = 256, warp_map_limit = 32, warp_axis_limit = 33, warp_group_samples = 12, warp_group_maps = 3, warp_group_axis = 9 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Coordinate_map_code : uint32_t {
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
    coordinate_map_code_posed,
    coordinate_map_code_placed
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
    uint32_t raw MEANING("Keep pixel coordinates and coverage for the next map");
    packed_float2 offset MEANING("Position relative to the destination pixel center");
    metal_table_texture previous MEANING("Coordinates already traced up to this section of the map");
} St_map_parameters;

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

typedef struct Placed_map_parameters {
    Map_parameters map;
    metal_table_texture center;
    metal_table_texture left;
    metal_table_texture right;
    metal_table_texture top;
    metal_table_texture bottom;
} Placed_map_parameters;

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
    shading_camera_lens output;
    shading_camera_lens input;
    metal_packed_quaternion turn;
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
static_assert(sizeof(St_map_parameters) == 32U && alignof(St_map_parameters) == 8U);
static_assert(sizeof(Relief_slopes) == 4U && alignof(Relief_slopes) == 4U);
static_assert(sizeof(Map_parameters) == 20U && alignof(Map_parameters) == 4U);
static_assert(sizeof(St_map_map_parameters) == 32U && alignof(St_map_map_parameters) == 8U);
static_assert(sizeof(Placed_map_parameters) == 64U && alignof(Placed_map_parameters) == 8U);
static_assert(sizeof(Offsets_map_parameters) == 96U && alignof(Offsets_map_parameters) == 8U);
static_assert(sizeof(Gradient_map_parameters) == 80U && alignof(Gradient_map_parameters) == 8U);
static_assert(sizeof(Planar_map_parameters) == 84U && alignof(Planar_map_parameters) == 4U);
static_assert(sizeof(Reprojection_map_parameters) == 180U && alignof(Reprojection_map_parameters) == 4U);
static_assert(sizeof(Displacement_map_parameters) == 32U && alignof(Displacement_map_parameters) == 4U);
static_assert(sizeof(Polar_map_parameters) == 36U && alignof(Polar_map_parameters) == 4U);
static_assert(sizeof(Shaken_map_parameters) == 140U && alignof(Shaken_map_parameters) == 4U);
static_assert(sizeof(Posed_map_parameters) == 80U && alignof(Posed_map_parameters) == 8U);
static_assert(sizeof(Shake_pose) == 72U && alignof(Shake_pose) == 4U);
static_assert(sizeof(Grid_map_parameters) == 32U && alignof(Grid_map_parameters) == 8U);
static_assert(__builtin_offsetof(Warped_parameters, share) == 0U && __builtin_offsetof(Warped_parameters, samples) == 32U);
static_assert(__builtin_offsetof(St_map_map_parameters, coordinates) == 24U && __builtin_offsetof(Offsets_map_parameters, plane) == 24U);
static_assert(__builtin_offsetof(Gradient_map_parameters, slopes) == 24U && __builtin_offsetof(Gradient_map_parameters, plane) == 56U);

#ifdef __METAL_VERSION__

struct Warp_domain {
    float2 output;
    float2 source;
    float pixel;
    const device uchar* payload;
    uint2 position = {};
    const thread float4* poses = nullptr;
};

struct Mapped_coordinate {
    float3 point;
    const device uchar* last;
    const device uchar* next;
    uint count;
};

struct Footprint_axis {
    float3 linear;
    float3 quadratic;
    float4 low;
    float4 high;
    float samples;

    auto interpolate(const float at) const -> float3 { return at * (linear + at * quadratic); }

    auto reverses(const Footprint_axis other) const -> bool {
        const float2 start = linear.xy - quadratic.xy;
        const float2 end = linear.xy + quadratic.xy;
        const float2 across = other.linear.xy - other.quadratic.xy;
        const float2 down = other.linear.xy + other.quadratic.xy;
        const float4 area(metal::determinant(metal::float2x2(start, across)),
            metal::determinant(metal::float2x2(start, down)),
            metal::determinant(metal::float2x2(end, across)),
            metal::determinant(metal::float2x2(end, down)));
        return metal::dot(start, end) < 0.0F || metal::dot(across, down) < 0.0F || (metal::any(area < 0.0F) && metal::any(area > 0.0F));
    }
};

template <bool Lit>
struct Chromatic_gradient_map {
    Gradient_map_parameters gradient;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COORDINATE_ARITHMETIC]

static inline auto periodic_delta(const float2 delta, const float2 period, const bool2 periodic) -> float2 {
    return metal::any(periodic) ? metal::select(delta, delta - period * metal::rint(delta / period), periodic) : delta;
}

static inline auto planar_point(const metal::float4x4 matrix, const float2 at) -> float3 {
    const float4 moved = matrix * float4(at, 0.0F, 1.0F);
    return moved.w > 0.0F && present(moved) ? float3(moved.xy / moved.w, 1.0F) : float3(at, 0.0F);
}

// --- [TRANSFORMS]

static inline auto periodic_axes(const Map_parameters map) -> bool2 { return bool2(map.across == metal_wrap_mode_code_periodic, map.down == metal_wrap_mode_code_periodic); }

static inline auto plane_sample(const metal_table_texture plane, const Map_parameters map, const float2 at, const float2 extent) -> float4 {
    return sampled(plane, at / extent * float2(texture_extent(plane)), {map.sampling, map.reach, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp});
}

template <typename First, typename... Rest, typename Visit>
[[gnu::always_inline]] static inline auto with_record(const uint code, const device uchar* const record, const Visit visit) {
    if constexpr (sizeof...(Rest) > 0U) {
        return code == 0U ? visit(parameters_of<First>(record)) : with_record<Rest...>(code - 1U, record, visit);
    } else {
        return visit(parameters_of<First>(record));
    }
}

static inline auto map_point(const Map_parameters, const float2 at, const Warp_domain frame) -> float3 { return float3(at * (frame.source / frame.output), 1.0F); }

static inline auto map_point(const Placed_map_parameters record, const float2 at, const Warp_domain frame) -> float3 {
    const float2 center = float2(frame.position) + 0.5F;
    const auto plane = at.x < center.x ? record.left : at.x > center.x ? record.right : at.y < center.y ? record.top : at.y > center.y ? record.bottom : record.center;
    return plane.read(frame.position).xyz;
}

static inline auto map_point(const St_map_map_parameters record, const float2 at, const Warp_domain frame) -> float3 {
    const float2 lookup = at * float2(texture_extent(record.coordinates)) / frame.output;
    const bool2 periodic = periodic_axes(record.map);
    const float2 reference = metal::any(periodic) ? clamped(record.coordinates, int2(metal::floor(lookup))).xy : float2(0.0F);
    const float2 phase = present(reference) ? reference : float2(0.0F);
    const auto unwound = [&](const float4 point) -> float4 {
        const bool2 cyclic = periodic && point.xy >= 0.0F && point.xy <= 1.0F && phase >= 0.0F && phase <= 1.0F;
        return point.w > 0.0F && present(point.xyw) ? float4((phase + periodic_delta(point.xy - phase, float2(1.0F), cyclic)) * point.w, 0.0F, point.w) : float4(0.0F);
    };
    const float4 read = bilinear(record.coordinates, lookup, unwound);
    const float2 uv = safe_div(read.xy, float2(read.w));
    return float3(float2(uv.x, 1.0F - uv.y) * frame.source, read.w);
}

[[gnu::always_inline]] static inline auto map_point(const Offsets_map_parameters record, const float2 at, const Warp_domain frame) -> float3 {
    const float4 shift = transform(record.gain) * plane_sample(record.plane, record.map, at, frame.output);
    return float3(at + shift.xy, shift.w);
}

[[gnu::always_inline]] static inline auto map_point(const Gradient_map_parameters record, const float2 at, const Warp_domain frame) -> float3 {
    const float2 slope = plane_sample(record.slopes, record.map, at, frame.output).xy * float2(texture_extent(record.slopes)) / frame.output;
    const float4 plane = metal::is_null_texture(record.plane) ? float4(0.0F, 0.0F, 0.0F, 1.0F) : plane_sample(record.plane, record.map, at, frame.output);
    return float3(at + record.refraction * (plane.xy + transform(record.gain) * float3(slope, 1.0F)), plane.w);
}

[[gnu::always_inline]] static inline auto map_point(const Planar_map_parameters record, const float2 at, const Warp_domain) -> float3 { return planar_point(transform(record.homography), at); }

[[gnu::always_inline]] static inline auto map_point(const Reprojection_map_parameters record, const float2 at, const Warp_domain frame) -> float3 {
    const float2 pixel = at * (extent_of(record.output) / frame.output);
    const float2 seen = image_point(record.input, rotated(record.turn, direction(record.output, pixel)));
    return float3(seen * (frame.source / extent_of(record.input)), 1.0F);
}

static inline auto map_point(const Displacement_map_parameters record, const float2 at, const Warp_domain frame) -> float3 {
    const auto moved = [&](const auto field) { return displaced(at, float2(record.center) * frame.source, metal::min(frame.source.x, frame.source.y), field); };
    return float3(with_record<Twirl_parameters, Bulge_parameters, Wave_parameters, Kaleidoscope_parameters, Poles, Brush_stroke, Edge_curl>(record.field, frame.payload, moved), 1.0F);
}

static inline auto map_point(const Polar_map_parameters record, const float2 at, const Warp_domain frame) -> float3 {
    const float side = metal::min(frame.source.x, frame.source.y);
    const float2 center = float2(record.center) * frame.source;
    const auto unrolled = [&] {
        const float2 offset = (at - center) / side;
        const float angle = metal::any(offset != 0.0F) ? metal::precise::atan2(-offset.x, offset.y) : 0.0F;
        return float2(0.5F + angle / math_tau, 2.0F * metal::length(offset)) * frame.source;
    };
    const auto rolled = [&] {
        const float phase = 2.0F * coordinate_remainder(at.x, frame.source.x) / frame.source.x;
        return center + float2(metal::sinpi(phase), -metal::cospi(phase)) * side * at.y / (2.0F * frame.source.y);
    };
    return float3(record.inverse != 0U ? unrolled() : rolled(), 1.0F);
}

[[gnu::always_inline]] static inline auto map_point(const Shaken_map_parameters record, const float2 at, const Warp_domain frame) -> float3 {
    const float2 moved = posed_point(transform(record.motion) * float3(at, 1.0F), frame.source, *frame.poses);
    return float3(transform(record.placed) * float3(moved, 1.0F), 1.0F);
}

[[gnu::always_inline]] static inline auto map_point(const Posed_map_parameters record, const float2 at, const Warp_domain frame) -> float3 {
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

static inline auto map_point(const Grid_map_parameters record, const float2 at, const Warp_domain frame) -> float3 {
    const float2 place = at / frame.output;
    const Grid_shifts shifts{record.points, float2(metal::max(texture_extent(record.points), 2U) - 1U)};
    const float2 shift = sampled(shifts, place * shifts.last + 0.5F, {metal_sampling_code_cubic, 2, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp}).xy;
    return float3((place + shift) * frame.source, 1.0F);
}

template <uint Most, typename... Records>
struct Coordinate_map_visitor {
    static constexpr constant uint most = Most;
    static constexpr constant bool refracts = sizeof...(Records) == 0U || (metal::is_same_v<Records, Gradient_map_parameters> || ...);

    template <typename Visit>
    [[gnu::always_inline]] static auto with(const device uchar* const record, const Visit visit) {
        const uint kind = parameters_of<Map_parameters>(record).kind;
        if constexpr (sizeof...(Records) > 0U) {
            return with_record<Records...>(kind, record, visit);
        } else {
            return with_record<Map_parameters,
                Planar_map_parameters,
                Reprojection_map_parameters,
                Displacement_map_parameters,
                Polar_map_parameters,
                Shaken_map_parameters,
                St_map_map_parameters,
                Offsets_map_parameters,
                Gradient_map_parameters,
                Grid_map_parameters,
                Posed_map_parameters,
                Placed_map_parameters>(kind, record, visit);
        }
    }
};

// --- [MAP_CHAINS]

static inline auto bounded_point(const float3 point, const float2 size, const Map_parameters map) -> float3 {
    const float3 held = Texture_filter{map.sampling, map.reach, map.across, map.down}.wrapped(point.xy, size);
    return float3(held.xy, point.z * held.z);
}

static inline auto cyclic(const Map_parameters map) -> bool2 {
    return periodic_axes(map) && bool2(map.kind == coordinate_map_code_polar || map.kind == coordinate_map_code_reprojection || map.kind == coordinate_map_code_st_map);
}

static inline auto weighted_coordinate(const Map_parameters map, const float3 moved, const float2 still, const float2 extent, const float share) -> float3 {
    const auto blended = [&] {
        const float2 delta = moved.z > 0.0F ? periodic_delta(moved.xy - still, extent, cyclic(map)) : float2(0.0F);
        return float3(still + share * delta, map.kind == coordinate_map_code_gradient ? moved.z : metal::mix(1.0F, moved.z, share));
    };
    return share == 0.0F ? float3(still, 1.0F) : share == 1.0F ? moved : blended();
}

template <typename Maps, bool Shifted = false>
[[gnu::noinline]] inline auto map_coordinate(
    const device uchar* const first, const device uchar* const end, const float3 point, const Warp_domain frame, const bool active = true, const uint start = 0U, const float2 shift = float2(0.0F))
    -> Mapped_coordinate {
    const auto turbulent = [](const device uchar* record) {
        return parameters_of<Map_parameters>(record).kind == coordinate_map_code_displacement && parameters_of<Displacement_map_parameters>(record).field == displacement_code_turbulence;
    };
    const auto ordinary = [&](const Mapped_coordinate held) { return held.next < end && (Shifted || !active || !turbulent(held.next)); };
    const auto step = [&](const uint, const Mapped_coordinate held) {
        const float3 from = held.point;
        const auto record = held.next;
        const auto next = next_record(record);
        const bool last = next >= end;
        const auto trace = [&](const auto parameters) __attribute__((always_inline)) {
            const Warp_domain within{
                frame.output, last ? frame.source : frame.output, frame.pixel, payload_after<decltype(parameters)>(record), frame.position, frame.poses == nullptr ? nullptr : frame.poses + held.count
            };
            return float3(1.0F, 1.0F, from.z) * map_point(parameters, from.xy, within);
        };
        const auto moved = [&] { return Shifted && turbulent(record) ? float3(from.xy + shift, from.z) : Maps::with(record, trace); };
        const float3 reached = active && from.z > 0.0F ? moved() : from;
        const float3 valid = present(reached) ? reached : float3(point.xy, 0.0F);
        return Mapped_coordinate{last || !active ? valid : bounded_point(valid, frame.output, parameters_of<Map_parameters>(record)), record, next, held.count + 1U};
    };
    return fold(Steps<Maps::most>(), Mapped_coordinate{point, nullptr, first, start}, step, ordinary);
}

static inline auto turbulent_shift(const Mapped_coordinate held, const device uchar* const end, const Warp_domain frame) -> float2 {
    const auto record = parameters_of<Displacement_map_parameters>(held.next);
    const auto field = parameters_of<Turbulence_parameters>(payload_after<Displacement_map_parameters>(held.next));
    const float2 size = next_record(held.next) < end ? frame.output : frame.source;
    const float side = metal::min(size.x, size.y);
    const float2 offset = (held.point.xy - float2(record.center) * size) / side;
    return side * (displaced(offset, field) - offset);
}

template <typename Maps>
static inline auto after_turbulence(const Mapped_coordinate held, const device uchar* const end, const Warp_domain frame, const float2 shift) -> Mapped_coordinate {
    const device uchar* const next = next_record(held.next);
    const float3 moved = held.point.z > 0.0F && present(shift) ? float3(held.point.xy + shift, held.point.z) : float3(held.point.xy, 0.0F);
    return next >= end ? Mapped_coordinate{moved, held.next, next, held.count + 1U}
                       : map_coordinate<Maps>(next, end, bounded_point(moved, frame.output, parameters_of<Map_parameters>(held.next)), frame, true, held.count + 1U);
}

// --- [RESAMPLING]

template <typename Record, typename Picture>
[[gnu::always_inline]] static inline auto sample_mapped_color(const Record, const Picture picture, const Map_parameters map, const float3 at, const float2, const float) -> float4 {
    return at.z > 0.0F ? at.z * picture(map, at.xy) : float4(0.0F);
}

template <typename Picture>
[[gnu::always_inline]] static inline auto sample_mapped_color(const Polar_map_parameters record, const Picture picture, const Map_parameters map, const float3 at, const float2, const float share)
    -> float4 {
    const float feather = metal::saturate(record.feather * metal::abs(share));
    const auto joined = [&] {
        const float width = picture.extent.x;
        const float span = width / (1.0F + feather);
        const float turn = coordinate_remainder(at.x, width);
        const float across = turn < 0.0F ? turn + width : turn;
        const bool left = across < 0.5F * width;
        const float place = metal::fma(across - 0.5F * width, span / width, 0.5F * width);
        const float overlap = 0.5F * width * feather;
        const float edge = left ? across : width - across;
        const float4 color = picture(map, float2(place, at.y));
        return edge < overlap ? metal::mix(picture(map, float2(place + (left ? span : -span), at.y)), color, metal::smoothstep(-overlap, overlap, edge)) : color;
    };
    return at.z <= 0.0F ? float4(0.0F) : at.z * (record.inverse != 0U && feather > 0.0F ? joined() : picture(map, at.xy));
}

template <bool Lit, typename Picture, typename Bend>
[[gnu::always_inline]] static inline auto sample_refracted_color(
    const Gradient_map_parameters record, const Picture picture, const Map_parameters map, const float3 at, const float2 still, const float share, const Bend bend) -> float4 {
    const auto softened = [&](const float2 point) {
        return sampled(record.light, point * float2(texture_extent(record.light)) / picture.extent, {map.sampling, map.reach, map.across, map.down, true});
    };
    const auto seen = [&](const float2 point) {
        const float strength = metal::abs(share);
        return !Lit ? picture(map, point) : strength >= 1.0F ? softened(point) : metal::mix(picture(map, point), softened(point), strength);
    };
    const auto bent = [&] {
        const float4 color = bend(seen);
        return Lit ? metal::mix(picture(map, still), color, metal::saturate(at.z)) : at.z * color;
    };
    return share != 0.0F && at.z > 0.0F ? bent() : Lit || share == 0.0F ? picture(map, still) : float4(0.0F);
}

template <typename Picture>
[[gnu::always_inline]] static inline auto sample_mapped_color(
    const Gradient_map_parameters record, const Picture picture, const Map_parameters map, const float3 at, const float2 still, const float share) -> float4 {
    return sample_refracted_color<true>(record, picture, map, at, still, share, [&](const auto seen) { return seen(at.xy); });
}

template <bool Lit, typename Picture>
[[gnu::always_inline]] static inline auto sample_mapped_color(
    const Chromatic_gradient_map<Lit> record, const Picture picture, const Map_parameters map, const float3 at, const float2 still, const float share) -> float4 {
    const float2 fringe = record.gradient.dispersion * (still - at.xy);
    return sample_refracted_color<Lit>(
        record.gradient, picture, map, at, still, share, [&](const auto seen) { return dispersed_along<metal_spectral_visible_wavelengths>(seen, at.xy, fringe, 1.0F); });
}

template <typename Maps, uint Most, typename Draw>
static inline auto with_sample_cost(const device uchar* const last, const Map_parameters map, const bool single, const Draw draw) -> float4 {
    const auto basic = [&] { return draw(map, metal::integral_constant<uint, 1U>{}); };
    const auto ordinary = [&] { return single && map.kind == coordinate_map_code_planar ? draw(parameters_of<Planar_map_parameters>(last), metal::integral_constant<uint, 1U>{}) : basic(); };
    if constexpr (Most <= uint(warp_group_axis * warp_group_axis)) {
        return ordinary();
    } else {
        const auto polar = [&] {
            const auto record = parameters_of<Polar_map_parameters>(last);
            return record.inverse != 0U && record.feather > 0.0F ? draw(record, metal::integral_constant<uint, 2U>{}) : basic();
        };
        const auto projected = [&] { return map.kind == coordinate_map_code_polar ? polar() : ordinary(); };
        if constexpr (Maps::refracts) {
            const auto refracted = [&] {
                constexpr uint dispersed = metal_spectral_visible_wavelengths;
                const auto record = parameters_of<Gradient_map_parameters>(last);
                const bool lit = !metal::is_null_texture(record.light);
                const auto chromatic = [&] {
                    return lit ? draw(Chromatic_gradient_map<true>{record}, metal::integral_constant<uint, 2U * dispersed + 1U>{})
                               : draw(Chromatic_gradient_map<false>{record}, metal::integral_constant<uint, dispersed>{});
                };
                return record.dispersion != 0.0F ? chromatic() : lit ? draw(record, metal::integral_constant<uint, 3U>{}) : basic();
            };
            return map.kind == coordinate_map_code_gradient ? refracted() : projected();
        } else {
            return projected();
        }
    }
}

template <uint Taps, uint Axis = 1U>
constexpr auto max_grid_axis() -> uint {
    if constexpr ((Axis + 1U) * (Axis + 1U) <= Taps) {
        return max_grid_axis<Taps, Axis + 1U>();
    } else {
        return Axis;
    }
}

struct Warp_footprint {
    Map_parameters map;
    Warp_domain frame;
    float2 point;
    float3 center;
    float strength;
    bool varying;

    auto difference(const float3 delta) const -> float3 { return float3(periodic_delta(delta.xy, frame.source, cyclic(map)), delta.z); }

    template <uint Most, typename Trace, typename Share, typename Refine, typename Shade>
    [[gnu::noinline]] auto filtered(const thread Trace& trace, const thread Share& share_at, const thread Refine& refine, const thread Shade& shade) const -> float4 {
        const float2 scale = frame.source / frame.output;
        const float3 middle = weighted_coordinate(map, center, point * scale, frame.source, strength);
        const auto single = [&] { return shade(middle, point * scale, strength); };
        const auto level = [&](const float2 at) { return varying ? share_at(at) : strength; };
        const auto axis = [&](const float2 step) {
            const float2 low = point - step;
            const float2 high = point + step;
            const float3 before = trace(low);
            const float3 after = trace(high);
            const float2 shares(level(low), level(high));
            const float3 from = weighted_coordinate(map, before, low * scale, frame.source, shares.x);
            const float3 to = weighted_coordinate(map, after, high * scale, frame.source, shares.y);
            const float3 left = difference(middle - from);
            const float3 right = difference(to - middle);
            const float2 first = 3.0F * left.xy - right.xy;
            const float2 last = 3.0F * right.xy - left.xy;
            const float reach = metal::sqrt(metal::max(metal::length_squared(first), metal::length_squared(last))) / frame.pixel;
            const float tolerance = metal::sqrt(FLT_EPSILON);
            const float minimum = varying || metal::max(metal::abs(left.z), metal::abs(right.z)) > tolerance ? 2.0F : 1.0F;
            const float3 start = difference(center - before);
            const float3 end = difference(after - center);
            return Footprint_axis{start + end, 2.0F * (end - start), float4(from, shares.x), float4(to, shares.y), metal::max(metal::ceil(reach - tolerance), minimum)};
        };
        const auto sampled = [&] {
            const float2 step(0.5F * frame.pixel, 0.0F);
            const Footprint_axis across = axis(step);
            const Footprint_axis down = axis(step.yx);
            const auto cubature = [&] {
                const auto pair = [&](const Footprint_axis side, const float2 delta) {
                    return shade(side.low.xyz, (point - delta) * scale, side.low.w) + shade(side.high.xyz, (point + delta) * scale, side.high.w);
                };
                return (2.0F * single() + pair(across, step) + pair(down, step.yx)) / 6.0F;
            };
            const float most = metal::min(2.0F * float(metal::max(1, map.reach)) + 1.0F, float(Most));
            const uint2 taps = uint2(metal::min(float2(across.samples, down.samples), most));
            const auto averaged = [&] {
                const uint count = taps.x * taps.y;
                return fold(Steps<Most * Most>(count), float4(0.0F), [&](const uint index, const float4 held) {
                    const float2 offset = (float2(uint2(index % taps.x, index / taps.x)) + 0.5F) / float2(taps) - 0.5F;
                    const float2 tap = point + frame.pixel * offset;
                    const float3 moved = refine(center + across.interpolate(offset.x) + down.interpolate(offset.y), tap);
                    const float share = level(tap);
                    const float3 seen = weighted_coordinate(map, moved, tap * scale, frame.source, share);
                    return held + shade(float3(seen.xy, metal::saturate(seen.z)), tap * scale, share);
                }) / float(count);
            };
            return across.reverses(down) ? cubature() : metal::any(taps > 1U) ? averaged() : single();
        };
        return map.sampling == metal_sampling_code_nearest ? single() : sampled();
    }
};

template <typename Record>
static inline auto refine_coordinate(const Record, const float3 estimate, const float2) -> float3 {
    return estimate;
}

static inline auto refine_coordinate(const Planar_map_parameters record, const float3, const float2 at) -> float3 { return planar_point(transform(record.homography), at); }

template <typename Maps, uint Reads, typename Trace, typename Share, typename Picture>
static inline auto resample_warp(const device uchar* const first,
    const float2 point,
    const Warp_domain frame,
    const Mapped_coordinate center,
    const Trace trace,
    const Share share_at,
    const Picture picture,
    const float strength,
    const bool varying) -> float4 {
    const auto filtered = [&] {
        const auto map = parameters_of<Map_parameters>(center.last);
        const Warp_footprint footprint{map, frame, point, center.point, strength, varying};
        const auto drawn = [&](const auto record, const auto reads) {
            const auto refine = [&](const float3 estimate, const float2 at) { return refine_coordinate(record, estimate, at); };
            const auto shade = [&](const float3 seen, const float2 still, const float share) { return sample_mapped_color(record, picture, map, seen, still, share); };
            return footprint.filtered<max_grid_axis<Reads / decltype(reads)::value>()>(trace, share_at, refine, shade);
        };
        const bool still = !varying && strength == 0.0F && metal::all(frame.output == frame.source);
        return still ? picture(map, point) : with_sample_cost<Maps, Reads>(center.last, map, first == center.last, drawn);
    };
    return center.last != nullptr ? filtered() : float4(0.0F);
}
#endif
