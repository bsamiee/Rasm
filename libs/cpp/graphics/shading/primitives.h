#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "numerics/special_functions.h"
#else
#include <stdint.h> // IWYU pragma: export
#if __STDC_HOSTED__ && __has_include(<simd/packed.h>)
#include <simd/packed.h>       // IWYU pragma: export
#include <simd/vector_types.h> // IWYU pragma: export
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float math_tau = 2.0F * M_PI_F;
constexpr constant float math_golden_angle = 2.39996323F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

#ifdef __METAL_VERSION__
typedef metal::texture2d<float, metal::access::read> metal_table_texture;
typedef metal::texture3d<float, metal::access::sample> metal_table_texture_3d;
#else
#if !__STDC_HOSTED__ || !__has_include(<simd/packed.h>)
typedef struct packed_float2 {
    float x;
    float y;
} packed_float2;

typedef struct packed_float4 {
    float x;
    float y;
    float z;
    float w;
} packed_float4;

typedef struct simd_float2 {
    alignas(2U * sizeof(float)) float x;
    float y;
} simd_float2;

typedef struct simd_uint2 {
    alignas(2U * sizeof(uint32_t)) uint32_t x;
    uint32_t y;
} simd_uint2;

typedef struct simd_float3 {
    alignas(4U * sizeof(float)) float x;
    float y;
    float z;
} simd_float3;

typedef struct simd_float4 {
    alignas(4U * sizeof(float)) float x;
    float y;
    float z;
    float w;
} simd_float4;
#endif

typedef struct packed_float3 {
    float x;
    float y;
    float z;
} packed_float3;

typedef struct metal_table_texture {
    uint64_t handle;
} metal_table_texture;

typedef struct metal_table_texture_3d {
    uint64_t handle;
} metal_table_texture_3d;
#endif

typedef packed_float4 metal_packed_quaternion;

typedef struct metal_packed_float3x2 {
    packed_float2 rows[3];
} metal_packed_float3x2;

typedef struct metal_packed_float3x3 {
    packed_float3 c0;
    packed_float3 c1;
    packed_float3 c2;
} metal_packed_float3x3;

typedef struct metal_packed_float4x4 {
    packed_float4 rows[4];
} metal_packed_float4x4;

typedef struct metal_step_header {
    uint32_t stride;
    uint32_t reserved[3];
} metal_step_header;

typedef struct metal_grid_origin {
    uint32_t x;
    uint32_t y;
} metal_grid_origin;

typedef struct metal_step_window {
    uint32_t start;
    uint32_t end;
} metal_step_window;

static_assert(sizeof(packed_float2) == 8U && alignof(packed_float2) == 4U);
static_assert(sizeof(packed_float3) == 12U && alignof(packed_float3) == 4U);
static_assert(sizeof(packed_float4) == 16U && alignof(packed_float4) == 4U);
static_assert(sizeof(metal_table_texture) == 8U && alignof(metal_table_texture) == 8U);
static_assert(sizeof(metal_table_texture_3d) == 8U && alignof(metal_table_texture_3d) == 8U);
static_assert(sizeof(metal_packed_float3x2) == 24U && alignof(metal_packed_float3x2) == 4U);
static_assert(sizeof(metal_packed_float3x3) == 36U && alignof(metal_packed_float3x3) == 4U);
static_assert(sizeof(metal_packed_float4x4) == 64U && alignof(metal_packed_float4x4) == 4U);
static_assert(sizeof(metal_step_header) == 16U && alignof(metal_step_header) == 4U);
static_assert(sizeof(metal_grid_origin) == 8U && alignof(metal_grid_origin) == 4U);
static_assert(sizeof(metal_step_window) == 8U && alignof(metal_step_window) == 4U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [RECORDS]

template <auto... Member, typename Held, typename... Value>
static inline auto with(Held next, const Value... values) -> Held {
    ((next.*Member = values), ...);
    return next;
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

namespace shading {

template <typename T, typename... Transmission>
static inline auto survival_integral(const T depth, const Transmission... transmission) -> T {
    return exprel(-depth, transmission...);
}

template <typename T, typename... Transmission>
static inline auto removed_share(const T depth, const Transmission... transmission) -> T {
    return -expm1(-depth, transmission...);
}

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

template <typename T, typename Average>
static inline auto periodic_box_average(const float phase, const float span, const T mean, const T reflection, const Average average) -> T {
    const float point = metal::fract(phase);
    const float tail = metal::fract(span);
    const auto partial = [&] {
        const float start = point - 0.5F * coordinate_remainder(span, 2.0F);
        const float first = metal::min(tail, start < 0.0F ? -start : 1.0F - start);
        const auto weighted = [&](const float at, const float length) { return length > 0.0F ? (length / span) * average(at, length) : T(0.0F); };
        const T leading = start < 0.0F ? reflection * weighted(-start - first, first) : weighted(start, first);
        return ((span - tail) / span) * mean + leading + weighted(0.0F, tail - first);
    };
    return tail > 0.0F ? partial() : span > 0.0F ? mean : average(point, 0.0F);
}

template <typename T>
static inline auto wave_response(const T periods) -> T {
#pragma METAL fp math_mode(safe)
    const auto finite = metal::isfinite(periods);
    return metal::select(T(finite), M_1_PI_F * metal::sinpi(periods) / periods, finite && periods != T(0.0F));
}

template <typename T>
static inline auto smootherstep(const T t) -> T {
    return t * t * t * (t * (6.0F * t - 15.0F) + 10.0F);
}

static inline auto smootherstep(const float edge0, const float edge1, const float x) -> float {
    return edge0 == edge1 ? float(x >= edge0) : smootherstep(metal::saturate((x - edge0) / (edge1 - edge0)));
}

template <typename Field>
[[gnu::always_inline]] static inline auto central_difference(const Field field, const float2 at, const float reach) -> float2 {
    const float2 step = float2(reach, 0.0F);
    return float2(field(at + step) - field(at - step), field(at + step.yx) - field(at - step.yx));
}

// --- [GEOMETRY]

template <typename Height>
[[gnu::always_inline]] static inline auto height_slope(const Height height) -> float2 {
    const float own = height(int2(0));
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

static inline auto rotation(const float2 turn) -> metal::float2x2 { return metal::float2x2(turn, float2(-turn.y, turn.x)); }

static inline auto rotation(const float angle) -> metal::float2x2 { return rotation(bearing(angle)); }

static inline auto rotated(const float4 turn, const float3 vector) -> float3 {
    const float3 twice = 2.0F * metal::cross(turn.xyz, vector);
    return vector + turn.w * twice + metal::cross(turn.xyz, twice);
}

static inline auto transform(const metal_packed_float4x4 matrix) -> metal::float4x4 {
    return metal::float4x4(float4(matrix.rows[0]), float4(matrix.rows[1]), float4(matrix.rows[2]), float4(matrix.rows[3]));
}

static inline auto transform(const metal_packed_float3x2 matrix) -> metal::float3x2 { return metal::float3x2(float2(matrix.rows[0]), float2(matrix.rows[1]), float2(matrix.rows[2])); }

static inline auto transform(const metal_packed_float3x3 matrix) -> metal::float3x3 { return metal::float3x3(float3(matrix.c0), float3(matrix.c1), float3(matrix.c2)); }

static inline auto wedge(const float2 first, const float2 second) -> float { return first.x * second.y - first.y * second.x; }

static inline auto segment_offset(const float2 point, const float2 start, const float2 end) -> float2 {
    const float2 edge = end - start;
    const float2 reach = point - start;
    const float squared = metal::length_squared(edge);
    return reach - edge * (squared > 0.0F ? metal::saturate(metal::dot(reach, edge) / squared) : 0.0F);
}

template <typename T>
static inline auto disc_coverage(const T diameter, const float aspect) -> T {
    const float height = metal::abs(aspect);
    const T radius = metal::clamp(diameter, T(0.0F), T(metal::length(float2(1.0F, height))));
    const auto chord = [&](const T distance) { return metal::sqrt(metal::max(radius - distance, T(0.0F)) * (radius + distance)); };
    const T reach = metal::min(radius, T(1.0F));
    const T knee = metal::min(chord(T(height)), reach);
    const auto integrated = [&] {
        const T low = chord(knee);
        const T high = chord(reach);
        const T angle = metal::precise::atan2(low * reach - knee * high, low * high + knee * reach);
        const T area = knee + safe_div(high * reach - low * knee + radius * radius * angle, T(2.0F * height));
        return metal::select(metal::saturate(area), reach, knee >= reach);
    };
    return metal::all(knee >= reach) ? reach : integrated();
}

namespace shading {

static inline auto sample_position(const uint2 position) -> float2 { return float2(position) + 0.5F; }

}

static inline auto pixel_offset(const uint2 position, const float2 extent) -> float2 { return shading::sample_position(position) - extent / 2.0F; }

static inline auto device_point(const uint2 position, const float2 extent) -> float2 { return pixel_offset(position, extent) * (float2(2.0F, -2.0F) / extent); }

// --- [DISCRETE_SELECTION]

template <auto First, auto... Rest, typename Code, typename Then>
[[gnu::always_inline]] static inline auto chosen(const Code code, const Then then) {
    if constexpr (sizeof...(Rest) == 0) {
        return then(metal::integral_constant<decltype(First), First>{});
    } else {
        return code == First ? then(metal::integral_constant<decltype(First), First>{}) : chosen<Rest...>(code, then);
    }
}

// --- [ITERATION]

template <uint Most>
struct Steps {
    uint count = Most;

    constexpr Steps() = default;

    explicit constexpr Steps(const uint wanted)
        : count(wanted < Most           ? wanted
                : wanted <= 0x7FFFFFFFU ? Most
                                        : 0U) {}

    explicit constexpr Steps(const float wanted)
        : Steps(wanted >= 1.0F ? wanted < float(Most) ? uint(wanted) : Most : 0U) {}
};

template <uint Most, typename State, typename Step, typename... Continue>
[[gnu::always_inline]] static inline auto fold(const Steps<Most> steps, State state, const Step step, const Continue... continuing) -> State {
    const uint rounds = metal::min(steps.count, Most);
    for (uint index = 0U; index < rounds && (... && continuing(state));) {
        const uint next = index + 1U;
        state = step(index, state);
        index = next;
    }
    return state;
}

template <uint Most, typename Body>
[[gnu::always_inline]] static inline auto each(const Steps<Most> steps, const Body body) -> uint {
    return fold(steps, 0U, [&](const uint index, const uint) { return (body(index), index + 1U); });
}

template <uint Most, typename State, typename Source, typename Next, typename Step>
[[gnu::always_inline]] static inline auto fold_sources(const Steps<Most> budget, const Source first, const State start, const Next next, const Step step) -> State {
    struct Cursor {
        Source source;
        uint item;
        State state;
    };

    const auto advanced = [&](const uint, const Cursor held) __attribute__((always_inline)) {
        const auto visited = [&]() __attribute__((always_inline)) { return Cursor{held.source, held.item + 1U, step(held.source, held.item, held.state)}; };
        const auto entered = [&]() __attribute__((always_inline)) { return Cursor{next(held.source), 0U, held.state}; };
        return held.item < held.source.count ? visited() : entered();
    };
    return fold(budget, Cursor{first, 0U, start}, advanced, [](const Cursor held) { return held.item < held.source.count || held.source.pending(); }).state;
}

template <uint Most, typename State, typename Open, typename Step>
[[gnu::always_inline]] static inline auto fold_groups(const Steps<Most> budget, const uint groups, const State start, const Open open, const Step step) -> State {
    struct Group {
        decltype(open(0U)) opened;
        uint count;
        uint next;
        uint last;

        auto pending() const -> bool { return next < last; }
    };

    const auto entered = [&](const Group held) __attribute__((always_inline)) {
        const auto opened = open(held.next);
        return Group{opened, opened.count, held.next + 1U, held.last};
    };
    return fold_sources(
        budget, Group{{}, 0U, 0U, groups}, start, entered, [&](const Group held, const uint item, const State state) __attribute__((always_inline)) { return step(held.opened, item, state); });
}

template <uint Halvings = uint(sizeof(uint) * 8U), typename Predicate>
static inline auto partition_point(const uint first, const uint last, const Predicate before) -> uint {
    const auto bisect = [&](const uint, const uint2 span) {
        const uint middle = metal::hadd(span.x, span.y);
        return before(middle) ? uint2(middle + 1U, span.y) : uint2(span.x, middle);
    };
    return fold(Steps<Halvings>(), uint2(first, last), bisect, [](const uint2 span) { return span.x < span.y; }).x;
}

// --- [RESOURCES]

static inline auto table_size(const metal_table_texture table) -> uint { return table.get_width() * table.get_height(); }

static inline auto table_entry(const metal_table_texture table, const uint index) -> float4 { return table.read(uint2(index % table.get_width(), index / table.get_width())); }

template <typename Parameters>
[[gnu::always_inline]] static inline auto parameters_of(const device uchar* const record) -> Parameters {
    return *reinterpret_cast<const device Parameters*>(record + sizeof(metal_step_header));
}

template <typename T, typename Missing, typename Found>
[[gnu::always_inline]] static inline auto load_record(const device void* const record, const int size, const Missing& missing, const Found& found) {
    const auto copied = [record]() __attribute__((always_inline)) {
        T value{};
        __builtin_memcpy(&value, record, sizeof(T));
        return value;
    };
    return record != nullptr && size >= static_cast<int>(sizeof(T)) ? found(copied()) : missing();
}

static inline auto next_record(const device uchar* const record) -> const device uchar* { return record + reinterpret_cast<const device metal_step_header*>(record)->stride; }

template <typename Parameters>
static inline auto step_after(const device void* const buffer, const uint count = 1U) -> const device uchar* {
    return static_cast<const device uchar*>(buffer) + (count * sizeof(Parameters) + sizeof(metal_step_header) - 1U) / sizeof(metal_step_header) * sizeof(metal_step_header);
}

template <typename Parameters>
static inline auto step_after(const device Parameters& parameters) -> metal::enable_if_t<metal::is_class_v<Parameters>, const device uchar*> {
    return step_after<Parameters>(&parameters);
}

template <typename Parameters>
static inline auto payload_after(const device uchar* const record) -> const device uchar* {
    return step_after<Parameters>(record + sizeof(metal_step_header));
}
#endif
