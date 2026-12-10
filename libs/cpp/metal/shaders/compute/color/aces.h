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

inline auto aces_rgb_from_aab(const Aces_rendering parameters, const rasm_metal_packed_float3x3 from_cone, const float3 aab) -> float3 {
    return transform(from_cone) * aces_uncompressed(transform(parameters.cone_from_aab) * aab);
}

inline auto aces_jmh(const Aces_rendering parameters, const rasm_metal_packed_float3x3 to_cone, const float3 rgb) -> float3 {
    const float3 aab = transform(parameters.aab_from_cone) * aces_compressed(transform(to_cone) * rgb);
    const float hue = metal::atan2(aab.z, aab.y) * (180.0F / M_PI_F);
    const float3 jmh = float3(aces_reference_luminance * metal::powr(aab.x, parameters.gamma), metal::sqrt(metal::length_squared(aab.yz)), metal::select(hue, hue + float(aces_hues), hue < 0.0F));
    return metal::select(jmh, float3(0.0F), bool3(aab.x <= 0.0F));
}

inline auto aces_aab(const Aces_rendering parameters, const float2 jm, const float2 direction) -> float3 {
    return float3(metal::pow(jm.x / aces_reference_luminance, 1.0F / parameters.gamma), jm.y * direction);
}

inline auto aces_lightness(const Aces_rendering parameters, const float luminance) -> float {
    return metal::copysign(aces_reference_luminance * metal::powr(aces_compressed(metal::abs(luminance) * parameters.adaptation / aces_reference_luminance) / parameters.white, parameters.gamma),
                           luminance);
}

inline auto aces_luminance(const Aces_rendering parameters, const float lightness) -> float {
    return aces_uncompressed(parameters.white * metal::powr(metal::abs(lightness) / aces_reference_luminance, 1.0F / parameters.gamma)) * aces_reference_luminance / parameters.adaptation;
}

template <bool Inverse>
inline auto aces_toned(const Aces_rendering parameters, const float lightness) -> float {
    const float linear = aces_luminance(parameters, lightness) / aces_reference_luminance;
    const float z = metal::max(0.0F, metal::min(parameters.inverse_limit, linear));
    const float response = parameters.m2 * metal::powr(metal::max(0.0F, linear) / (linear + parameters.s2), aces_tonescale_contrast);
    return aces_lightness(parameters,
                          (Inverse ? parameters.s2 / (metal::powr(parameters.m2 / ((z + metal::sqrt(z * (4.0F * aces_tonescale_flare + z))) / 2.0F), 1.0F / aces_tonescale_contrast) - 1.0F)
                                   : metal::max(0.0F, response * response / (response + aces_tonescale_flare)))
                              * aces_reference_luminance);
}

inline auto aces_direction(const float hue) -> float2 {
    const float turn = hue / 180.0F;
    return float2(metal::cospi(turn), metal::sinpi(turn));
}

inline auto aces_slice(const Aces_rendering parameters, const rasm_metal_table_texture tables, const float hue) -> float4 {
    const uint whole = uint(hue);
    const auto [c, s] = aces_direction(hue);
    const float norm =
        11.34072F * c + 16.46899F * (2.0F * c * c - 1.0F) + 7.88380F * (4.0F * c * c * c - 3.0F * c) + 14.66441F * s - 6.37224F * 2.0F * c * s + 9.19364F * (3.0F * s - 4.0F * s * s * s) + 77.12896F;
    return float4(metal::mix(tables.read(uint2(whole + 1U, 1U)).x, tables.read(uint2(whole + 2U, 1U)).x, hue - float(whole)), norm * parameters.chroma_scale, c, s);
}

inline auto aces_cusp(const rasm_metal_table_texture tables, const float hue) -> float3 {
    const uint upper = partition_point(1U, aces_hues + 1U, [&](const uint entry) { return tables.read(uint2(entry, 0U)).x < hue; });
    const float before = tables.read(uint2(upper - 1U, 0U)).x;
    return metal::mix(tables.read(uint2(upper - 1U, 2U)).xyz, tables.read(uint2(upper, 2U)).xyz, (hue - before) / (tables.read(uint2(upper, 0U)).x - before));
}

template <bool Inverse>
inline auto aces_toe(const float limit, const float shoulder, const float floor) {
    const float k2 = metal::max(floor, 0.001F);
    const float k1 = metal::sqrt(shoulder * shoulder + k2 * k2);
    const float k3 = (limit + k1) / (limit + k2);
    return [=](const float value) -> float {
        const float b = k3 * value - k1;
        const float bent = Inverse ? (value * value + k1 * value) / (k3 * (value + k2)) : 0.5F * (b + metal::sqrt(b * b + 4.0F * k2 * k3 * value));
        return metal::select(bent, value, value > limit);
    };
}

template <bool Inverse>
inline auto aces_chroma_compressed(const Aces_rendering parameters, const float2 jm, const float toned, const float2 scale) -> float {
    const auto compressed = [=]() __attribute__((always_inline)) -> float {
        const float relative = toned / parameters.limit_j;
        const float remaining = metal::max(0.0F, 1.0F - relative);
        const float limit = metal::powr(relative, 1.0F / parameters.gamma) * scale.x / scale.y;
        const float ratio = metal::powr(toned / jm.x, 1.0F / parameters.gamma);
        const auto expanded = aces_toe<Inverse>(limit - 0.001F, remaining * parameters.saturation, metal::sqrt(relative * relative + parameters.saturation_threshold));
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
    const float2 root = metal::sqrt(b * b - 4.0F * a * c);
    return -2.0F * c / (b + metal::select(-root, root, below));
}

inline auto aces_projected(const Aces_rendering parameters, const float2 jm, const float approximated, const float2 cusp) -> float3 {
    const float limit = parameters.limit_j;
    const float focus = metal::mix(cusp.x, parameters.mid_j, metal::min(1.0F, aces_cusp_mid_blend - cusp.x / limit));
    const float spread = metal::max(0.0F, metal::log10((limit - metal::mix(cusp.x, limit, aces_focus_gain_blend)) / metal::max(0.0001F, limit - approximated)));
    const float gain = limit * parameters.focus_distance * (spread * spread + 1.0F);
    const float2 axis = aces_intersected(float2(jm.x, cusp.x), float2(jm.y, cusp.y) / gain, focus, limit);
    return float3(axis.x, metal::select(limit - axis.x, axis.x, axis.x < focus) * (axis.x - focus) / (focus * gain), axis.y);
}

inline auto aces_crossed(const float2 line, const float inverse_gamma, const float3 hull) -> float { return hull.z * metal::pow(line.x / hull.z, inverse_gamma) * hull.y / (hull.x - line.y * hull.y); }

inline auto aces_boundary(const Aces_rendering parameters, const float3 cusp, const float3 projection) -> float {
    const float lower = aces_crossed(projection.xy, parameters.lower_hull_gamma_inverse, float3(cusp.xy, projection.z));
    const float upper = aces_crossed(float2(parameters.limit_j - projection.x, -projection.y), cusp.z, float3(parameters.limit_j - cusp.x, cusp.y, parameters.limit_j - projection.z));
    const float smoothing = aces_smooth_cusps * cusp.y;
    const float overlap = metal::max(smoothing - metal::abs(lower - upper), 0.0F) / smoothing;
    return metal::min(lower, upper) - overlap * overlap * overlap * smoothing / 6.0F;
}

template <bool Inverse>
inline auto aces_remapped(const float m, const float gamut, const float reach) -> float {
    const float proportion = metal::max(gamut / reach, aces_compression_threshold);
    const float threshold = proportion * gamut;
    const float scale = (reach - threshold) / ((reach - threshold) / (gamut - threshold) - 1.0F);
    const float distance = (m - threshold) / scale;
    const float offset = Inverse ? scale * metal::select(distance / (1.0F - distance), 1.0F, distance >= 1.0F) : scale * distance / (1.0F + distance);
    return metal::select(threshold + offset, m, m <= threshold || proportion >= 1.0F);
}

template <bool Inverse>
[[gnu::always_inline]] inline auto aces_mapped(const Aces_rendering parameters, const float2 jm, const float approximated, const float4 hull) -> float2 {
    const float3 projection = aces_projected(parameters, jm, approximated, hull.xy);
    const float boundary = aces_boundary(parameters, hull.xyz, projection);
    const auto reach = [&] { return aces_crossed(projection.xy, 1.0F / parameters.gamma, float3(parameters.limit_j, hull.w, parameters.limit_j)); };
    const float m = jm.y <= aces_compression_threshold * boundary ? jm.y : aces_remapped<Inverse>(jm.y, boundary, reach());
    return metal::select(float2(projection.x + m * projection.y, m), float2(jm.x, 0.0F), bool2(boundary <= 0.0F));
}

template <bool Inverse>
inline auto aces_gamut_compressed(const Aces_rendering parameters, const rasm_metal_table_texture tables, const float3 jmh, const float reach) -> float2 {
    const auto compressed = [=]() __attribute__((always_inline)) -> float2 {
        const float4 hull = float4(aces_cusp(tables, jmh.z), reach);
        const float2 mapped = aces_mapped<Inverse>(parameters, jmh.xy, jmh.x, hull);
        return Inverse && jmh.x > metal::mix(hull.x, parameters.limit_j, aces_focus_gain_blend) ? aces_mapped<Inverse>(parameters, jmh.xy, mapped.x, hull) : mapped;
    };
    return jmh.x <= 0.0F || jmh.y < 0.0F || jmh.x > parameters.limit_j ? float2(metal::max(jmh.x, 0.0F), 0.0F) : compressed();
}

[[gnu::always_inline, gnu::flatten]] inline auto aces_output_forward(const Aces_rendering parameters, const rasm_metal_table_texture tables, const float3 scene) -> float3 {
    const float3 jmh = aces_jmh(parameters, parameters.reach_to_cone, metal::clamp(scene, 0.0F, parameters.forward_limit));
    const float4 slice = aces_slice(parameters, tables, jmh.z);
    const float toned = aces_toned<false>(parameters, jmh.x);
    const float2 compressed = aces_gamut_compressed<false>(parameters, tables, float3(toned, aces_chroma_compressed<false>(parameters, jmh.xy, toned, slice.xy), jmh.z), slice.x);
    return metal::clamp(aces_rgb_from_aab(parameters, parameters.limit_from_cone, aces_aab(parameters, compressed, slice.zw)), 0.0F, parameters.ceiling);
}

[[gnu::always_inline, gnu::flatten]] inline auto aces_output_inverse(const Aces_rendering parameters, const rasm_metal_table_texture tables, const float3 display) -> float3 {
    const float3 jmh = aces_jmh(parameters, parameters.limit_to_cone, display);
    const float4 slice = aces_slice(parameters, tables, jmh.z);
    const float2 toned = aces_gamut_compressed<true>(parameters, tables, jmh, slice.x);
    const float lightness = aces_toned<true>(parameters, toned.x);
    const float chroma = aces_chroma_compressed<true>(parameters, float2(lightness, toned.y), toned.x, slice.xy);
    return aces_rgb_from_aab(parameters, parameters.reach_from_cone, aces_aab(parameters, float2(lightness, chroma), slice.zw));
}

template <typename Margin>
inline auto aces_root(const Margin margin, const float2 span, const float accuracy) -> float {
    const auto narrowed = [=](const auto& self, const float3 points, const float3 margins, const float3 steps, const uint budget) -> float {
        const bool3 widened = bool3(metal::sign(margins.y) == metal::sign(margins.z));
        const float3 bracket = metal::select(points, points.xyx, widened);
        const float3 heights = metal::select(margins, margins.xyx, widened);
        const float2 taken = metal::select(steps.xy, float2(points.y - points.x), widened.xy);
        const bool3 swapped = bool3(metal::abs(heights.z) < metal::abs(heights.y));
        const float3 at = metal::select(bracket, bracket.yzy, swapped);
        const float3 held = metal::select(heights, heights.yzy, swapped);
        const float tolerance = FLT_EPSILON * metal::abs(at.y) + 0.5F * accuracy;
        const float middle = (at.z - at.y) / 2.0F;
        const bool converged = metal::abs(middle) <= tolerance || metal::abs(held.y) < accuracy || middle == steps.z;
        const float3 ratio = held.yxy / held.xzz;
        const float2 quadratic = float2(ratio.x * (2.0F * middle * ratio.y * (ratio.y - ratio.z) - (at.y - at.x) * (ratio.z - 1.0F)), (ratio.y - 1.0F) * (ratio.z - 1.0F) * (ratio.x - 1.0F));
        const float2 fraction = metal::select(quadratic, float2(2.0F * middle * ratio.x, 1.0F - ratio.x), bool2(at.x == at.z));
        const float denominator = metal::select(fraction.y, -fraction.y, fraction.x > 0.0F);
        const bool interpolated = metal::abs(taken.y) >= tolerance && metal::abs(held.x) > metal::abs(held.y)
                                  && 2.0F * metal::abs(fraction.x) < metal::min(3.0F * middle * denominator - metal::abs(tolerance * denominator), metal::abs(taken.y * denominator));
        const float2 step = metal::select(float2(middle), float2(metal::abs(fraction.x) / denominator, taken.x), bool2(interpolated));
        const float next = metal::select(at.y + metal::select(metal::copysign(tolerance, middle), step.x, metal::abs(step.x) > tolerance), at.y, converged);
        return converged || budget == 0U ? next : self(self, float3(at.y, next, at.z), float3(held.y, margin(next), held.z), float3(step, middle), budget - 1U);
    };
    const float last = margin(span.y);
    return last >= 0.0F ? span.y : narrowed(narrowed, span.xyy, float3(margin(span.x), last, last), float3(NAN), 100U);
}

inline auto aces_reach_limit(const Aces_rendering parameters, const float hue) -> float {
    const float achromatic = metal::powr(parameters.limit_j / aces_reference_luminance, 1.0F / parameters.gamma);
    const float2 direction = aces_direction(hue);
    const auto least = [=](const float m) {
        const float3 rgb = aces_rgb_from_aab(parameters, parameters.reach_from_cone, float3(achromatic, m * direction));
        return metal::min3(rgb.r, rgb.g, rgb.b);
    };
    return aces_root(least, float2(0.0F, aces_reach_maximum), 1e-2F);
}

inline auto aces_nominal_hue(const Aces_rendering parameters, const uint index) -> float {
    const uint length = parameters.nominal_length;
    const auto knot = [&](const uint at) { return at < length ? float2(parameters.nominal_hues[at], float(parameters.nominal_counts[at])) : float2(float(aces_hues) * float(at == length)); };
    const uint above = partition_point(0U, length, [&](const uint at) { return parameters.nominal_counts[at] <= int(index); });
    const float2 start = knot(above - 1U);
    const float2 extent = knot(above) - start;
    return start.x + (float(index) - start.y) * (extent.x / extent.y);
}

inline auto aces_hull_gamma_inverse(const Aces_rendering parameters, const float2 cusp, const float2 direction) -> float {
    const auto projected = [&](const float test) {
        const float j = metal::mix(cusp.x, parameters.limit_j, test);
        return aces_projected(parameters, float2(j, cusp.y), j, cusp);
    };
    const float3 p0 = projected(0.01F);
    const float3 p1 = projected(0.1F);
    const float3 p2 = projected(0.5F);
    const float3 p3 = projected(0.8F);
    const float3 p4 = projected(0.99F);
    const auto peak = [&](const float3 projection, const float inverse) {
        const float m = aces_boundary(parameters, float3(cusp, inverse), projection);
        const float3 rgb = aces_rgb_from_aab(parameters, parameters.limit_from_cone, aces_aab(parameters, float2(projection.x + projection.y * m, m), direction));
        return metal::max3(rgb.r, rgb.g, rgb.b);
    };
    const auto shortfall = [&](const float candidate) {
        const float inverse = 1.0F / candidate;
        const float lowest = metal::min3(metal::min3(peak(p0, inverse), peak(p1, inverse), peak(p2, inverse)), peak(p3, inverse), peak(p4, inverse));
        return 1.0F - lowest / parameters.ceiling;
    };
    const float2 range = float2(aces_hull_gamma_accuracy, aces_hull_gamma_step * metal::ceil(aces_hull_gamma_maximum / aces_hull_gamma_step));
    return 1.0F / aces_root(shortfall, range, aces_hull_gamma_accuracy);
}

inline auto aces_cusp_at(const Aces_rendering parameters, const float hue) -> float3 {
    const auto corner = [&](const uint index) { return float3((uint3(0b1100011U, 0b0001110U, 0b0111000U) >> index) & 1U) * parameters.ceiling; };
    const auto placed = [=](const float3 rgb) { return aces_jmh(parameters, parameters.limit_to_cone, rgb); };
    const float red = placed(corner(0U)).z;
    const uint above = partition_point(1U, 6U, [&](const uint index) {
        const float at = placed(corner(index)).z;
        return uint(red <= at) + uint(at <= hue) + uint(hue < red) > 1U;
    });
    const float3 low = corner(above - 1U);
    const float3 high = corner(above);
    const auto remaining = [=](const float share) {
        const float turn = hue - placed(metal::mix(low, high, share)).z;
        return turn - float(aces_hues) * metal::rint(turn / float(aces_hues));
    };
    const float share = aces_root(remaining, float2(0.0F, 1.0F), 1e-7F);
    const float2 cusp = placed(metal::mix(low, high, share)).xy * float2(1.0F, 1.0F + aces_smooth_m * aces_smooth_cusps);
    return float3(cusp, aces_hull_gamma_inverse(parameters, cusp, aces_direction(hue)));
}

inline auto aces_table_entry(const Aces_rendering parameters, const uint2 position) -> float4 {
    const uint shifted = position.x + aces_hues - 1U;
    const uint nominal = shifted % aces_hues;
    const float hue = aces_nominal_hue(parameters, nominal);
    return position.y == 0U   ? float4(hue + float(aces_hues) * (float(shifted / aces_hues) - 1.0F), 0.0F, 0.0F, 0.0F)
           : position.y == 1U ? float4(aces_reach_limit(parameters, float(nominal)), 0.0F, 0.0F, 0.0F)
                              : float4(aces_cusp_at(parameters, hue), 0.0F);
}
#endif
