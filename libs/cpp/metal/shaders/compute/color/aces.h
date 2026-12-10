#pragma once

#include "metal/shaders/shared/shader_types.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant uint aces_hues = 360U;
constexpr constant float aces_reference_luminance = 100.0F;
constexpr constant float aces_cone_exponent = 0.42F;
constexpr constant float aces_cone_offset = 0.2713F * aces_reference_luminance;
constexpr constant float aces_tonescale_contrast = 1.15F;
constexpr constant float aces_tonescale_flare = 0.04F;
constexpr constant float aces_smooth_cusps = 0.12F;
constexpr constant float aces_smooth_m = 0.27F;
constexpr constant float aces_cusp_mid_blend = 1.3F;
constexpr constant float aces_focus_gain_blend = 0.3F;
constexpr constant float aces_compression_threshold = 0.75F;
constexpr constant float aces_reach_maximum = 1300.0F;
constexpr constant float aces_hull_gamma_maximum = 5.0F;
constexpr constant float aces_hull_gamma_step = 0.4F;
constexpr constant float aces_hull_gamma_accuracy = 1e-5F;
constexpr constant float3 aces_corners[6] = {
    float3(1.0F, 0.0F, 0.0F), float3(1.0F, 1.0F, 0.0F), float3(0.0F, 1.0F, 0.0F), float3(0.0F, 1.0F, 1.0F), float3(0.0F, 0.0F, 1.0F), float3(1.0F, 0.0F, 1.0F)};
constexpr constant float aces_hull_tests[5] = {0.01F, 0.1F, 0.5F, 0.8F, 0.99F};
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Aces_rendering {
    rasm_metal_packed_float3x3 aab_from_cone;
    rasm_metal_packed_float3x3 cone_from_aab;
    rasm_metal_packed_float3x3 reach_to_cone;
    rasm_metal_packed_float3x3 reach_from_cone;
    rasm_metal_packed_float3x3 limit_to_cone;
    rasm_metal_packed_float3x3 limit_from_cone;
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
    rasm_metal_table_texture tables;
    Aces_rendering rendering;
    uint32_t inverted;
} Aces_parameters;

static_assert(sizeof(Aces_rendering) == 380U, "Aces_rendering size must be 380 bytes");
static_assert(sizeof(Aces_parameters) == 392U, "Aces_parameters size must be 392 bytes");

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
template <typename T>
inline auto aces_compressed(const T value) -> T {
    const T response = metal::powr(metal::abs(value), aces_cone_exponent);
    return metal::copysign(response / (aces_cone_offset + response), value);
}

template <typename T>
inline auto aces_uncompressed(const T value) -> T {
    const T limited = metal::min(metal::abs(value), 0.99F);
    return metal::copysign(metal::powr(aces_cone_offset * limited / (1.0F - limited), 1.0F / aces_cone_exponent), value);
}

inline auto aces_aab_from_rgb(const Aces_rendering parameters, const metal::float3x3 to_cone, const float3 rgb) -> float3 { return matrix3(parameters.aab_from_cone) * aces_compressed(to_cone * rgb); }

inline auto aces_rgb_from_aab(const Aces_rendering parameters, const metal::float3x3 from_cone, const float3 aab) -> float3 {
    return from_cone * aces_uncompressed(matrix3(parameters.cone_from_aab) * aab);
}

inline auto aces_jmh(const Aces_rendering parameters, const float3 aab) -> float3 {
    if (aab.x <= 0.0F) {
        return float3(0.0F);
    }
    const float hue = metal::atan2(aab.z, aab.y) * (180.0F / M_PI_F);
    return float3(aces_reference_luminance * metal::powr(aab.x, parameters.gamma), metal::sqrt(metal::length_squared(aab.yz)), hue < 0.0F ? hue + float(aces_hues) : hue);
}

inline auto aces_aab(const Aces_rendering parameters, const float3 jmh) -> float3 {
    const float turn = jmh.z / 180.0F;
    return float3(metal::pow(jmh.x / aces_reference_luminance, 1.0F / parameters.gamma), jmh.y * metal::cospi(turn), jmh.y * metal::sinpi(turn));
}

inline auto aces_lightness(const Aces_rendering parameters, const float luminance) -> float {
    return metal::copysign(aces_reference_luminance * metal::powr(aces_compressed(metal::abs(luminance) * parameters.adaptation / aces_reference_luminance) / parameters.white, parameters.gamma),
                           luminance);
}

inline auto aces_luminance(const Aces_rendering parameters, const float lightness) -> float {
    return aces_uncompressed(parameters.white * metal::powr(metal::abs(lightness) / aces_reference_luminance, 1.0F / parameters.gamma)) * aces_reference_luminance / parameters.adaptation;
}

inline auto aces_toned(const Aces_rendering parameters, const float lightness) -> float {
    const float linear = aces_luminance(parameters, lightness) / aces_reference_luminance;
    const float response = parameters.m2 * metal::powr(metal::max(0.0F, linear) / (linear + parameters.s2), aces_tonescale_contrast);
    return aces_lightness(parameters, metal::max(0.0F, response * response / (response + aces_tonescale_flare)) * aces_reference_luminance);
}

inline auto aces_untoned(const Aces_rendering parameters, const float toned) -> float {
    const float z = metal::max(0.0F, metal::min(parameters.inverse_limit, aces_luminance(parameters, toned) / aces_reference_luminance));
    return aces_lightness(
        parameters, parameters.s2 / (metal::powr(parameters.m2 / ((z + metal::sqrt(z * (4.0F * aces_tonescale_flare + z))) / 2.0F), 1.0F / aces_tonescale_contrast) - 1.0F) * aces_reference_luminance);
}

inline auto aces_norm(const float hue) -> float {
    const float turn = hue / 180.0F;
    const float s = metal::sinpi(turn);
    const float c = metal::cospi(turn);
    return 11.34072F * c + 16.46899F * (2.0F * c * c - 1.0F) + 7.88380F * (4.0F * c * c * c - 3.0F * c) + 14.66441F * s - 6.37224F * 2.0F * c * s + 9.19364F * (3.0F * s - 4.0F * s * s * s)
           + 77.12896F;
}

inline auto aces_reach_m(const rasm_metal_table_texture tables, const float hue) -> float {
    const uint whole = uint(hue);
    return metal::mix(tables.read(uint2(whole + 1U, 1U)).x, tables.read(uint2(whole + 2U, 1U)).x, hue - float(whole));
}

inline auto aces_cusp(const rasm_metal_table_texture tables, const float hue) -> float3 {
    const uint upper = metal::clamp(partition_point(0U, tables.get_width(), [&](const uint entry) { return tables.read(uint2(entry, 0U)).x < hue; }), 1U, aces_hues + 1U);
    const float before = tables.read(uint2(upper - 1U, 0U)).x;
    return metal::mix(tables.read(uint2(upper - 1U, 2U)).xyz, tables.read(uint2(upper, 2U)).xyz, (hue - before) / (tables.read(uint2(upper, 0U)).x - before));
}

inline auto aces_toe(const float value, const float limit, const float shoulder, const float floor, const bool invert) -> float {
    if (value > limit) {
        return value;
    }
    const float k2 = metal::max(floor, 0.001F);
    const float k1 = metal::sqrt(shoulder * shoulder + k2 * k2);
    const float k3 = (limit + k1) / (limit + k2);
    const float b = k3 * value - k1;
    return invert ? (value * value + k1 * value) / (k3 * (value + k2)) : 0.5F * (b + metal::sqrt(b * b + 4.0F * k2 * k3 * value));
}

inline auto aces_chroma_compressed(const Aces_rendering parameters, const rasm_metal_table_texture tables, const float3 jmh, const float toned, const bool invert) -> float {
    if (jmh.y == 0.0F) {
        return 0.0F;
    }
    const float relative = toned / parameters.limit_j;
    const float remaining = metal::max(0.0F, 1.0F - relative);
    const float norm = aces_norm(jmh.z) * parameters.chroma_scale;
    const float limit = metal::powr(relative, 1.0F / parameters.gamma) * aces_reach_m(tables, jmh.z) / norm;
    const float ratio = metal::powr(toned / jmh.x, 1.0F / parameters.gamma);
    const float expansion = remaining * parameters.saturation;
    const float threshold = metal::sqrt(relative * relative + parameters.saturation_threshold);
    const float compression = relative * parameters.compression;
    return invert ? (limit - aces_toe(limit - aces_toe(jmh.y / norm, limit, compression, remaining, true), limit - 0.001F, expansion, threshold, true)) * norm / ratio
                  : aces_toe(limit - aces_toe(limit - jmh.y * ratio / norm, limit - 0.001F, expansion, threshold, false), limit, compression, remaining, false) * norm;
}

inline auto aces_intersected(const float j, const float m, const float focus, const float limit, const float gain) -> float {
    const float scaled = m / gain;
    const float a = scaled / focus;
    const bool below = j < focus;
    const float b = below ? 1.0F - scaled : -(1.0F + scaled + limit * a);
    const float c = below ? -j : limit * scaled + j;
    const float root = metal::sqrt(b * b - 4.0F * a * c);
    return -2.0F * c / (below ? b + root : b - root);
}

inline auto aces_projected(const Aces_rendering parameters, const float j, const float m, const float approximated, const float3 cusp) -> float3 {
    const float focus = metal::mix(cusp.x, parameters.mid_j, metal::min(1.0F, aces_cusp_mid_blend - cusp.x / parameters.limit_j));
    const float threshold = metal::mix(cusp.x, parameters.limit_j, aces_focus_gain_blend);
    const float spread = metal::log10((parameters.limit_j - threshold) / metal::max(0.0001F, parameters.limit_j - approximated));
    const float gain = parameters.limit_j * parameters.focus_distance * (approximated > threshold ? spread * spread + 1.0F : 1.0F);
    const float source = aces_intersected(j, m, focus, parameters.limit_j, gain);
    return float3(source, (source < focus ? source : parameters.limit_j - source) * (source - focus) / (focus * gain), aces_intersected(cusp.x, cusp.y, focus, parameters.limit_j, gain));
}

inline auto aces_crossed(const float axis, const float slope, const float inverse_gamma, const float j_maximum, const float m_maximum, const float reference) -> float {
    return reference * metal::pow(axis / reference, inverse_gamma) * m_maximum / (j_maximum - slope * m_maximum);
}

inline auto aces_boundary(const Aces_rendering parameters, const float3 cusp, const float3 projection) -> float {
    const float lower = aces_crossed(projection.x, projection.y, parameters.lower_hull_gamma_inverse, cusp.x, cusp.y, projection.z);
    const float upper = aces_crossed(parameters.limit_j - projection.x, -projection.y, cusp.z, parameters.limit_j - cusp.x, cusp.y, parameters.limit_j - projection.z);
    const float smoothing = aces_smooth_cusps * cusp.y;
    const float overlap = metal::max(smoothing - metal::abs(lower - upper), 0.0F) / smoothing;
    return metal::min(lower, upper) - overlap * overlap * overlap * smoothing / 6.0F;
}

inline auto aces_remapped(const float m, const float gamut, const float reach, const bool invert) -> float {
    const float proportion = metal::max(gamut / reach, aces_compression_threshold);
    const float threshold = proportion * gamut;
    if (m <= threshold || proportion >= 1.0F) {
        return m;
    }
    const float scale = (reach - threshold) / ((reach - threshold) / (gamut - threshold) - 1.0F);
    const float distance = (m - threshold) / scale;
    return threshold + (invert ? (distance >= 1.0F ? scale : scale * -(distance / (distance - 1.0F))) : scale * distance / (1.0F + distance));
}

inline auto aces_mapped(const Aces_rendering parameters, const rasm_metal_table_texture tables, const float3 jmh, const float approximated, const float3 cusp, const bool invert) -> float3 {
    const float3 projection = aces_projected(parameters, jmh.x, jmh.y, approximated, cusp);
    const float boundary = aces_boundary(parameters, cusp, projection);
    if (boundary <= 0.0F) {
        return float3(jmh.x, 0.0F, jmh.z);
    }
    const float m =
        jmh.y <= aces_compression_threshold * boundary
            ? jmh.y
            : aces_remapped(jmh.y, boundary, aces_crossed(projection.x, projection.y, 1.0F / parameters.gamma, parameters.limit_j, aces_reach_m(tables, jmh.z), parameters.limit_j), invert);
    return float3(projection.x + m * projection.y, m, jmh.z);
}

inline auto aces_gamut_compressed(const Aces_rendering parameters, const rasm_metal_table_texture tables, const float3 jmh, const bool invert) -> float3 {
    if (jmh.x <= 0.0F) {
        return float3(0.0F, 0.0F, jmh.z);
    }
    if (jmh.y < 0.0F || jmh.x > parameters.limit_j) {
        return float3(jmh.x, 0.0F, jmh.z);
    }
    const float3 cusp = aces_cusp(tables, jmh.z);
    const float approximated = invert && jmh.x > metal::mix(cusp.x, parameters.limit_j, aces_focus_gain_blend) ? aces_mapped(parameters, tables, jmh, jmh.x, cusp, invert).x : jmh.x;
    return aces_mapped(parameters, tables, jmh, approximated, cusp, invert);
}

inline auto aces_output_forward(const Aces_rendering parameters, const rasm_metal_table_texture tables, const float3 scene) -> float3 {
    const float3 jmh = aces_jmh(parameters, aces_aab_from_rgb(parameters, matrix3(parameters.reach_to_cone), metal::clamp(scene, 0.0F, parameters.forward_limit)));
    const float toned = aces_toned(parameters, jmh.x);
    const float3 compressed = aces_gamut_compressed(parameters, tables, float3(toned, aces_chroma_compressed(parameters, tables, jmh, toned, false), jmh.z), false);
    return metal::clamp(aces_rgb_from_aab(parameters, matrix3(parameters.limit_from_cone), aces_aab(parameters, compressed)), 0.0F, parameters.ceiling);
}

inline auto aces_output_inverse(const Aces_rendering parameters, const rasm_metal_table_texture tables, const float3 display) -> float3 {
    const float3 toned = aces_gamut_compressed(parameters, tables, aces_jmh(parameters, aces_aab_from_rgb(parameters, matrix3(parameters.limit_to_cone), display)), true);
    const float lightness = aces_untoned(parameters, toned.x);
    return aces_rgb_from_aab(parameters,
                             matrix3(parameters.reach_from_cone),
                             aces_aab(parameters, float3(lightness, aces_chroma_compressed(parameters, tables, float3(lightness, toned.y, toned.z), toned.x, true), toned.z)));
}

template <typename Margin>
inline auto aces_root(const Margin margin, const float lower, const float upper, const float accuracy) -> float {
    constexpr uint iterations = 100U;
    float fb = margin(upper);
    if (fb >= 0.0F) {
        return upper;
    }
    float a = lower;
    float b = upper;
    float c = upper;
    float fa = margin(lower);
    float fc = fb;
    float d = 0.0F;
    float e = 0.0F;
    float half_width = metal::numeric_limits<float>::quiet_NaN();
    for (uint iteration = 0U; iteration <= iterations; ++iteration) {
        if (metal::sign(fb) == metal::sign(fc)) {
            c = a;
            fc = fa;
            d = b - a;
            e = d;
        }
        if (metal::abs(fc) < metal::abs(fb)) {
            a = b;
            b = c;
            c = a;
            fa = fb;
            fb = fc;
            fc = fa;
        }
        const float tolerance = metal::numeric_limits<float>::epsilon() * metal::abs(b) + 0.5F * accuracy;
        const float previous = half_width;
        half_width = (c - b) / 2.0F;
        if (metal::abs(half_width) <= tolerance || metal::abs(fb) < accuracy || half_width == previous) {
            return b;
        }
        const bool bracketed = metal::abs(e) >= tolerance && metal::abs(fa) > metal::abs(fb);
        float interpolated = 0.0F;
        float denominator = 0.0F;
        if (bracketed) {
            const float s = fb / fa;
            if (a == c) {
                interpolated = 2.0F * half_width * s;
                denominator = 1.0F - s;
            } else {
                const float q = fa / fc;
                const float r = fb / fc;
                interpolated = s * (2.0F * half_width * q * (q - r) - (b - a) * (r - 1.0F));
                denominator = (q - 1.0F) * (r - 1.0F) * (s - 1.0F);
            }
            denominator *= interpolated > 0.0F ? -1.0F : 1.0F;
        }
        const bool accepted = bracketed && 2.0F * metal::abs(interpolated) < metal::min(3.0F * half_width * denominator - metal::abs(tolerance * denominator), metal::abs(e * denominator));
        e = accepted ? d : half_width;
        d = accepted ? metal::abs(interpolated) / denominator : half_width;
        a = b;
        fa = fb;
        b += metal::abs(d) > tolerance ? d : half_width >= 0.0F ? tolerance : -tolerance;
        fb = margin(b);
    }
    return b;
}

inline auto aces_reach_limit(const Aces_rendering parameters, const float hue) -> float {
    const float achromatic = metal::powr(parameters.limit_j / aces_reference_luminance, 1.0F / parameters.gamma);
    const float cosine = metal::cospi(hue / 180.0F);
    const float sine = metal::sinpi(hue / 180.0F);
    return aces_root(
        [&](const float m) {
            const float3 rgb = aces_rgb_from_aab(parameters, matrix3(parameters.reach_from_cone), float3(achromatic, m * cosine, m * sine));
            return metal::min3(rgb.r, rgb.g, rgb.b);
        },
        0.0F,
        aces_reach_maximum,
        1e-2F);
}

inline auto aces_nominal_hue(const Aces_rendering parameters, const uint index) -> float {
    const uint length = parameters.nominal_length;
    const uint span = partition_point(0U, length, [&](const uint at) { return parameters.nominal_counts[at] <= int(index); });
    const float start = span == 0U ? 0.0F : parameters.nominal_hues[span - 1U];
    const float end = span == length ? float(aces_hues) : parameters.nominal_hues[span];
    const int first = span == 0U ? 0 : parameters.nominal_counts[span - 1U];
    const int bound = span == length ? int(aces_hues) : parameters.nominal_counts[span];
    return start + float(int(index) - first) * ((end - start) / float(bound - first));
}

inline auto aces_hull_gamma_inverse(const Aces_rendering parameters, const float2 cusp, const float hue) -> float {
    float3 projections[5];
    for (uint test = 0U; test < 5U; ++test) {
        const float j = metal::mix(cusp.x, parameters.limit_j, aces_hull_tests[test]);
        projections[test] = aces_projected(parameters, j, cusp.y, j, float3(cusp, 0.0F));
    }
    const float gamma = aces_root(
        [&](const float candidate) {
            float worst = -metal::numeric_limits<float>::infinity();
            for (uint test = 0U; test < 5U; ++test) {
                const float m = aces_boundary(parameters, float3(cusp, 1.0F / candidate), projections[test]);
                const float3 rgb = aces_rgb_from_aab(parameters, matrix3(parameters.limit_from_cone), aces_aab(parameters, float3(projections[test].x + projections[test].y * m, m, hue)));
                worst = metal::max(worst, 1.0F - metal::max3(rgb.r, rgb.g, rgb.b) / parameters.ceiling);
            }
            return worst;
        },
        aces_hull_gamma_accuracy,
        aces_hull_gamma_step * metal::ceil(aces_hull_gamma_maximum / aces_hull_gamma_step),
        aces_hull_gamma_accuracy);
    return 1.0F / gamma;
}

inline auto aces_cusp_at(const Aces_rendering parameters, const float hue) -> float3 {
    float3 corners[6];
    uint least = 0U;
    for (uint corner = 0U; corner < 6U; ++corner) {
        corners[corner] = aces_jmh(parameters, aces_aab_from_rgb(parameters, matrix3(parameters.limit_to_cone), aces_corners[corner] * parameters.ceiling));
        least = corners[corner].z < corners[least].z ? corner : least;
    }
    uint upper = 1U;
    for (uint cycled = 1U; cycled < 8U; ++cycled) {
        upper += corners[(cycled + 5U + least) % 6U].z + float(aces_hues) * float(int((cycled + 5U) / 6U) - 1) <= hue ? 1U : 0U;
    }
    const uint below = (upper - 1U + 5U + least) % 6U;
    const uint above = (upper + 5U + least) % 6U;
    const float below_hue = corners[below].z + float(aces_hues) * float(int((upper - 1U + 5U) / 6U) - 1);
    const float2 smoothed = float2(1.0F, 1.0F + aces_smooth_m * aces_smooth_cusps);
    const float3 low = aces_corners[below] * parameters.ceiling;
    const float3 high = aces_corners[above] * parameters.ceiling;
    const float t = below_hue == hue ? 0.0F
                                     : aces_root(
                                           [&](const float candidate) {
                                               const float turn = hue - aces_jmh(parameters, aces_aab_from_rgb(parameters, matrix3(parameters.limit_to_cone), metal::mix(low, high, candidate))).z;
                                               return turn - float(aces_hues) * metal::rint(turn / float(aces_hues));
                                           },
                                           0.0F,
                                           1.0F,
                                           1e-7F);
    const float2 cusp = aces_jmh(parameters, aces_aab_from_rgb(parameters, matrix3(parameters.limit_to_cone), metal::mix(low, high, t))).xy * smoothed;
    return float3(cusp, aces_hull_gamma_inverse(parameters, cusp, hue));
}

inline auto aces_table_entry(const Aces_rendering parameters, const uint2 position) -> float4 {
    const uint nominal = (position.x + aces_hues - 1U) % aces_hues;
    const float turn = float(int((position.x + aces_hues - 1U) / aces_hues) - 1);
    return position.y == 0U   ? float4(aces_nominal_hue(parameters, nominal) + float(aces_hues) * turn, 0.0F, 0.0F, 0.0F)
           : position.y == 1U ? float4(aces_reach_limit(parameters, float(nominal)), 0.0F, 0.0F, 0.0F)
                              : float4(aces_cusp_at(parameters, aces_nominal_hue(parameters, nominal)), 0.0F);
}
#endif
