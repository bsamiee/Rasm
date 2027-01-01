#pragma once

#include "data/parameters/parameter.h"

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "data/parameters/vectors.h"
#include "numerics/iteration.h"
#else
#include <stdint.h> // IWYU pragma: export
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
#define SCALAR(function) metal::function
#define PRECISE(function) metal::precise::function
#define SHADING_BITS(type, value) as_type<type>(value)
#define CONSTANT constexpr constant
constexpr constant float math_golden_angle = 2.39996323F;
#else
#define SCALAR(function) __builtin_##function##f
#define PRECISE(function) __builtin_##function##f
#define SHADING_BITS(type, value) __builtin_bit_cast(type, value)
#define CONSTANT static constexpr
#endif

CONSTANT float math_tau = 6.283185307179586F;
CONSTANT float shading_standard_gravity = 9.80665F;

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__
typedef metal::texture2d<float, metal::access::read> shading_texture_table;
typedef metal::texture3d<float, metal::access::sample> shading_texture_volume;
#define DEVICE_POINTER(type) const device type*
#else
typedef struct shading_texture_table {
    uint64_t handle SLOT(gpu);
} shading_texture_table;

typedef struct shading_texture_volume {
    uint64_t handle SLOT(gpu);
} shading_texture_volume;

#define DEVICE_POINTER(type) SLOT(gpu) uint64_t
#endif

typedef struct shading_sample_region {
    int32_t left;
    int32_t top;
    int32_t right;
    int32_t bottom;
} shading_sample_region;

static_assert(sizeof(shading_sample_region) == 16U && alignof(shading_sample_region) == 4U);
static_assert(sizeof(shading_texture_table) == 8U && alignof(shading_texture_table) == 8U);
static_assert(sizeof(shading_texture_volume) == 8U && alignof(shading_texture_volume) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#if __STDC_HOSTED__ || defined(__METAL_VERSION__)
MEANING("Unsigned order of the value, with one key for both zeros") METAL_INLINE uint32_t ordered_float(const float value) {
    const uint32_t sign = 1U << 31U;
    const uint32_t bits = SHADING_BITS(uint32_t, value);
    return (bits & sign) != 0U ? 0U - bits : bits | sign;
}

METAL_INLINE float float_of(const uint32_t key) {
    const uint32_t sign = 1U << 31U;
    const uint32_t bits = (key & sign) != 0U ? key ^ sign : 0U - key;
    return SHADING_BITS(float, bits);
}
#endif

#undef SHADING_BITS

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Ray {
    float3 origin;
    float3 direction;
};

struct Pixel_bounds {
    uint2 first;
    uint2 end;

    static auto of(const shading_sample_region region, const uint2 extent) -> Pixel_bounds {
        const auto inside = [&](const int2 corner) { return metal::min(uint2(metal::max(corner, int2(0))), extent); };
        const uint2 start = inside(int2(region.left, region.top));
        return {start, metal::max(inside(int2(region.right, region.bottom)), start)};
    }

    auto size() const -> uint2 { return end - first; }

    auto holds(const uint2 at) const -> bool { return metal::all(at >= first && at < end); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECORDS]

template <auto... Member, typename Held, typename... Value>
[[gnu::always_inline]] static inline auto with(Held next, const Value... values) -> Held {
    ((next.*Member = values), ...);
    return next;
}

// --- [CALLS]

MEANING("What a piece of work gives. The compiler may leave it a real call however large that is, as it goes back by reference. Apple GPUs lose fields of a record over 128 bytes a real call takes or "
        "gives by value. Separate keeps a single call around the work, which is always inlined into the constructor") template <bool Separate = false, typename Work>
[[gnu::always_inline]] static inline auto by_reference(const thread Work& work) {
    struct Delivery {
        decltype(work()) value;

        Delivery(const thread Work& operation, metal::integral_constant<bool, false>)
            : value(operation()) {}

        [[gnu::noinline]] Delivery(const thread Work& operation, metal::integral_constant<bool, true>)
            : value(operation()) {}
    };

    return Delivery{work, metal::integral_constant<bool, Separate>{}}.value;
}

// --- [ARITHMETIC]

template <typename T>
static inline auto present(const T value, const bool held) -> T {
    return held ? value : T(NAN);
}

template <typename T>
static inline auto present(const T value) -> bool {
    return metal::all(metal::isfinite(value));
}

template <typename T>
static inline auto safe_div(const T numerator, const T denominator, const T fallback = T(0)) -> T {
    const auto valid = metal::abs(denominator) > FLT_MIN;
    return metal::select(fallback, numerator / metal::select(T(1), denominator, valid), valid);
}

template <typename T>
static inline auto safe_normalize(const T vector, const float minimum_squared = FLT_MIN) -> T {
#pragma METAL fp math_mode(safe)
    const float len_sq = metal::length_squared(vector);
    const auto scaled = [&] {
        const T scaled_vector = vector * 0x1p-66F;
        return scaled_vector * metal::rsqrt(metal::length_squared(scaled_vector));
    };
    return len_sq > minimum_squared ? (metal::isfinite(len_sq) ? vector * metal::rsqrt(len_sq) : present(vector) ? scaled() : T(0)) : T(0);
}

static inline auto coordinate_remainder(const float point, const float period) -> float { return metal::abs(point) < period ? point : metal::precise::fmod(point, period); }

template <typename T>
static inline auto linearstep(const T low, const T high, const T value) -> T {
#pragma METAL fp math_mode(safe)
    const T start = 0.5F * low;
    return metal::saturate(safe_div(0.5F * value - start, 0.5F * high - start));
}

static inline auto modulated(const float level, const float depth) -> float { return metal::max(metal::fma(depth, 2.0F * level - 1.0F, 1.0F), 0.0F); }

template <typename T>
static inline auto smootherstep(const T t) -> T {
    return t * t * t * (t * (6.0F * t - 15.0F) + 10.0F);
}

static inline auto smootherstep(const float edge0, const float edge1, const float x) -> float {
    return edge0 == edge1 ? float(x >= edge0) : smootherstep(metal::saturate((x - edge0) / (edge1 - edge0)));
}

template <int N, typename Field, typename Reach>
[[gnu::always_inline]] static inline auto central_difference(const Field field, const metal::vec<float, N> at, const Reach reach) -> metal::vec<float, N> {
    return lanes_of<N, float>([&](const int axis) {
        const auto step = metal::matrix<float, N, N>(1.0F)[axis] * reach;
        return field(at + step) - field(at - step);
    });
}

// --- [GEOMETRY]

template <typename Height>
[[gnu::always_inline]] static inline auto height_slope(const float own, const Height height) -> float2 {
    const auto rise = [&](const int2 step) {
        const float2 change(height(step) - own, own - height(-step));
        const bool2 held = metal::isfinite(change);
        return safe_div(metal::dot(metal::select(float2(0.0F), change, held), float2(1.0F)), metal::dot(float2(held), float2(1.0F)));
    };
    return float2(rise(int2(1, 0)), rise(int2(0, 1)));
}

static inline auto slope_normal(const float2 slope) -> float3 { return safe_normalize(float3(-slope, 1.0F)); }

static inline auto normal_slope(const float3 normal) -> float2 { return safe_div(-normal.xy, float2(normal.z)); }

static inline auto bearing(const float angle) -> float2 {
    float cosine;
    const float sine = metal::sincos(angle, cosine);
    return float2(cosine, sine);
}

static inline auto bearing_pi(const float turns) -> float2 { return float2(metal::cospi(turns), metal::sinpi(turns)); }

static inline auto rotation(const float2 turn) -> metal::float2x2 { return metal::float2x2(turn, float2(-turn.y, turn.x)); }

static inline auto rotation(const float angle) -> metal::float2x2 { return rotation(bearing(angle)); }

static inline auto rotated(const float4 turn, const float3 vector) -> float3 {
    const float3 twice = 2.0F * metal::cross(turn.xyz, vector);
    return vector + turn.w * twice + metal::cross(turn.xyz, twice);
}

static inline auto transform(const packed_float4x4 matrix) -> metal::float4x4 {
    return metal::float4x4(float4(matrix.rows[0]), float4(matrix.rows[1]), float4(matrix.rows[2]), float4(matrix.rows[3]));
}

static inline auto transform(const packed_float3x2 matrix) -> metal::float3x2 { return metal::float3x2(float2(matrix.rows[0]), float2(matrix.rows[1]), float2(matrix.rows[2])); }

static inline auto transform(const packed_float3x3 matrix) -> metal::float3x3 { return metal::float3x3(float3(matrix.c0), float3(matrix.c1), float3(matrix.c2)); }

static inline auto wedge(const float2 first, const float2 second) -> float { return first.x * second.y - first.y * second.x; }

static inline auto segment_offset(const float2 point, const float2 start, const float2 end) -> float2 {
    const float2 edge = end - start;
    const float2 reach = point - start;
    const float squared = metal::length_squared(edge);
    return reach - edge * (squared > 0.0F ? metal::saturate(metal::dot(reach, edge) / squared) : 0.0F);
}

namespace graphics::shading {

static inline auto sample_position(const uint2 position) -> float2 { return float2(position) + 0.5F; }

}

static inline auto pixel_offset(const uint2 position, const float2 extent) -> float2 { return graphics::shading::sample_position(position) - extent / 2.0F; }

// --- [PLANES_AND_BASES]

namespace graphics::shading {

static inline auto plane_uv(const float3 origin, const float3 across, const float3 up, const float3 point) -> float2 {
    return float2(metal::dot(point - origin, across), metal::dot(point - origin, up));
}

static inline auto plane_hit(const float3 origin, const float3 across, const float3 up, const Ray ray) -> float {
    const float3 normal = safe_normalize(metal::cross(safe_normalize(across), safe_normalize(up)));
    const float denominator = metal::dot(normal, ray.direction);
    return metal::abs(denominator) > FLT_EPSILON * metal::length(ray.direction) ? metal::dot(normal, origin - ray.origin) / denominator : INFINITY;
}

static inline auto lifted(const float3 point, const float3 normal, const float bias) -> float3 {
    const float3 reach = metal::abs(point);
    return point + normal * metal::max(bias, 8.0F * FLT_EPSILON * metal::max3(reach.x, reach.y, reach.z));
}

static inline auto orthogonal_tangent(const float3 normal) -> float3 {
    const float side = metal::copysign(1.0F, normal.z);
    const float scale = -normal.x / (side + normal.z);
    return float3(1.0F + side * normal.x * scale, side * normal.y * scale, -side * normal.x);
}

static inline auto basis(const float3 direction, const float3 preferred = float3(0.0F)) -> metal::float3x3 {
    const float3 normal = safe_normalize(direction);
    const float3 axis = metal::any(normal != 0.0F) ? normal : float3(0.0F, 0.0F, 1.0F);
    const float3 projected = safe_normalize(metal::cross(metal::cross(axis, safe_normalize(preferred)), axis), FLT_EPSILON * FLT_EPSILON);
    const float3 tangent = metal::any(projected != 0.0F) ? projected : orthogonal_tangent(axis);
    return metal::float3x3(tangent, metal::cross(axis, tangent), axis);
}

static inline auto inverse_rotated(const float4 turn, const float3 vector) -> float3 { return rotated(float4(-turn.xyz, turn.w), vector); }

static inline auto quaternion_product(const float4 after, const float4 before) -> float4 {
    return float4(after.w * before.xyz + before.w * after.xyz + metal::cross(after.xyz, before.xyz), after.w * before.w - metal::dot(after.xyz, before.xyz));
}

static inline auto cap_direction(const float2 bearing, const float offset) -> float3 { return float3(bearing * metal::sqrt(metal::max(0.0F, offset * (2.0F - offset))), 1.0F - offset); }

static inline auto cone_sample(const metal::float3x3 frame, const float cosine, const float azimuth) -> float3 { return frame * cap_direction(bearing(math_tau * azimuth), 1.0F - cosine); }

}
#endif
