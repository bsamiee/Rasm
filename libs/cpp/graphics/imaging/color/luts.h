#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#include "measures.h"
#include "step_arguments.h"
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
    metal_table_texture lattice MEANING("Entries in rows of any width, red first, then green, then blue. None reads them behind the record");
    metal_table_texture_3d volume MEANING("Entries as a volume, in place of the rows");
    float kept_tone PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the picture's own light and dark kept, 0 takes the table's");
    float kept_color PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the picture's own color kept, 0 takes the table's");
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

static_assert(sizeof(Cube_parameters) == 64U && alignof(Cube_parameters) == 8U);
static_assert(__builtin_offsetof(Cube_parameters, lattice) == 32U && __builtin_offsetof(Cube_parameters, volume) == 40U);
static_assert(sizeof(Monotonic_span_parameters) == 12U && alignof(Monotonic_span_parameters) == 4U);
static_assert(sizeof(Channel_curve_parameters) == 80U && alignof(Channel_curve_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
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

[[gnu::always_inline, gnu::flatten]] inline auto cube_applied(const float3 color, const Cube_parameters parameters, const Step_payload payload) -> float3 {
    const Step_texels lattice = payload.texels(parameters.lattice);
    const bool solid = !metal::is_null_texture(parameters.volume);
    return cube_looked(
        color, parameters, [&](const uint3 at) { return (solid ? parameters.volume.read(at, 0U) : table_entry(lattice, at.x + parameters.size * (at.y + parameters.size * at.z))).rgb; });
}

[[gnu::always_inline, gnu::flatten]] inline auto channel_curve_applied(const float3 color, const Channel_curve_parameters parameters, const Step_payload payload) -> float3 {
    const Step_texels table = payload.texels(parameters.table);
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
#endif
