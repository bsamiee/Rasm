#pragma once

#include <ShaderTypes.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum LutInterpolationCode {
    LutInterpolationCodeTrilinear,
    LutInterpolationCodeTetrahedral,
} LutInterpolationCode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct CubeParameters {
    LutInterpolationCode Interpolation;
    uint32_t Size;
    packed_float3 DomainMinimum;
    packed_float3 DomainMaximum;
    TableTexture Lattice;
} CubeParameters;

typedef struct MonotonicSpanParameters {
    uint32_t Rising;
    int32_t Start;
    int32_t End;
} MonotonicSpanParameters;

typedef struct ChannelCurveParameters {
    packed_float3 DomainMinimum;
    packed_float3 DomainMaximum;
    uint32_t Length;
    uint32_t HalfDomain;
    uint32_t HueAdjust;
    uint32_t Inverted;
    MonotonicSpanParameters Red;
    MonotonicSpanParameters Green;
    MonotonicSpanParameters Blue;
    TableTexture Table;
} ChannelCurveParameters;

typedef struct AffineParameters {
    packed_float4x4 Matrix;
} AffineParameters;

typedef struct RangeParameters {
    uint32_t HasMinimum;
    packed_float2 Minimum;
    uint32_t HasMaximum;
    packed_float2 Maximum;
    uint32_t Clamps;
} RangeParameters;

typedef struct CdlParameters {
    uint32_t Forward;
    uint32_t Clamps;
    packed_float3 Slope;
    packed_float3 Offset;
    packed_float3 Power;
    float Saturation;
    packed_float3 Luma;
} CdlParameters;

typedef struct SignalColor {
    packed_float4 Color;
} SignalColor;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto folded_entry(const TableTexture table, const uint index) -> float4 { return table.read(uint2(index % table.get_width(), index / table.get_width())); }

inline auto lattice_node(const device CubeParameters& parameters, const int3 node) -> float3 {
    const int size = int(parameters.Size);
    return folded_entry(parameters.Lattice, uint(node.x + size * (node.y + size * node.z))).rgb;
}

inline auto cube_trilinear(const device CubeParameters& parameters, const int3 node, const float3 fraction) -> float3 {
    const float3 near = metal::mix(metal::mix(lattice_node(parameters, node), lattice_node(parameters, node + int3(1, 0, 0)), fraction.x),
                                   metal::mix(lattice_node(parameters, node + int3(0, 1, 0)), lattice_node(parameters, node + int3(1, 1, 0)), fraction.x),
                                   fraction.y);
    const float3 far = metal::mix(metal::mix(lattice_node(parameters, node + int3(0, 0, 1)), lattice_node(parameters, node + int3(1, 0, 1)), fraction.x),
                                  metal::mix(lattice_node(parameters, node + int3(0, 1, 1)), lattice_node(parameters, node + int3(1, 1, 1)), fraction.x),
                                  fraction.y);
    return metal::mix(near, far, fraction.z);
}

inline auto cube_tetrahedral(const device CubeParameters& parameters, const int3 node, const float3 fraction) -> float3 {
    const float3 c000 = lattice_node(parameters, node);
    const float3 c100 = lattice_node(parameters, node + int3(1, 0, 0));
    const float3 c010 = lattice_node(parameters, node + int3(0, 1, 0));
    const float3 c001 = lattice_node(parameters, node + int3(0, 0, 1));
    const float3 c110 = lattice_node(parameters, node + int3(1, 1, 0));
    const float3 c101 = lattice_node(parameters, node + int3(1, 0, 1));
    const float3 c011 = lattice_node(parameters, node + int3(0, 1, 1));
    const float3 c111 = lattice_node(parameters, node + int3(1, 1, 1));
    const float r = fraction.x;
    const float g = fraction.y;
    const float b = fraction.z;
    return r >= g && g >= b   ? c000 + r * (c100 - c000) + g * (c110 - c100) + b * (c111 - c110)
           : r >= b && b >= g ? c000 + r * (c100 - c000) + b * (c101 - c100) + g * (c111 - c101)
           : b >= r && r >= g ? c000 + b * (c001 - c000) + r * (c101 - c001) + g * (c111 - c101)
           : g >= r && r >= b ? c000 + g * (c010 - c000) + r * (c110 - c010) + b * (c111 - c110)
           : g >= b && b >= r ? c000 + g * (c010 - c000) + b * (c011 - c010) + r * (c111 - c011)
                              : c000 + b * (c001 - c000) + g * (c011 - c001) + r * (c111 - c011);
}

inline auto cube_applied(const float3 color, const device CubeParameters& parameters) -> float3 {
    const float last = float(parameters.Size - 1U);
    const float3 domain = float3(parameters.DomainMaximum) - float3(parameters.DomainMinimum);
    const float3 position = metal::min(metal::max(metal::select(float3(0.0F), (color - float3(parameters.DomainMinimum)) / domain, domain != 0.0F) * last, 0.0F), last);
    const int3 node = metal::min(int3(position), int3(int(parameters.Size) - 2));
    switch (parameters.Interpolation) {
    case LutInterpolationCodeTrilinear:
        return cube_trilinear(parameters, node, position - float3(node));
    case LutInterpolationCodeTetrahedral:
        return cube_tetrahedral(parameters, node, position - float3(node));
    }
}

inline auto curve_entry(const device ChannelCurveParameters& parameters, const uint index) -> float3 { return folded_entry(parameters.Table, index).rgb; }

inline auto half_coded(const device ChannelCurveParameters& parameters, const uint channel, const float value) -> float {
    const half code = half(value);
    const half next = metal::nextafter(code, value > float(code) ? metal::numeric_limits<half>::infinity() : -metal::numeric_limits<half>::infinity());
    const float at = curve_entry(parameters, as_type<ushort>(code))[channel];
    return metal::isfinite(code) && metal::isfinite(next) && float(code) != value
               ? metal::mix(at, curve_entry(parameters, as_type<ushort>(next))[channel], (value - float(code)) / (float(next) - float(code)))
               : at;
}

inline auto channel_curve_linear(const device ChannelCurveParameters& parameters, const float3 value) -> float3 {
    const float last = float(parameters.Length - 1U);
    const float3 position = metal::min(metal::max((value - float3(parameters.DomainMinimum)) / (float3(parameters.DomainMaximum) - float3(parameters.DomainMinimum)) * last, 0.0F), last);
    const uint3 low = uint3(metal::floor(position));
    const uint3 high = uint3(metal::ceil(position));
    const float3 fraction = position - metal::floor(position);
    return float3(metal::mix(curve_entry(parameters, low.x).r, curve_entry(parameters, high.x).r, fraction.x),
                  metal::mix(curve_entry(parameters, low.y).g, curve_entry(parameters, high.y).g, fraction.y),
                  metal::mix(curve_entry(parameters, low.z).b, curve_entry(parameters, high.z).b, fraction.z));
}

inline auto channel_curve_sample(const device ChannelCurveParameters& parameters, const float3 value) -> float3 {
    return parameters.HalfDomain != 0U ? float3(half_coded(parameters, 0U, value.r), half_coded(parameters, 1U, value.g), half_coded(parameters, 2U, value.b))
                                       : channel_curve_linear(parameters, value);
}

inline auto monotonic_above(const device ChannelCurveParameters& parameters, const device MonotonicSpanParameters& span, const uint channel, const float value) -> uint {
    uint low = uint(span.Start);
    uint high = uint(span.End) + 1U;
    while (low < high) {
        const uint middle = (low + high) / 2U;
        const float entry = curve_entry(parameters, middle)[channel];
        if (span.Rising != 0U ? value <= entry : value >= entry) {
            high = middle;
        } else {
            low = middle + 1U;
        }
    }
    return low;
}

inline auto channel_curve_inverse(const device ChannelCurveParameters& parameters, const device MonotonicSpanParameters& span, const uint channel, const float value) -> float {
    const float first = curve_entry(parameters, uint(span.Start))[channel];
    const float last = curve_entry(parameters, uint(span.End))[channel];
    const float bounded = metal::isnan(value) ? first : metal::clamp(value, metal::min(first, last), metal::max(first, last));
    const uint above = monotonic_above(parameters, span, channel, bounded);
    const float position =
        above == uint(span.Start)
            ? float(span.Start)
            : float(above - 1U) + (bounded - curve_entry(parameters, above - 1U)[channel]) / (curve_entry(parameters, above)[channel] - curve_entry(parameters, above - 1U)[channel]);
    const float low = float3(parameters.DomainMinimum)[channel];
    return low + position / float(parameters.Length - 1U) * (float3(parameters.DomainMaximum)[channel] - low);
}

inline auto hue_restored(const float3 original, const float3 mapped) -> float3 {
    const uint high = original.x >= original.y ? (original.x >= original.z ? 0U : 2U) : (original.y >= original.z ? 1U : 2U);
    const uint low = original.x < original.y ? (original.x < original.z ? 0U : 2U) : (original.y < original.z ? 1U : 2U);
    const uint middle = 3U - high - low;
    const float chroma = original[high] - original[low];
    const float restored = mapped[low] + (chroma == 0.0F ? 0.0F : (original[middle] - original[low]) / chroma) * (mapped[high] - mapped[low]);
    return metal::select(mapped, float3(restored), uint3(0U, 1U, 2U) == middle);
}

inline auto channel_curve_applied(const float3 color, const device ChannelCurveParameters& parameters) -> float3 {
    const float3 mapped = parameters.Inverted != 0U ? float3(channel_curve_inverse(parameters, parameters.Red, 0U, color.r),
                                                             channel_curve_inverse(parameters, parameters.Green, 1U, color.g),
                                                             channel_curve_inverse(parameters, parameters.Blue, 2U, color.b))
                                                    : channel_curve_sample(parameters, color);
    return parameters.HueAdjust != 0U ? hue_restored(color, mapped) : mapped;
}

inline auto range_applied(const float3 color, const device RangeParameters& parameters) -> float3 {
    const float2 bottom = float2(parameters.Minimum);
    const float2 top = float2(parameters.Maximum);
    const float infinity = metal::numeric_limits<float>::infinity();
    const float gain = (top.y - bottom.y) / (top.x - bottom.x);
    const float4 bounds =
        parameters.HasMinimum != 0U && parameters.HasMaximum != 0U
            ? float4(gain, bottom.y - bottom.x * gain, parameters.Clamps != 0U ? metal::min(bottom.y, top.y) : -infinity, parameters.Clamps != 0U ? metal::max(bottom.y, top.y) : infinity)
        : parameters.HasMinimum != 0U ? float4(1.0F, bottom.y - bottom.x, bottom.y, infinity)
        : parameters.HasMaximum != 0U ? float4(1.0F, top.y - top.x, -infinity, top.y)
                                      : float4(1.0F, 0.0F, -infinity, infinity);
    return metal::clamp(color * bounds.x + bounds.y, bounds.z, bounds.w);
}

inline auto cdl_bounded(const device CdlParameters& parameters, const float3 color) -> float3 { return parameters.Clamps != 0U ? metal::min(metal::max(color, 0.0F), 1.0F) : color; }

inline auto cdl_saturated(const device CdlParameters& parameters, const float3 color, const float saturation) -> float3 {
    const float luma = metal::dot(color, float3(parameters.Luma));
    return luma + saturation * (color - luma);
}

inline auto cdl_raised(const float3 color, const float3 power) -> float3 { return metal::select(metal::select(metal::powr(color, power), color, color < 0.0F), float3(0.0F), metal::isnan(color)); }

inline auto cdl_applied(const float3 color, const device CdlParameters& parameters) -> float3 {
    return parameters.Forward != 0U
               ? cdl_bounded(
                     parameters,
                     cdl_saturated(parameters, cdl_raised(cdl_bounded(parameters, color * float3(parameters.Slope) + float3(parameters.Offset)), float3(parameters.Power)), parameters.Saturation))
               : cdl_bounded(parameters,
                             (cdl_raised(cdl_bounded(parameters, cdl_saturated(parameters, cdl_bounded(parameters, color), 1.0F / metal::max(parameters.Saturation, 0.01F))),
                                         1.0F / metal::max(float3(parameters.Power), 0.01F))
                              - float3(parameters.Offset))
                                 * (1.0F / metal::max(float3(parameters.Slope), 0.01F)));
}
#endif
