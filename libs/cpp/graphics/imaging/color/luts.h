#pragma once

#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "transfers.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef enum Lut_interpolation_code : uint32_t { lut_interpolation_code_trilinear, lut_interpolation_code_tetrahedral } Lut_interpolation_code;

typedef enum __attribute__((flag_enum)) Channel_curve_flags : uint32_t {
    channel_curve_flag_none = 0U,
    channel_curve_flag_half_domain = 1U << 0U,
    channel_curve_flag_inverted = 1U << 1U
} Channel_curve_flags;

static_assert(sizeof(Lut_interpolation_code) == 4U && alignof(Lut_interpolation_code) == 4U);
static_assert(sizeof(Channel_curve_flags) == 4U && alignof(Channel_curve_flags) == 4U);

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Cube_parameters {
    Lut_interpolation_code interpolation;
    uint32_t size;
    packed_float3 domain_minimum;
    packed_float3 domain_maximum;
    metal_table_texture lattice;
} Cube_parameters;

typedef struct Cube3d_parameters {
    Lut_interpolation_code interpolation;
    uint32_t size;
    packed_float3 domain_minimum;
    packed_float3 domain_maximum;
    metal_table_texture_3d lattice;
} Cube3d_parameters;

typedef struct Monotonic_span_parameters {
    uint32_t rising;
    int32_t start;
    int32_t end;
} Monotonic_span_parameters;

typedef struct Channel_curve_parameters {
    metal_table_texture table;
    packed_float3 domain_minimum;
    packed_float3 domain_maximum;
    Monotonic_span_parameters red;
    Monotonic_span_parameters green;
    Monotonic_span_parameters blue;
    uint32_t length;
    Channel_curve_flags flags;
    uint32_t hue_adjust;
} Channel_curve_parameters;

typedef struct Affine_parameters {
    metal_packed_float4x4 matrix;
} Affine_parameters;

typedef struct Range_parameters {
    float gain;
    float offset;
    float low;
    float high;
} Range_parameters;

typedef struct Cdl_parameters {
    uint32_t forward;
    uint32_t clamps;
    packed_float3 slope;
    packed_float3 offset;
    packed_float3 power;
    float saturation;
    packed_float3 luma;
} Cdl_parameters;

typedef struct Signal_color {
    packed_float4 color;
} Signal_color;

static_assert(sizeof(Cube_parameters) == 40U && alignof(Cube_parameters) == 8U);
static_assert(sizeof(Cube3d_parameters) == 40U && alignof(Cube3d_parameters) == 8U);
static_assert(__builtin_offsetof(Cube3d_parameters, interpolation) == 0U && __builtin_offsetof(Cube3d_parameters, size) == 4U);
static_assert(__builtin_offsetof(Cube3d_parameters, domain_minimum) == 8U && __builtin_offsetof(Cube3d_parameters, domain_maximum) == 20U);
static_assert(__builtin_offsetof(Cube3d_parameters, lattice) == 32U);
static_assert(sizeof(Monotonic_span_parameters) == 12U && alignof(Monotonic_span_parameters) == 4U);
static_assert(sizeof(Channel_curve_parameters) == 80U && alignof(Channel_curve_parameters) == 8U);
static_assert(sizeof(Affine_parameters) == 64U && alignof(Affine_parameters) == 4U);
static_assert(sizeof(Range_parameters) == 16U && alignof(Range_parameters) == 4U);
static_assert(sizeof(Cdl_parameters) == 60U && alignof(Cdl_parameters) == 4U);
static_assert(sizeof(Signal_color) == 16U && alignof(Signal_color) == 4U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto channel_order(const float3 color) -> uint3 {
    const float3 value = metal::select(color, float3(-INFINITY), metal::isnan(color));
    const float high = metal::max3(value.r, value.g, value.b);
    const float low = metal::min3(value.r, value.g, value.b);
    const uint first = value.r == high ? 0U : uint(value.g != high) + 1U;
    const uint last = value.b == low ? 2U : uint(value.g == low);
    return uint3(first, 3U - first - last, last);
}

template <typename Parameters>
static inline auto lattice_position(const float3 color, const Parameters parameters, const uint length) -> float3 {
    const float3 minimum = float3(parameters.domain_minimum);
    const float3 span = float3(parameters.domain_maximum) - minimum;
    return metal::saturate(metal::select(float3(0.0F), (color - minimum) / span, span != 0.0F)) * float(length - 1U);
}

template <typename Parameters, typename Read>
[[gnu::always_inline, gnu::flatten]] inline auto cube_sampled(const float3 color, const Parameters parameters, const Read read) -> float3 {
    const int size = int(parameters.size);
    const float3 position = lattice_position(color, parameters, parameters.size);
    const int3 node = metal::min(int3(position), int3(size - 2));
    const float3 fraction = position - float3(node);
    const auto corner = [&](const int3 offset) {
        const int3 at = node + offset;
        return read(uint(at.x + size * (at.y + size * at.z)));
    };
    const auto tetrahedral = [&] {
        const auto [high, middle, low] = channel_order(fraction);
        const uint3 axes = uint3(0U, 1U, 2U);
        const float3 start = corner(int3(0));
        const float3 first = corner(int3(axes == high));
        const float3 second = corner(int3(axes != low));
        return start + fraction[high] * (first - start) + fraction[middle] * (second - first) + fraction[low] * (corner(int3(1)) - second);
    };
    const auto edge = [&](const int3 offset) { return metal::mix(corner(offset), corner(offset + int3(1, 0, 0)), fraction.x); };
    const auto face = [&](const int depth) { return metal::mix(edge(int3(0, 0, depth)), edge(int3(0, 1, depth)), fraction.y); };
    return parameters.interpolation == lut_interpolation_code_tetrahedral ? tetrahedral() : metal::mix(face(0), face(1), fraction.z);
}

[[gnu::always_inline, gnu::flatten]] inline auto cube_applied(const float3 color, const Cube_parameters parameters) -> float3 {
    return cube_sampled(color, parameters, [&](const uint index) { return table_entry(parameters.lattice, index).rgb; });
}

template <bool Tetrahedral>
[[gnu::always_inline, gnu::flatten]] inline auto cube3d_sampled(const float3 color, const Cube3d_parameters parameters) -> float3 {
    const float3 minimum = float3(parameters.domain_minimum);
    const float3 span = float3(parameters.domain_maximum) - minimum;
    const float3 uvw = metal::saturate(metal::select(float3(0.0F), (color - minimum) / span, span != 0.0F));
    const auto trilinear = [&] {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const float side = float(metal::max(parameters.size, 1U));
        const float3 coords = ((side - 1.0F) * uvw + 0.5F) / side;
        return parameters.lattice.sample(linear, coords, metal::level(0.0F)).rgb;
    };
    const auto tetrahedral = [&] {
        const int size = int(metal::max(parameters.size, 2U));
        const float3 position = uvw * float(size - 1);
        const int3 node = metal::min(int3(position), int3(size - 2));
        const float3 fraction = position - float3(node);
        const auto [high, middle, low] = channel_order(fraction);
        const uint3 axes = uint3(0U, 1U, 2U);
        const auto corner = [&](const int3 offset) { return parameters.lattice.read(uint3(node + offset), 0U).rgb; };
        const float3 start = corner(int3(0));
        const float3 first = corner(int3(axes == high));
        const float3 second = corner(int3(axes != low));
        return start + fraction[high] * (first - start) + fraction[middle] * (second - first) + fraction[low] * (corner(int3(1)) - second);
    };
    return parameters.size <= 1U ? parameters.lattice.read(uint3(0U), 0U).rgb : Tetrahedral ? tetrahedral() : trilinear();
}

[[gnu::always_inline, gnu::flatten]] inline auto cube3d_applied(const float3 color, const Cube3d_parameters parameters) -> float3 {
    return parameters.interpolation == lut_interpolation_code_tetrahedral ? cube3d_sampled<true>(color, parameters) : cube3d_sampled<false>(color, parameters);
}

[[gnu::always_inline, gnu::flatten]] inline auto channel_curve_applied(const float3 color, const Channel_curve_parameters parameters) -> float3 {
    const auto entries = [&](const uint3 index) { return [&](const auto... lane) { return float3(table_entry(parameters.table, index[lane])[lane]...); }(0U, 1U, 2U); };
    const auto coded = [&] {
        constexpr float limit = float(metal::numeric_limits<half>::max());
        constexpr half infinity = metal::numeric_limits<half>::infinity();
        const float3 bounded = metal::select(color, metal::clamp(color, -limit, limit), metal::isfinite(color));
        const half3 code = half3(bounded);
        const float3 offset = bounded - float3(code);
        const half3 next = metal::nextafter(code, metal::select(half3(-infinity), half3(infinity), offset > 0.0F));
        const float3 at = entries(uint3(as_type<ushort3>(code)));
        const bool3 between = metal::isfinite(code) & (offset != 0.0F);
        return metal::any(between) ? metal::select(at, metal::mix(at, entries(uint3(as_type<ushort3>(next))), offset / (float3(next) - float3(code))), between) : at;
    };
    const auto linear = [&] {
        const float3 position = lattice_position(color, parameters, parameters.length);
        const float3 lower = metal::floor(position);
        const float3 sample = entries(uint3(lower));
        return metal::all(position == lower) ? sample : metal::mix(sample, entries(uint3(metal::ceil(position))), position - lower);
    };
    const auto inverse = [&](const Monotonic_span_parameters span, const uint channel) {
        const auto entry = [&](const uint index) { return table_entry(parameters.table, index)[channel]; };
        const uint start = uint(span.start);
        const float first = entry(start);
        const float last = entry(uint(span.end));
        const float bounded = metal::isnan(color[channel]) ? first : metal::clamp(color[channel], metal::min(first, last), metal::max(first, last));
        const uint above = partition_point(start, uint(span.end) + 1U, [&](const uint index) { return !(span.rising != 0U ? bounded <= entry(index) : bounded >= entry(index)); });
        const uint lower = above - uint(above > start);
        const float near = entry(lower);
        const float gap = entry(above) - near;
        const float position = float(lower) + (above > lower && gap != 0.0F ? (bounded - near) / gap : 0.0F);
        const float low = float3(parameters.domain_minimum)[channel];
        return low + position / float(parameters.length - 1U) * (float3(parameters.domain_maximum)[channel] - low);
    };
    const auto restored = [&](const float3 mapped) {
        const uint3 order = 2U - channel_order(color.bgr);
        const float chroma = color[order.x] - color[order.z];
        const float middle = mapped[order.z] + (chroma == 0.0F ? 0.0F : (color[order.y] - color[order.z]) / chroma) * (mapped[order.x] - mapped[order.z]);
        return metal::select(mapped, float3(middle), uint3(0U, 1U, 2U) == order.y);
    };
    const float3 mapped = (parameters.flags & channel_curve_flag_inverted) != 0U      ? float3(inverse(parameters.red, 0U), inverse(parameters.green, 1U), inverse(parameters.blue, 2U))
                          : (parameters.flags & channel_curve_flag_half_domain) != 0U ? coded()
                                                                                      : linear();
    return parameters.hue_adjust != 0U ? restored(mapped) : mapped;
}

inline auto range_applied(const float3 color, const Range_parameters parameters) -> float3 { return metal::clamp(color * parameters.gain + parameters.offset, parameters.low, parameters.high); }

template <bool Inverted>
inline auto agx_log(const float3 light) -> float3 {
    constexpr float stops_below_gray = 10.0F;
    constexpr float stops_above_gray = 15.0F;
    constexpr float logarithmic_slope = 1.0F / (stops_below_gray + stops_above_gray);
    constexpr float black = 0.18F / float(1U << uint(stops_below_gray));
    const Log_curve_parameters curve = {
        .log2_slope = packed_float3(logarithmic_slope),
        .log_side_offset = packed_float3(-logarithmic_slope * metal::log2(black)),
        .lin_side_slope = packed_float3(1.0F),
        .lin_side_offset = packed_float3(0.0F),
        .has_camera = 1U,
        .lin_side_break = packed_float3(black),
        .linear_slope = packed_float3(logarithmic_slope / (black * M_LN2_F))
    };
    return Inverted ? log_curve_inverse(curve, light) : log_curve_forward(curve, light);
}

inline auto cdl_applied(const float3 color, const Cdl_parameters parameters) -> float3 {
    const auto bounded = [&](const float3 value) { return parameters.clamps != 0U ? metal::saturate(value) : value; };
    const auto raised = [&](const float3 value) {
        return metal::select(metal::select(metal::fast::powr(metal::max(value, 0.0F), float3(parameters.power)), value, value < 0.0F), float3(0.0F), metal::isnan(value));
    };
    const auto saturated = [&](const float3 value) {
        const float luma = metal::dot(value, float3(parameters.luma));
        return luma + parameters.saturation * (value - luma);
    };
    return parameters.forward != 0U ? bounded(saturated(raised(bounded(color * float3(parameters.slope) + float3(parameters.offset)))))
                                    : bounded((raised(bounded(saturated(bounded(color)))) - float3(parameters.offset)) * float3(parameters.slope));
}
#endif
