#pragma once

#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Lut_interpolation_code {
    lut_interpolation_code_trilinear,
    lut_interpolation_code_tetrahedral,
} Lut_interpolation_code;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Cube_parameters {
    Lut_interpolation_code interpolation;
    uint32_t size;
    packed_float3 domain_minimum;
    packed_float3 domain_maximum;
    rasm_metal_table_texture lattice;
} Cube_parameters;

typedef struct Monotonic_span_parameters {
    uint32_t rising;
    int32_t start;
    int32_t end;
} Monotonic_span_parameters;

typedef struct Channel_curve_parameters {
    packed_float3 domain_minimum;
    packed_float3 domain_maximum;
    uint32_t length;
    uint32_t half_domain;
    uint32_t hue_adjust;
    uint32_t inverted;
    Monotonic_span_parameters red;
    Monotonic_span_parameters green;
    Monotonic_span_parameters blue;
    rasm_metal_table_texture table;
} Channel_curve_parameters;

typedef struct Affine_parameters {
    rasm_metal_packed_float4x4 matrix;
} Affine_parameters;

typedef struct Range_parameters {
    uint32_t has_minimum;
    packed_float2 minimum;
    uint32_t has_maximum;
    packed_float2 maximum;
    uint32_t clamps;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto folded_entry(const rasm_metal_table_texture table, const uint index) -> float4 { return table.read(uint2(index % table.get_width(), index / table.get_width())); }

inline auto lattice_node(const device Cube_parameters& parameters, const int3 node) -> float3 {
    const int size = int(parameters.size);
    return folded_entry(parameters.lattice, uint(node.x + size * (node.y + size * node.z))).rgb;
}

inline auto cube_trilinear(const device Cube_parameters& parameters, const int3 node, const float3 fraction) -> float3 {
    const float3 near = metal::mix(metal::mix(lattice_node(parameters, node), lattice_node(parameters, node + int3(1, 0, 0)), fraction.x),
                                   metal::mix(lattice_node(parameters, node + int3(0, 1, 0)), lattice_node(parameters, node + int3(1, 1, 0)), fraction.x),
                                   fraction.y);
    const float3 far = metal::mix(metal::mix(lattice_node(parameters, node + int3(0, 0, 1)), lattice_node(parameters, node + int3(1, 0, 1)), fraction.x),
                                  metal::mix(lattice_node(parameters, node + int3(0, 1, 1)), lattice_node(parameters, node + int3(1, 1, 1)), fraction.x),
                                  fraction.y);
    return metal::mix(near, far, fraction.z);
}

inline auto cube_tetrahedral(const device Cube_parameters& parameters, const int3 node, const float3 fraction) -> float3 {
    const uint high = fraction.x >= fraction.y ? (fraction.x >= fraction.z ? 0U : 2U) : (fraction.y >= fraction.z ? 1U : 2U);
    const uint low = fraction.z <= fraction.y ? (fraction.z <= fraction.x ? 2U : 0U) : (fraction.y <= fraction.x ? 1U : 0U);
    const uint middle = 3U - high - low;
    const uint3 axes = uint3(0U, 1U, 2U);
    const float3 start = lattice_node(parameters, node);
    const float3 first = lattice_node(parameters, node + int3(axes == high));
    const float3 second = lattice_node(parameters, node + int3(axes != low));
    const float3 end = lattice_node(parameters, node + 1);
    return start + fraction[high] * (first - start) + fraction[middle] * (second - first) + fraction[low] * (end - second);
}

inline auto cube_applied(const float3 color, const device Cube_parameters& parameters) -> float3 {
    const float last = float(parameters.size - 1U);
    const float3 domain = float3(parameters.domain_maximum) - float3(parameters.domain_minimum);
    const float3 position = metal::min(metal::max(metal::select(float3(0.0F), (color - float3(parameters.domain_minimum)) / domain, domain != 0.0F) * last, 0.0F), last);
    const int3 node = metal::min(int3(position), int3(int(parameters.size) - 2));
    switch (parameters.interpolation) {
    case lut_interpolation_code_trilinear:
        return cube_trilinear(parameters, node, position - float3(node));
    case lut_interpolation_code_tetrahedral:
        return cube_tetrahedral(parameters, node, position - float3(node));
    }
}

inline auto curve_entry(const device Channel_curve_parameters& parameters, const uint index) -> float3 { return folded_entry(parameters.table, index).rgb; }

inline auto half_coded(const device Channel_curve_parameters& parameters, const uint channel, const float value) -> float {
    constexpr float limit = float(metal::numeric_limits<half>::max());
    const float bounded = metal::isfinite(value) ? metal::clamp(value, -limit, limit) : value;
    const half code = half(bounded);
    const float at = curve_entry(parameters, as_type<ushort>(code))[channel];
    const float offset = bounded - float(code);
    if (!metal::isfinite(code) || offset == 0.0F) {
        return at;
    }
    const half next = metal::nextafter(code, offset > 0.0F ? metal::numeric_limits<half>::infinity() : -metal::numeric_limits<half>::infinity());
    return metal::mix(at, curve_entry(parameters, as_type<ushort>(next))[channel], offset / (float(next) - float(code)));
}

inline auto channel_curve_linear(const device Channel_curve_parameters& parameters, const float3 value) -> float3 {
    const float last = float(parameters.length - 1U);
    const float3 position = metal::min(metal::max((value - float3(parameters.domain_minimum)) / (float3(parameters.domain_maximum) - float3(parameters.domain_minimum)) * last, 0.0F), last);
    const float3 lower = metal::floor(position);
    const uint3 low = uint3(lower);
    const uint3 high = uint3(metal::ceil(position));
    const float3 fraction = position - lower;
    return float3(metal::mix(curve_entry(parameters, low.x).r, curve_entry(parameters, high.x).r, fraction.x),
                  metal::mix(curve_entry(parameters, low.y).g, curve_entry(parameters, high.y).g, fraction.y),
                  metal::mix(curve_entry(parameters, low.z).b, curve_entry(parameters, high.z).b, fraction.z));
}

inline auto channel_curve_sample(const device Channel_curve_parameters& parameters, const float3 value) -> float3 {
    return parameters.half_domain != 0U ? float3(half_coded(parameters, 0U, value.r), half_coded(parameters, 1U, value.g), half_coded(parameters, 2U, value.b))
                                        : channel_curve_linear(parameters, value);
}

inline auto monotonic_above(const device Channel_curve_parameters& parameters, const device Monotonic_span_parameters& span, const uint channel, const float value) -> uint {
    uint low = uint(span.start);
    uint high = uint(span.end) + 1U;
    while (low < high) {
        const uint middle = (low + high) / 2U;
        const float entry = curve_entry(parameters, middle)[channel];
        if (span.rising != 0U ? value <= entry : value >= entry) {
            high = middle;
        } else {
            low = middle + 1U;
        }
    }
    return low;
}

inline auto channel_curve_inverse(const device Channel_curve_parameters& parameters, const device Monotonic_span_parameters& span, const uint channel, const float value) -> float {
    const float first = curve_entry(parameters, uint(span.start))[channel];
    const float last = curve_entry(parameters, uint(span.end))[channel];
    const float bounded = metal::isnan(value) ? first : metal::clamp(value, metal::min(first, last), metal::max(first, last));
    const uint above = monotonic_above(parameters, span, channel, bounded);
    float position = float(span.start);
    if (above > uint(span.start)) {
        const float near = curve_entry(parameters, above - 1U)[channel];
        position = float(above - 1U) + (bounded - near) / (curve_entry(parameters, above)[channel] - near);
    }
    const float low = float3(parameters.domain_minimum)[channel];
    return low + position / float(parameters.length - 1U) * (float3(parameters.domain_maximum)[channel] - low);
}

inline auto hue_restored(const float3 original, const float3 mapped) -> float3 {
    const uint2 red_green = original.r > original.g ? uint2(1U, 0U) : uint2(0U, 1U);
    const bool red_green_high = original[red_green.y] > original.b;
    const uint high = red_green_high ? red_green.y : 2U;
    const uint remaining = red_green_high ? 2U : red_green.y;
    const bool swap = original[red_green.x] > original[remaining];
    const uint low = swap ? remaining : red_green.x;
    const uint middle = swap ? red_green.x : remaining;
    const float chroma = original[high] - original[low];
    const float restored = mapped[low] + (chroma == 0.0F ? 0.0F : (original[middle] - original[low]) / chroma) * (mapped[high] - mapped[low]);
    return metal::select(mapped, float3(restored), uint3(0U, 1U, 2U) == middle);
}

inline auto channel_curve_applied(const float3 color, const device Channel_curve_parameters& parameters) -> float3 {
    const float3 mapped = parameters.inverted != 0U ? float3(channel_curve_inverse(parameters, parameters.red, 0U, color.r),
                                                             channel_curve_inverse(parameters, parameters.green, 1U, color.g),
                                                             channel_curve_inverse(parameters, parameters.blue, 2U, color.b))
                                                    : channel_curve_sample(parameters, color);
    return parameters.hue_adjust != 0U ? hue_restored(color, mapped) : mapped;
}

inline auto range_applied(const float3 color, const device Range_parameters& parameters) -> float3 {
    const float2 bottom = float2(parameters.minimum);
    const float2 top = float2(parameters.maximum);
    const float infinity = metal::numeric_limits<float>::infinity();
    const float gain = (top.y - bottom.y) / (top.x - bottom.x);
    const float4 bounds =
        parameters.has_minimum != 0U && parameters.has_maximum != 0U
            ? float4(gain, bottom.y - bottom.x * gain, parameters.clamps != 0U ? metal::min(bottom.y, top.y) : -infinity, parameters.clamps != 0U ? metal::max(bottom.y, top.y) : infinity)
        : parameters.has_minimum != 0U ? float4(1.0F, bottom.y - bottom.x, bottom.y, infinity)
        : parameters.has_maximum != 0U ? float4(1.0F, top.y - top.x, -infinity, top.y)
                                       : float4(1.0F, 0.0F, -infinity, infinity);
    return metal::clamp(color * bounds.x + bounds.y, bounds.z, bounds.w);
}

inline auto cdl_bounded(const device Cdl_parameters& parameters, const float3 color) -> float3 { return parameters.clamps != 0U ? metal::min(metal::max(color, 0.0F), 1.0F) : color; }

inline auto cdl_saturated(const device Cdl_parameters& parameters, const float3 color, const float saturation) -> float3 {
    const float luma = metal::dot(color, float3(parameters.luma));
    return luma + saturation * (color - luma);
}

inline auto cdl_raised(const float3 color, const float3 power) -> float3 { return metal::select(metal::select(metal::powr(color, power), color, color < 0.0F), float3(0.0F), metal::isnan(color)); }

inline auto cdl_applied(const float3 color, const device Cdl_parameters& parameters) -> float3 {
    return parameters.forward != 0U
               ? cdl_bounded(
                     parameters,
                     cdl_saturated(parameters, cdl_raised(cdl_bounded(parameters, color * float3(parameters.slope) + float3(parameters.offset)), float3(parameters.power)), parameters.saturation))
               : cdl_bounded(parameters,
                             (cdl_raised(cdl_bounded(parameters, cdl_saturated(parameters, cdl_bounded(parameters, color), 1.0F / metal::max(parameters.saturation, 0.01F))),
                                         1.0F / metal::max(float3(parameters.power), 0.01F))
                              - float3(parameters.offset))
                                 * (1.0F / metal::max(float3(parameters.slope), 0.01F)));
}
#endif
