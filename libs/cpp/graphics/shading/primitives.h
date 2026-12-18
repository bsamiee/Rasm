#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h> // IWYU pragma: export
#if __STDC_HOSTED__ && __has_include(<simd/packed.h>)
#include <simd/packed.h> // IWYU pragma: export
#endif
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

typedef enum Blending_mode_code : uint32_t {
    blending_mode_code_normal,
    blending_mode_code_multiply,
    blending_mode_code_screen,
    blending_mode_code_overlay,
    blending_mode_code_darken,
    blending_mode_code_lighten,
    blending_mode_code_color_dodge,
    blending_mode_code_color_burn,
    blending_mode_code_hard_light,
    blending_mode_code_soft_light,
    blending_mode_code_difference,
    blending_mode_code_exclusion,
    blending_mode_code_hue,
    blending_mode_code_saturation,
    blending_mode_code_color,
    blending_mode_code_luminosity,
    blending_mode_code_add,
    blending_mode_code_subtract,
    blending_mode_code_divide,
    blending_mode_code_linear_light,
    blending_mode_code_dissolve,
    blending_mode_code_linear_burn,
    blending_mode_code_darker_color,
    blending_mode_code_lighter_color,
    blending_mode_code_vivid_light,
    blending_mode_code_pin_light,
    blending_mode_code_hard_mix
} Blending_mode_code;

typedef enum Pixel_alpha_composition_mode_code : uint32_t {
    pixel_alpha_composition_mode_code_src_over,
    pixel_alpha_composition_mode_code_src,
    pixel_alpha_composition_mode_code_src_atop,
    pixel_alpha_composition_mode_code_src_in,
    pixel_alpha_composition_mode_code_src_out,
    pixel_alpha_composition_mode_code_dest,
    pixel_alpha_composition_mode_code_dest_atop,
    pixel_alpha_composition_mode_code_dest_over,
    pixel_alpha_composition_mode_code_dest_in,
    pixel_alpha_composition_mode_code_dest_out,
    pixel_alpha_composition_mode_code_clear,
    pixel_alpha_composition_mode_code_xor,
    pixel_alpha_composition_mode_code_plus
} Pixel_alpha_composition_mode_code;

static_assert(sizeof(Blending_mode_code) == 4U);
static_assert(sizeof(Pixel_alpha_composition_mode_code) == 4U);

// --- [CONSTANTS] -----------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float math_tau = 2.0F * M_PI_F;
constexpr constant float math_golden_angle = 2.39996323F;
#endif

// --- [MODELS] --------------------------------------------------------------------------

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
static inline auto safe_normalize(const T vector) -> T {
    const float len_sq = metal::length_squared(vector);
    return len_sq > FLT_MIN ? vector * metal::rsqrt(len_sq) : T(0);
}

static inline auto bearing(const float angle) -> float2 { return float2(metal::cos(angle), metal::sin(angle)); }

static inline auto rotation(const float2 turn) -> metal::float2x2 { return metal::float2x2(turn, float2(-turn.y, turn.x)); }

static inline auto rotation(const float angle) -> metal::float2x2 { return rotation(bearing(angle)); }

static inline auto segment_offset(const float2 point, const float2 start, const float2 end) -> float2 {
    const float2 edge = end - start;
    const float2 reach = point - start;
    const float squared = metal::length_squared(edge);
    return reach - edge * (squared > 0.0F ? metal::saturate(metal::dot(reach, edge) / squared) : 0.0F);
}

template <typename T>
static inline auto disc_coverage(const T radius, const float aspect) -> T {
    const auto chord = [&](const T distance) { return metal::sqrt(metal::max(radius - distance, T(0.0F)) * (radius + distance)); };
    const T reach = metal::min(radius, T(1.0F));
    const T knee = metal::min(chord(T(aspect)), reach);
    const T low = chord(knee);
    const T high = chord(reach);
    const T angle = metal::precise::atan2(low * reach - knee * high, low * high + knee * reach);
    return metal::select(knee + (high * reach - low * knee + radius * radius * angle) / (2.0F * aspect), T(1.0F), knee == 1.0F);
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

static inline auto transform(const metal_packed_float4x4 matrix) -> metal::float4x4 {
    return metal::float4x4(float4(matrix.rows[0]), float4(matrix.rows[1]), float4(matrix.rows[2]), float4(matrix.rows[3]));
}

static inline auto transform(const metal_packed_float3x2 matrix) -> metal::float3x2 { return metal::float3x2(float2(matrix.rows[0]), float2(matrix.rows[1]), float2(matrix.rows[2])); }

static inline auto transform(const metal_packed_float3x3 matrix) -> metal::float3x3 { return metal::float3x3(float3(matrix.c0), float3(matrix.c1), float3(matrix.c2)); }

static inline auto grid_position(const uint2 within, const metal_grid_origin origin) -> uint2 { return within + uint2(origin.x, origin.y); }

static inline auto pixel_offset(const uint2 position, const float2 extent) -> float2 { return float2(position) + 0.5F - extent / 2.0F; }

static inline auto device_point(const uint2 position, const float2 extent) -> float2 { return pixel_offset(position, extent) * (float2(2.0F, -2.0F) / extent); }

static inline auto table_size(const metal_table_texture table) -> uint { return table.get_width() * table.get_height(); }

static inline auto table_entry(const metal_table_texture table, const uint index) -> float4 { return table.read(uint2(index % table.get_width(), index / table.get_width())); }

template <typename Body>
[[gnu::always_inline]] static inline auto each(const uint first, const uint limit, const uint stride, const Body body) -> uint {
    const auto visit = [&](const auto& self, const uint index) -> uint { return index < limit ? (body(index), self(self, index + stride)) : index; };
    return visit(visit, first);
}

template <typename State, typename Step>
[[gnu::always_inline]] static inline auto fold(const uint first, const uint limit, const uint stride, const State initial, const Step step) -> State {
    const auto visit = [&](const auto& self, const uint index, const State state) -> State { return index < limit ? self(self, index + stride, step(index, state)) : state; };
    return visit(visit, first, initial);
}

template <typename Predicate>
static inline auto partition_point(const uint first, const uint last, const Predicate before) -> uint {
    const auto search = [&](const auto& self, const uint low, const uint high) -> uint {
        const uint middle = low + (high - low) / 2U;
        const bool advance = low < high && before(middle);
        return low < high ? self(self, advance ? middle + 1U : low, advance ? high : middle) : low;
    };
    return search(search, first, last);
}

template <typename Parameters>
static inline auto parameters_of(const device uchar* const record) -> Parameters {
    return *reinterpret_cast<const device Parameters*>(record + sizeof(metal_step_header));
}

template <typename T, typename Missing, typename Found>
[[gnu::always_inline]] static inline auto load_record(const device void* const record, const int size, const Missing& missing, const Found& found) {
    const auto copied = [record] {
        T value{};
        __builtin_memcpy(&value, record, sizeof(T));
        return value;
    };
    return record != nullptr && size >= static_cast<int>(sizeof(T)) ? found(copied()) : missing();
}

static inline auto next_record(const device uchar* const record) -> const device uchar* { return record + reinterpret_cast<const device metal_step_header*>(record)->stride; }

template <typename Parameters>
static inline auto step_after(const device uchar* const buffer) -> const device uchar* {
    return buffer + (sizeof(Parameters) + sizeof(metal_step_header) - 1U) / sizeof(metal_step_header) * sizeof(metal_step_header);
}

template <typename Parameters>
static inline auto payload_after(const device uchar* const record) -> const device uchar* {
    return step_after<Parameters>(record + sizeof(metal_step_header));
}
#endif
