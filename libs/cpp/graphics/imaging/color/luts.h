#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/transfers.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#include "records.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Lut_interpolation_code : uint32_t { lut_interpolation_code_trilinear, lut_interpolation_code_tetrahedral } Lut_interpolation_code;

typedef enum __attribute__((flag_enum)) Channel_curve_flags : uint32_t {
    channel_curve_flag_none = 0U,
    channel_curve_flag_half_domain = 1U << 0U,
    channel_curve_flag_inverted = 1U << 1U
} Channel_curve_flags;

static_assert(sizeof(Lut_interpolation_code) == 4U && alignof(Lut_interpolation_code) == 4U);
static_assert(sizeof(Channel_curve_flags) == 4U && alignof(Channel_curve_flags) == 4U);

typedef struct Cube_parameters {
    Lut_interpolation_code interpolation;
    uint32_t size;
    packed_float3 domain_minimum;
    packed_float3 domain_maximum;
    metal_table_texture lattice MEANING("Entries in rows of any width, red first, then green, then blue");
    metal_table_texture_3d volume MEANING("Entries as a volume, in place of the rows");
    float kept_tone MEANING("Share of the picture's own light and dark kept, 0 takes the table's");
    float kept_color MEANING("Share of the picture's own color kept, 0 takes the table's");
    uint32_t extended MEANING("1 carries light on beyond the table, past its last entries by the same factor and below its first ones at the same distance. 0 stops at both");
    uint32_t reserved;
} Cube_parameters;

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

static_assert(sizeof(Cube_parameters) == 64U && alignof(Cube_parameters) == 8U);
static_assert(__builtin_offsetof(Cube_parameters, lattice) == 32U && __builtin_offsetof(Cube_parameters, volume) == 40U);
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

template <typename Read>
[[gnu::always_inline, gnu::flatten]] inline auto lattice_sampled(const float3 color, const Cube_parameters parameters, const Read read) -> float3 {
    const auto interpolated = [&] {
        const float3 position = linearstep(float3(parameters.domain_minimum), float3(parameters.domain_maximum), color) * float(parameters.size - 1U);
        const uint3 node = metal::min(uint3(position), parameters.size - 2U);
        const float3 fraction = position - float3(node);
        const auto between = [&](const uint axis, const auto sample) {
            const float share = fraction[axis];
            return share <= 0.0F ? sample(0U) : share >= 1.0F ? sample(1U) : metal::mix(sample(0U), sample(1U), share);
        };
        const auto trilinear = [&] {
            return between(2U, [&](const uint z) { return between(1U, [&](const uint y) { return between(0U, [&](const uint x) { return read(node + uint3(x, y, z)); }); }); });
        };
        return parameters.interpolation == lut_interpolation_code_tetrahedral ? tetrahedral(fraction, [&](const uint3 offset) { return read(node + offset); }) : trilinear();
    };
    return parameters.size == 0U ? color : parameters.size == 1U ? read(uint3(0U)) : interpolated();
}

template <typename Read>
[[gnu::always_inline, gnu::flatten]] inline auto cube_looked(const float3 color, const Cube_parameters parameters, const Read read) -> float3 {
    const float3 ratio = color / metal::max(float3(parameters.domain_maximum), FLT_MIN);
    const float excess = parameters.extended != 0U ? metal::max(metal::max3(ratio.r, ratio.g, ratio.b), 1.0F) : 1.0F;
    const float3 held = excess > 1.0F ? color / excess : color;
    const float3 beneath = parameters.extended != 0U && parameters.size > 0U ? metal::min(held - float3(parameters.domain_minimum), 0.0F) : float3(0.0F);
    const float3 looked = excess * (lattice_sampled(held, parameters, read) + beneath);
    const auto parted = [&] {
        const float2 light(metal::dot(color, luminance_weights()), metal::dot(looked, luminance_weights()));
        const float level = metal::mix(light.y, light.x, parameters.kept_tone);
        const float3 tint = metal::mix(looked * safe_div(1.0F, light.y), color * safe_div(1.0F, light.x), parameters.kept_color);
        return light.x > 0.0F && light.y > 0.0F ? level * tint : metal::mix(looked, color, metal::max(parameters.kept_tone, parameters.kept_color));
    };
    return parameters.kept_tone != 0.0F || parameters.kept_color != 0.0F ? parted() : looked;
}

template <typename Table>
[[gnu::always_inline, gnu::flatten]] inline auto cube_from(const float3 color, const Cube_parameters parameters, const Table table) -> float3 {
    return cube_looked(color, parameters, [&](const uint3 at) { return table_entry(table, at.x + parameters.size * (at.y + parameters.size * at.z)).rgb; });
}

[[gnu::always_inline, gnu::flatten]] inline auto cube_applied(const float3 color, const Cube_parameters parameters) -> float3 {
    const auto held = [&] { return cube_looked(color, parameters, [&](const uint3 at) { return parameters.volume.read(at, 0U).rgb; }); };
    return metal::is_null_texture(parameters.volume) ? cube_from(color, parameters, parameters.lattice) : held();
}

template <typename Table>
[[gnu::always_inline, gnu::flatten]] inline auto channel_curve_from(const float3 color, const Channel_curve_parameters parameters, const Table table) -> float3 {
    const auto entries = [&](const uint3 index) {
        const float3 first = table_entry(table, index.x).rgb;
        return metal::all(index == index.x) ? first : float3(first.r, table_entry(table, index.y).g, table_entry(table, index.z).b);
    };
    const auto coded = [&] {
        constexpr float limit = float(metal::numeric_limits<half>::max());
        constexpr half infinity = metal::numeric_limits<half>::infinity();
        const float3 bounded = metal::select(color, metal::clamp(color, -limit, limit), metal::isfinite(color));
        const half3 code = half3(bounded);
        const float3 offset = bounded - float3(code);
        const float3 at = entries(uint3(as_type<ushort3>(code)));
        const bool3 between = metal::isfinite(code) & (offset != 0.0F);
        const auto interpolated = [&] {
            const half3 next = metal::nextafter(code, metal::select(half3(-infinity), half3(infinity), offset > 0.0F));
            const half3 sample = metal::select(code, next, between);
            const float3 share = safe_div(offset, float3(sample) - float3(code));
            return metal::select(at, metal::mix(at, entries(uint3(as_type<ushort3>(sample))), share), between);
        };
        return metal::any(between) ? interpolated() : at;
    };
    const auto linear = [&] {
        const float3 position = linearstep(float3(parameters.domain_minimum), float3(parameters.domain_maximum), color) * float(parameters.length - 1U);
        const float3 lower = metal::floor(position);
        const float3 sample = entries(uint3(lower));
        const bool3 exact = position == lower;
        return metal::all(exact) ? sample : metal::select(metal::mix(sample, entries(uint3(metal::ceil(position))), position - lower), sample, exact);
    };
    const auto inverse = [&](const Monotonic_span_parameters span, const uint channel) {
        const auto entry = [&](const uint index) { return table_entry(table, index)[channel]; };
        const uint start = uint(span.start);
        const float first = entry(start);
        const uint end = uint(span.end);
        const float last = entry(end);
        const float bounded = metal::isnan(color[channel]) ? first : metal::clamp(color[channel], metal::min(first, last), metal::max(first, last));
        const uint above = partition_point(start, end, [&](const uint index) { return span.rising != 0U ? entry(index) < bounded : entry(index) > bounded; });
        const uint lower = above - uint(above > start);
        const float near = lower == start ? first : entry(lower);
        const float far = above == end ? last : above == lower ? near : entry(above);
        const float position = float(lower) + linearstep(near, far, bounded);
        const float low = float3(parameters.domain_minimum)[channel];
        return metal::mix(low, float3(parameters.domain_maximum)[channel], safe_div(position, float(parameters.length - 1U)));
    };
    const auto restored = [&](const float3 mapped) {
        const uint3 order = 2U - channel_order(color.bgr);
        const float share = linearstep(color[order.z], color[order.x], color[order.y]);
        const float middle = share == 0.0F ? mapped[order.z] : share == 1.0F ? mapped[order.x] : metal::mix(mapped[order.z], mapped[order.x], share);
        return metal::select(mapped, float3(middle), uint3(0U, 1U, 2U) == order.y);
    };
    const auto mapped = [&] {
        const float3 value = (parameters.flags & channel_curve_flag_inverted) != 0U      ? float3(inverse(parameters.red, 0U), inverse(parameters.green, 1U), inverse(parameters.blue, 2U))
                             : (parameters.flags & channel_curve_flag_half_domain) != 0U ? coded()
                                                                                         : linear();
        return parameters.hue_adjust != 0U && present(color) ? restored(value) : value;
    };
    return parameters.length == 0U ? color : mapped();
}

[[gnu::always_inline, gnu::flatten]] inline auto channel_curve_applied(const float3 color, const Channel_curve_parameters parameters) -> float3 {
    return channel_curve_from(color, parameters, parameters.table);
}

inline auto affine_applied(const float3 color, const Affine_parameters parameters) -> float3 { return (transform(parameters.matrix) * float4(color, 1.0F)).rgb; }

inline auto range_applied(const float3 color, const Range_parameters parameters) -> float3 { return metal::clamp(color * parameters.gain + parameters.offset, parameters.low, parameters.high); }

template <bool Inverted>
inline auto agx_log(const float3 light) -> float3 {
    const float below = 10.0F;
    const float above = 15.0F;
    const float slope = 1.0F / (below + above);
    const float black = 0.18F * metal::exp2(-below);
    const float offset = -slope * metal::log2(black);
    const float toe = slope / (black * 0x1.62E430p-1F);
    const Log_curve_parameters curve = {
        .log2_slope = {slope, slope, slope},
        .log_side_offset = {offset, offset, offset},
        .linear_side_slope = {1.0F, 1.0F, 1.0F},
        .linear_side_offset = {0.0F, 0.0F, 0.0F},
        .has_camera = 1U,
        .linear_side_break = {black, black, black},
        .linear_slope = {toe, toe, toe},
    };
    return log_curve_applied(curve, light, Inverted);
}

inline auto cdl_applied(const float3 color, const Cdl_parameters parameters) -> float3 {
    const auto bounded = [&](const float3 value) { return parameters.clamps != 0U ? metal::saturate(value) : value; };
    const auto raised = [&](const float3 value) {
        const float3 signal = metal::select(value, float3(0.0F), metal::isnan(value));
        return metal::select(metal::powr(metal::max(bounded(signal), 0.0F), float3(parameters.power)), signal, bool3(parameters.clamps == 0U) && signal < 0.0F);
    };
    const auto saturated = [&](const float3 value) {
        const float luma = metal::dot(value, float3(parameters.luma));
        return metal::fma(float3(parameters.saturation), value - luma, float3(luma));
    };
    const float3 slope = float3(parameters.slope);
    const float3 offset = float3(parameters.offset);
    return bounded(parameters.forward != 0U ? saturated(raised(metal::fma(color, slope, offset))) : (raised(saturated(bounded(color))) - offset) * slope);
}
#endif
