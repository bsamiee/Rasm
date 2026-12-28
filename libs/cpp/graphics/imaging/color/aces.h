#pragma once

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "step_arguments.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_aces_table_width = 361, imaging_aces_table_rows = 2 };

#ifdef __METAL_VERSION__

constexpr constant float aces_hue_turn = 360.0F;
constexpr constant float aces_reference_luminance = 100.0F;
constexpr constant float aces_cone_exponent = 0.42F;
constexpr constant float aces_cone_offset = 0.2713F * aces_reference_luminance;
constexpr constant float aces_tonescale_contrast = 1.15F;
constexpr constant float aces_tonescale_flare = 0.04F;
constexpr constant float aces_smooth_cusps = 0.12F;
constexpr constant float aces_focus_gain_blend = 0.3F;
constexpr constant float aces_compression_threshold = 0.75F;
constexpr constant float aces_hull_gamma_step = 0.4F;
constexpr constant float aces_hull_gamma_accuracy = 1e-5F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Aces_rendering {
    metal_packed_float3x3 aab_from_cone;
    metal_packed_float3x3 cone_from_aab;
    metal_packed_float3x3 reach_to_cone;
    metal_packed_float3x3 reach_from_cone;
    metal_packed_float3x3 limit_to_cone;
    metal_packed_float3x3 limit_from_cone;
    float adaptation;
    float white;
    float gamma;
    float ceiling;
    float forward_limit;
    float inverse_limit;
    float s2;
    float m2;
    float limit_j;
    float mid_j;
    float saturation;
    float saturation_threshold;
    float compression;
    float chroma_scale;
    float focus_distance;
    float lower_hull_gamma_inverse;
    float nominal_hues[12];
    int32_t nominal_counts[12];
    uint32_t nominal_length;
} Aces_rendering;

typedef struct Aces_parameters {
    metal_table_texture tables MEANING("Reach of chroma and cusps of the display by hue, as imaging_aces_table writes them, imaging_aces_table_width texels wide. None reads them behind the record");
    Aces_rendering rendering;
    uint32_t inverted MEANING("1 returns the light a display shows to the scene");
} Aces_parameters;

static_assert(sizeof(Aces_rendering) == 380U && alignof(Aces_rendering) == 4U);
static_assert(sizeof(Aces_parameters) == 392U && alignof(Aces_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]]
MEANING("Rendering for a display whose brightest light is peak in cd/m2 and whose primaries are those of limit under D65. The light it takes is ACEScg. The light it gives has the primaries of "
        "limit, 1 for 100 cd/m2") Aces_rendering imaging_aces_rendering_for(float peak, metal_working_gamut limit);

#ifdef __cplusplus
}
#endif

#else
template <typename T>
inline auto aces_compressed(const T value) -> T {
    const T response = metal::fast::powr(metal::abs(value), aces_cone_exponent);
    return metal::copysign(response / (aces_cone_offset + response), value);
}

template <typename T>
inline auto aces_uncompressed(const T value) -> T {
    const T limited = metal::min(metal::abs(value), 0.99F);
    return metal::copysign(metal::fast::powr(aces_cone_offset * limited / (1.0F - limited), 1.0F / aces_cone_exponent), value);
}

[[gnu::always_inline]] inline auto aces_rgb_from_aab(const Aces_rendering parameters, const metal_packed_float3x3 from_cone, const float3 aab) -> float3 {
    return transform(from_cone) * aces_uncompressed(transform(parameters.cone_from_aab) * aab);
}

[[gnu::always_inline]] inline auto aces_jmh(const Aces_rendering parameters, const metal_packed_float3x3 to_cone, const float3 rgb) -> float3 {
    const float3 aab = transform(parameters.aab_from_cone) * aces_compressed(transform(to_cone) * rgb);
    const float hue = metal::any(aab.yz != 0.0F) ? metal::precise::atan2(aab.z, aab.y) * (aces_hue_turn / (2.0F * M_PI_F)) : 0.0F;
    const float3 jmh = float3(aces_reference_luminance * metal::fast::powr(metal::max(aab.x, 0.0F), parameters.gamma), metal::fast::length(aab.yz), hue < 0.0F ? hue + aces_hue_turn : hue);
    return metal::select(jmh, float3(0.0F), bool3(aab.x <= 0.0F));
}

[[gnu::always_inline]] inline auto aces_aab(const Aces_rendering parameters, const float2 jm, const float2 direction) -> float3 {
    return float3(metal::fast::powr(jm.x / aces_reference_luminance, 1.0F / parameters.gamma), jm.y * direction);
}

template <bool Inverse>
[[gnu::always_inline]] inline auto aces_toned(const Aces_rendering parameters, const float lightness) -> float {
    const float response = parameters.white * metal::fast::powr(metal::abs(lightness) / aces_reference_luminance, 1.0F / parameters.gamma);
    const float linear = aces_uncompressed(response) / parameters.adaptation;
    const auto expanded = [&] {
        const float z = metal::clamp(linear, 0.0F, parameters.inverse_limit);
        const float level = (z + metal::fast::sqrt(z * (4.0F * aces_tonescale_flare + z))) * 0.5F;
        return level > 0.0F ? parameters.s2 / (metal::fast::powr(parameters.m2 / level, 1.0F / aces_tonescale_contrast) - 1.0F) : 0.0F;
    };
    const auto compressed = [&] {
        const float level = parameters.m2 * metal::fast::powr(linear / (linear + parameters.s2), aces_tonescale_contrast);
        return level * level / (level + aces_tonescale_flare);
    };
    const float toned = Inverse ? expanded() : compressed();
    const float adapted = aces_compressed(toned * parameters.adaptation) / parameters.white;
    return aces_reference_luminance * metal::fast::powr(adapted, parameters.gamma);
}

inline auto aces_direction(const float hue) -> float2 {
    const float turn = hue * (2.0F / aces_hue_turn);
    return float2(metal::cospi(turn), metal::sinpi(turn));
}

static inline auto aces_table_sample(const Step_texels tables, const float hue, const uint row) -> float4 {
    const uint last = tables.get_width() - 1U;
    const float sample = metal::clamp(hue, 0.0F, aces_hue_turn) * (float(last) / aces_hue_turn);
    const uint lower = metal::min(uint(sample), last);
    const float4 value = tables.read(uint2(lower, row));
    return lower < last && sample > float(lower) ? metal::mix(value, tables.read(uint2(lower + 1U, row)), sample - float(lower)) : value;
}

static inline auto aces_chroma_scale(const float2 direction, const float scale) -> float {
    const auto [c, s] = direction;
    const float norm =
        11.34072F * c + 16.46899F * (2.0F * c * c - 1.0F) + 7.88380F * (4.0F * c * c * c - 3.0F * c) + 14.66441F * s - 6.37224F * 2.0F * c * s + 9.19364F * (3.0F * s - 4.0F * s * s * s) + 77.12896F;
    return norm * scale;
}

template <uint Domain>
[[gnu::always_inline]] inline auto aces_knotted(const Aces_rendering parameters, const float at) -> float {
    const auto knot = [&](const uint index) { return float2(parameters.nominal_hues[index], float(parameters.nominal_counts[index])); };
    const uint above = partition_point(0U, parameters.nominal_length, [&](const uint index) { return knot(index)[Domain] <= at; });
    const float2 low = above == 0U ? float2(0.0F) : knot(above - 1U);
    const float2 high = above == parameters.nominal_length ? float2(aces_hue_turn) : knot(above);
    const float span = high[Domain] - low[Domain];
    const float share = span > 0.0F ? metal::saturate((at - low[Domain]) / span) : 1.0F;
    return metal::mix(low[1U - Domain], high[1U - Domain], share);
}

template <bool Inverse>
inline auto aces_toe(const float limit, const float shoulder, const float floor) {
    const float k2 = metal::max(floor, 0.001F);
    const float k1 = metal::fast::sqrt(shoulder * shoulder + k2 * k2);
    const float k3 = (limit + k1) / (limit + k2);
    return [=](const float value) -> float {
        const auto forward = [&] {
            const float b = metal::fma(k3, value, -k1);
            const float c = k2 * k3 * value;
            const float root = metal::sqrt(metal::max(metal::fma(b, b, 4.0F * c), 0.0F));
            return b < 0.0F ? 2.0F * c / (root - b) : 0.5F * (root + b);
        };
        return value > limit ? value : Inverse ? value * (value + k1) / (k3 * (value + k2)) : forward();
    };
}

template <bool Inverse>
[[gnu::always_inline]] inline auto aces_chroma_compressed(const Aces_rendering parameters, const float2 jm, const float toned, const float2 scale) -> float {
    const auto compressed = [&]() __attribute__((always_inline)) -> float {
        const float relative = toned / parameters.limit_j;
        const float remaining = metal::max(0.0F, 1.0F - relative);
        const float limit = metal::fast::powr(relative, 1.0F / parameters.gamma) * scale.x / scale.y;
        const float ratio = metal::fast::powr(toned / jm.x, 1.0F / parameters.gamma);
        const auto expanded = aces_toe<Inverse>(limit - 0.001F, remaining * parameters.saturation, metal::fast::sqrt(relative * relative + parameters.saturation_threshold));
        const auto pressed = aces_toe<Inverse>(limit, relative * parameters.compression, remaining);
        return Inverse ? (limit - expanded(limit - pressed(jm.y / scale.y))) * scale.y / ratio : pressed(limit - expanded(limit - jm.y * ratio / scale.y)) * scale.y;
    };
    return jm.y == 0.0F ? 0.0F : compressed();
}

inline auto aces_intersected(const float2 j, const float2 m, const float focus, const float limit) -> float2 {
    const float2 a = m / focus;
    const bool2 below = j < focus;
    const float2 b = metal::select(-(1.0F + m + limit * a), 1.0F - m, below);
    const float2 c = metal::select(limit * m + j, -j, below);
    const float2 root = metal::sqrt(metal::max(metal::fma(b, b, -4.0F * a * c), 0.0F));
    return -2.0F * c / (b + metal::select(-root, root, below));
}

[[gnu::always_inline]] inline auto aces_projected(const Aces_rendering parameters, const float2 jm, const float approximated, const float2 cusp) -> float3 {
    const float limit = parameters.limit_j;
    const float focus = metal::mix(cusp.x, parameters.mid_j, metal::min(1.0F, 1.3F - cusp.x / limit));
    const float spread = metal::max(0.0F, metal::log10((limit - metal::mix(cusp.x, limit, aces_focus_gain_blend)) / metal::max(0.0001F, limit - approximated)));
    const float gain = limit * parameters.focus_distance * (spread * spread + 1.0F);
    const float2 axis = aces_intersected(float2(jm.x, cusp.x), float2(jm.y, cusp.y) / gain, focus, limit);
    return float3(axis.x, metal::select(limit - axis.x, axis.x, axis.x < focus) * (axis.x - focus) / (focus * gain), axis.y);
}

inline auto aces_crossed(const float2 line, const float inverse_gamma, const float3 hull) -> float {
    return hull.z > 0.0F ? hull.z * metal::fast::powr(metal::max(line.x / hull.z, 0.0F), inverse_gamma) * hull.y / (hull.x - line.y * hull.y) : 0.0F;
}

[[gnu::always_inline]] inline auto aces_boundary(const Aces_rendering parameters, const float3 cusp, const float3 projection) -> float {
    const float lower = aces_crossed(projection.xy, parameters.lower_hull_gamma_inverse, float3(cusp.xy, projection.z));
    const float upper = aces_crossed(float2(parameters.limit_j - projection.x, -projection.y), cusp.z, float3(parameters.limit_j - cusp.x, cusp.y, parameters.limit_j - projection.z));
    const float smoothing = aces_smooth_cusps * cusp.y;
    const float overlap = smoothing > 0.0F ? metal::max(1.0F - metal::abs(lower - upper) / smoothing, 0.0F) : 0.0F;
    return metal::min(lower, upper) - overlap * overlap * overlap * smoothing / 6.0F;
}

template <bool Inverse>
inline auto aces_remapped(const float m, const float gamut, const float reach) -> float {
    const float proportion = metal::max(gamut / reach, aces_compression_threshold);
    const float threshold = proportion * gamut;
    const auto bent = [&] {
        const float scale = proportion == aces_compression_threshold ? (reach - threshold) * ((gamut - threshold) / (reach - gamut)) : gamut * (1.0F - proportion) * (1.0F + proportion);
        const float offset = m - threshold;
        const float lower = metal::min(offset, scale);
        const float upper = metal::max(offset, scale);
        return threshold + (Inverse ? offset < scale ? offset / ((scale - offset) / scale) : scale : lower / (1.0F + lower / upper));
    };
    return m <= threshold || proportion >= 1.0F ? m : bent();
}

template <bool Inverse>
[[gnu::always_inline]] inline auto aces_mapped(const Aces_rendering parameters, const float2 jm, const float approximated, const float4 hull) -> float2 {
    const float3 projection = aces_projected(parameters, jm, approximated, hull.xy);
    const float boundary = aces_boundary(parameters, hull.xyz, projection);
    const auto mapped = [&] {
        const float m = jm.y <= aces_compression_threshold * boundary
                            ? jm.y
                            : aces_remapped<Inverse>(jm.y, boundary, aces_crossed(projection.xy, 1.0F / parameters.gamma, float3(parameters.limit_j, hull.w, parameters.limit_j)));
        return float2(metal::fma(m, projection.y, projection.x), m);
    };
    return boundary > 0.0F ? mapped() : float2(jm.x, 0.0F);
}

template <bool Inverse>
[[gnu::always_inline]] inline auto aces_gamut_compressed(const Aces_rendering parameters, const Step_texels tables, const float hue, const float2 jm, const float reach) -> float2 {
    const auto compressed = [&] {
        const float4 hull = float4(aces_table_sample(tables, aces_knotted<0U>(parameters, hue), 1U).xyz, reach);
        const float2 mapped = aces_mapped<Inverse>(parameters, jm, jm.x, hull);
        return Inverse && jm.x > metal::mix(hull.x, parameters.limit_j, aces_focus_gain_blend) ? aces_mapped<Inverse>(parameters, jm, mapped.x, hull) : mapped;
    };
    return jm.x <= 0.0F || jm.y <= 0.0F || jm.x > parameters.limit_j ? float2(metal::max(jm.x, 0.0F), 0.0F) : compressed();
}

template <bool Inverse>
[[gnu::always_inline, gnu::flatten]] inline auto aces_output(const Aces_rendering parameters, const Step_texels tables, const float3 color) -> float3 {
    const float3 jmh = Inverse ? aces_jmh(parameters, parameters.limit_to_cone, color) : aces_jmh(parameters, parameters.reach_to_cone, metal::clamp(color, 0.0F, parameters.forward_limit));
    const float2 direction = aces_direction(jmh.z);
    const auto chromatic = [&] {
        const float reach = aces_table_sample(tables, jmh.z, 0U).x;
        const float2 scale(reach, aces_chroma_scale(direction, parameters.chroma_scale));
        const auto gamut = [&](const float2 jm) { return aces_gamut_compressed<Inverse>(parameters, tables, jmh.z, jm, reach); };
        const float2 jm = Inverse ? gamut(jmh.xy) : jmh.xy;
        const float toned = aces_toned<Inverse>(parameters, jm.x);
        const float chroma = aces_chroma_compressed<Inverse>(parameters, float2(Inverse ? toned : jm.x, jm.y), Inverse ? jm.x : toned, scale);
        return Inverse ? float2(toned, chroma) : gamut(float2(toned, chroma));
    };
    const float3 aab = aces_aab(parameters, jmh.y > 0.0F ? chromatic() : float2(aces_toned<Inverse>(parameters, jmh.x), 0.0F), direction);
    return Inverse ? aces_rgb_from_aab(parameters, parameters.reach_from_cone, aab) : metal::clamp(aces_rgb_from_aab(parameters, parameters.limit_from_cone, aab), 0.0F, parameters.ceiling);
}

[[gnu::always_inline]] inline auto aces_applied(const float3 color, const Aces_parameters parameters, const Step_payload payload) -> float3 {
    const Step_texels tables = payload.texels(parameters.tables);
    return parameters.inverted != 0U ? aces_output<true>(parameters.rendering, tables, color) : aces_output<false>(parameters.rendering, tables, color);
}

template <typename Margin>
[[gnu::always_inline]] inline auto aces_root(const Margin margin, const float2 span, const float accuracy) -> float {
    const auto bracketed = [&] {
        const float2 root_interval = fold(
            Steps<uint(FLT_MANT_DIG) + 1U>(),
            span,
            [&](const uint, const float2 bounds) {
                const float middle = 0.5F * (bounds.x + bounds.y);
                const float residual = margin(middle);
                return residual > 0.0F ? float2(middle, bounds.y) : residual < 0.0F ? float2(bounds.x, middle) : float2(middle);
            },
            [&](const float2 bounds) { return bounds.y - bounds.x > metal::max(accuracy, FLT_EPSILON * bounds.y); });
        return 0.5F * (root_interval.x + root_interval.y);
    };
    return margin(span.y) >= 0.0F ? span.y : margin(span.x) <= 0.0F ? span.x : bracketed();
}

[[gnu::always_inline]] inline auto aces_reach_limit(const Aces_rendering parameters, const float hue) -> float {
    const float achromatic = metal::fast::powr(parameters.limit_j / aces_reference_luminance, 1.0F / parameters.gamma);
    const float2 direction = aces_direction(hue);
    const auto least = [&](const float m) {
        const float3 rgb = aces_rgb_from_aab(parameters, parameters.reach_from_cone, float3(achromatic, m * direction));
        return metal::min3(rgb.r, rgb.g, rgb.b);
    };
    return aces_root(least, float2(0.0F, 1300.0F), 1e-2F);
}

[[gnu::always_inline]] inline auto aces_hull_gamma_inverse(const Aces_rendering parameters, const float2 cusp, const float2 direction) -> float {
    const auto projected = [&](const float test) {
        const float j = metal::mix(cusp.x, parameters.limit_j, test);
        return aces_projected(parameters, float2(j, cusp.y), j, cusp);
    };
    const metal::array<float3, 5> projections{{projected(0.01F), projected(0.1F), projected(0.5F), projected(0.8F), projected(0.99F)}};
    const auto shortfall = [&](const float candidate) {
        const float inverse = 1.0F / candidate;
        const auto peak = [&](const uint index, const float held) {
            const float3 projection = projections[index];
            const float m = aces_boundary(parameters, float3(cusp, inverse), projection);
            const float3 rgb = aces_rgb_from_aab(parameters, parameters.limit_from_cone, aces_aab(parameters, float2(metal::fma(projection.y, m, projection.x), m), direction));
            return metal::min(held, metal::max3(rgb.r, rgb.g, rgb.b));
        };
        const float lowest = fold(Steps<5U>(), float(INFINITY), peak, [&](const float held) { return held >= parameters.ceiling; });
        return 1.0F - lowest / parameters.ceiling;
    };
    const float2 range = float2(aces_hull_gamma_accuracy, aces_hull_gamma_step * metal::ceil(5.0F / aces_hull_gamma_step));
    return 1.0F / aces_root(shortfall, range, aces_hull_gamma_accuracy);
}

[[gnu::always_inline]] inline auto aces_cusp_at(const Aces_rendering parameters, const float hue) -> float3 {
    const auto corner = [&](const uint index) { return float3((uint3(0b1100011U, 0b0001110U, 0b0111000U) >> index) & 1U) * parameters.ceiling; };
    const auto placed = [&](const float3 rgb) { return aces_jmh(parameters, parameters.limit_to_cone, rgb); };
    const float red = placed(corner(0U)).z;
    const uint above = partition_point(1U, 6U, [&](const uint index) {
        const float at = placed(corner(index)).z;
        return uint(red <= at) + uint(at <= hue) + uint(hue < red) > 1U;
    });
    const float3 low = corner(above - 1U);
    const float3 high = corner(above);
    const auto remaining = [&](const float share) {
        const float turn = hue - placed(metal::mix(low, high, share)).z;
        return turn - aces_hue_turn * metal::rint(turn / aces_hue_turn);
    };
    const float share = aces_root(remaining, float2(0.0F, 1.0F), 1e-7F);
    const float2 cusp = placed(metal::mix(low, high, share)).xy * float2(1.0F, 1.0F + 0.27F * aces_smooth_cusps);
    return float3(cusp, aces_hull_gamma_inverse(parameters, cusp, aces_direction(hue)));
}

[[gnu::always_inline]] inline auto aces_table_entry(const Aces_rendering parameters, const uint2 position, const uint width) -> float4 {
    const uint intervals = metal::max(width - 1U, 1U);
    const float nominal = float(position.x % intervals) * (aces_hue_turn / float(intervals));
    return position.y == 0U ? float4(aces_reach_limit(parameters, nominal), 0.0F, 0.0F, 0.0F) : float4(aces_cusp_at(parameters, aces_knotted<1U>(parameters, nominal)), 0.0F);
}
#endif
