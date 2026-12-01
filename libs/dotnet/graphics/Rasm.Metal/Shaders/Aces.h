#pragma once

#include <ShaderTypes.h>

// --- [CONSTANTS] -----------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant uint aces_hues = 360u;
constexpr constant float aces_reference_luminance = 100.0f;
constexpr constant float aces_background = 20.0f;
constexpr constant float aces_surround_c = 0.59f;
constexpr constant float aces_surround_nc = 0.9f;
constexpr constant float aces_cone_exponent = 0.42f;
constexpr constant float aces_cone_offset = 0.2713f * aces_reference_luminance;
constexpr constant float aces_cone_scale = 4.0f * aces_reference_luminance;
constexpr constant float aces_scene_gray = 0.18f;
constexpr constant float aces_tonescale_contrast = 1.15f;
constexpr constant float aces_tonescale_flare = 0.04f;
constexpr constant float aces_gray_luminance = 10.013f;
constexpr constant float aces_gray_shift = 0.14f;
constexpr constant float aces_roof_low = 128.0f;
constexpr constant float aces_roof_high = 896.0f;
constexpr constant float aces_st2084_peak = 10000.0f;
constexpr constant float aces_chroma_compress = 2.4f;
constexpr constant float aces_chroma_compress_factor = 3.3f;
constexpr constant float aces_chroma_expand = 1.3f;
constexpr constant float aces_chroma_expand_factor = 0.69f;
constexpr constant float aces_chroma_expand_threshold = 0.5f;
constexpr constant float aces_smooth_cusps = 0.12f;
constexpr constant float aces_smooth_m = 0.27f;
constexpr constant float aces_cusp_mid_blend = 1.3f;
constexpr constant float aces_focus_gain_blend = 0.3f;
constexpr constant float aces_focus_distance = 1.35f;
constexpr constant float aces_focus_scaling = 1.75f;
constexpr constant float aces_compression_threshold = 0.75f;
constexpr constant float aces_reach_maximum = 1300.0f;
constexpr constant float aces_hull_gamma_maximum = 5.0f;
constexpr constant float aces_hull_gamma_step = 0.4f;
constexpr constant float aces_hull_gamma_accuracy = 1e-5f;
constexpr constant float3 aces_corners[6] = {
    float3(1.0f, 0.0f, 0.0f), float3(1.0f, 1.0f, 0.0f), float3(0.0f, 1.0f, 0.0f), float3(0.0f, 1.0f, 1.0f), float3(0.0f, 0.0f, 1.0f), float3(1.0f, 0.0f, 1.0f)};
constexpr constant float aces_hull_tests[5] = {0.01f, 0.1f, 0.5f, 0.8f, 0.99f};
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct AcesTables {
    packed_float4x4 ReachToCone;
    packed_float4x4 ReachFromCone;
    packed_float4x4 LimitToCone;
    packed_float4x4 LimitFromCone;
    float Peak;
} AcesTables;

typedef struct AcesParameters {
    uint32_t Inverted;
    AcesTables Rendering;
    TableTexture Tables;
} AcesParameters;

#ifdef __METAL_VERSION__
struct AcesModel {
    float Adaptation;
    float White;
    float Gamma;
    metal::float3x3 AabFromCone;
    metal::float3x3 ConeFromAab;
};

struct AcesOdtParameters {
    AcesModel Model;
    metal::float3x3 ReachToCone;
    metal::float3x3 ReachFromCone;
    metal::float3x3 LimitToCone;
    metal::float3x3 LimitFromCone;
    float Ceiling;
    float ForwardLimit;
    float InverseLimit;
    float S2;
    float M2;
    float LimitJ;
    float MidJ;
    float Saturation;
    float SaturationThreshold;
    float Compression;
    float ChromaScale;
    float FocusDistance;
    float LowerHullGammaInverse;
};
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto matrix_inverse(const metal::float3x3 matrix) -> metal::float3x3 {
    const float3 x = metal::cross(matrix[1], matrix[2]);
    const float3 y = metal::cross(matrix[2], matrix[0]);
    const float3 z = metal::cross(matrix[0], matrix[1]);
    return metal::transpose(metal::float3x3(x, y, z)) * (1.0f / metal::dot(matrix[0], x));
}

inline auto linear_part(const packed_float4x4 matrix) -> metal::float3x3 {
    const metal::float4x4 full = transform(matrix);
    return metal::float3x3(full[0].xyz, full[1].xyz, full[2].xyz);
}

template <typename T>
inline auto aces_compressed(const T value) -> T {
    const T response = metal::powr(metal::abs(value), aces_cone_exponent);
    return metal::copysign(response / (aces_cone_offset + response), value);
}

template <typename T>
inline auto aces_uncompressed(const T value) -> T {
    const T limited = metal::min(metal::abs(value), 0.99f);
    return metal::copysign(metal::powr(aces_cone_offset * limited / (1.0f - limited), 1.0f / aces_cone_exponent), value);
}

inline auto aces_model() -> AcesModel {
    const float field = 5.0f * aces_reference_luminance;
    const float k4 = metal::powr(1.0f / (field + 1.0f), 4.0f);
    const float adaptation = 0.2f * k4 * field + 0.1f * (1.0f - k4) * (1.0f - k4) * metal::powr(field, 1.0f / 3.0f);
    const float white = aces_compressed(adaptation);
    const float a = 1.0f / ((2.0f + 1.0f + 1.0f / 20.0f) * white);
    const float c = aces_cone_scale * 43.0f * aces_surround_nc;
    const metal::float3x3 aab = metal::float3x3(float3(2.0f * a, c, c / 9.0f), float3(a, -12.0f / 11.0f * c, c / 9.0f), float3(a / 20.0f, c / 11.0f, -2.0f / 9.0f * c));
    return AcesModel{adaptation, white, aces_surround_c * (1.48f + metal::sqrt(aces_background / aces_reference_luminance)), aab, matrix_inverse(aab)};
}

inline auto aces_aab_from_rgb(const thread AcesModel& model, const metal::float3x3 to_cone, const float3 rgb) -> float3 { return model.AabFromCone * aces_compressed(to_cone * rgb); }

inline auto aces_rgb_from_aab(const thread AcesModel& model, const metal::float3x3 from_cone, const float3 aab) -> float3 { return from_cone * aces_uncompressed(model.ConeFromAab * aab); }

inline auto aces_jmh(const thread AcesModel& model, const float3 aab) -> float3 {
    const float hue = metal::atan2(aab.z, aab.y) * (180.0f / M_PI_F);
    return aab.x <= 0.0f ? float3(0.0f) : float3(aces_reference_luminance * metal::powr(aab.x, model.Gamma), metal::sqrt(aab.y * aab.y + aab.z * aab.z), hue < 0.0f ? hue + float(aces_hues) : hue);
}

inline auto aces_aab(const thread AcesModel& model, const float3 jmh) -> float3 {
    const float turn = jmh.z / 180.0f;
    return float3(metal::pow(jmh.x / aces_reference_luminance, 1.0f / model.Gamma), jmh.y * metal::cospi(turn), jmh.y * metal::sinpi(turn));
}

inline auto aces_lightness(const thread AcesModel& model, const float luminance) -> float {
    return metal::copysign(aces_reference_luminance * metal::powr(aces_compressed(metal::abs(luminance) * model.Adaptation / aces_reference_luminance) / model.White, model.Gamma), luminance);
}

inline auto aces_luminance(const thread AcesModel& model, const float lightness) -> float {
    return aces_uncompressed(model.White * metal::powr(metal::abs(lightness) / aces_reference_luminance, 1.0f / model.Gamma)) * aces_reference_luminance / model.Adaptation;
}

inline auto aces_odt_parameters(const device AcesTables& rendering) -> AcesOdtParameters {
    const AcesModel model = aces_model();
    const float peak = rendering.Peak;
    const float ceiling = peak / aces_reference_luminance;
    const float hit = metal::mix(aces_roof_low, aces_roof_high, metal::log(ceiling) / metal::log(aces_st2084_peak / aces_reference_luminance));
    const float m1 = 0.5f * (ceiling + metal::sqrt(ceiling * (ceiling + 4.0f * aces_tonescale_flare)));
    const float gray = aces_gray_luminance / aces_reference_luminance * (1.0f + metal::log2(ceiling) * aces_gray_shift);
    const float lifted = metal::powr(0.5f * (gray + metal::sqrt(gray * (gray + 4.0f * aces_tonescale_flare))) / (m1 / metal::powr(hit / m1 / (hit / m1 + 1.0f), aces_tonescale_contrast)),
                                     1.0f / aces_tonescale_contrast);
    const float weight = aces_scene_gray / (-(m1 * lifted) / (lifted - 1.0f));
    const float u2 = metal::powr(hit / m1 / (hit / m1 + weight), aces_tonescale_contrast);
    const float log_peak = metal::log10(ceiling);
    return AcesOdtParameters{
        model,
        linear_part(rendering.ReachToCone) * model.Adaptation,
        linear_part(rendering.ReachFromCone) * (1.0f / model.Adaptation),
        linear_part(rendering.LimitToCone) * model.Adaptation,
        linear_part(rendering.LimitFromCone) * (1.0f / model.Adaptation),
        ceiling,
        8.0f * hit,
        ceiling / u2,
        weight * m1,
        m1 / u2,
        aces_lightness(model, peak),
        aces_lightness(model, gray * aces_reference_luminance),
        metal::max(0.2f, aces_chroma_expand - aces_chroma_expand * aces_chroma_expand_factor * log_peak),
        aces_chroma_expand_threshold / peak,
        aces_chroma_compress + aces_chroma_compress * aces_chroma_compress_factor * log_peak,
        metal::powr(0.03379f * peak, 0.30596f) - 0.45135f,
        aces_focus_distance + aces_focus_distance * aces_focus_scaling * log_peak,
        1.0f / (1.14f + 0.07f * log_peak),
    };
}

inline auto aces_toned(const thread AcesOdtParameters& parameters, const float lightness) -> float {
    const float linear = aces_luminance(parameters.Model, lightness) / aces_reference_luminance;
    const float response = parameters.M2 * metal::powr(metal::max(0.0f, linear) / (linear + parameters.S2), aces_tonescale_contrast);
    return aces_lightness(parameters.Model, metal::max(0.0f, response * response / (response + aces_tonescale_flare)) * aces_reference_luminance);
}

inline auto aces_untoned(const thread AcesOdtParameters& parameters, const float toned) -> float {
    const float z = metal::max(0.0f, metal::min(parameters.InverseLimit, aces_luminance(parameters.Model, toned) / aces_reference_luminance));
    return aces_lightness(parameters.Model,
                          parameters.S2 / (metal::powr(parameters.M2 / ((z + metal::sqrt(z * (4.0f * aces_tonescale_flare + z))) / 2.0f), 1.0f / aces_tonescale_contrast) - 1.0f)
                              * aces_reference_luminance);
}

inline auto aces_norm(const float hue) -> float {
    const float turn = hue / 180.0f;
    const float s = metal::sinpi(turn);
    const float c = metal::cospi(turn);
    return 11.34072f * c + 16.46899f * (2.0f * c * c - 1.0f) + 7.88380f * (4.0f * c * c * c - 3.0f * c) + 14.66441f * s - 6.37224f * 2.0f * c * s + 9.19364f * (3.0f * s - 4.0f * s * s * s)
           + 77.12896f;
}

inline auto aces_reach_m(const TableTexture tables, const float hue) -> float {
    const uint whole = uint(hue);
    return metal::mix(tables.read(uint2(whole + 1u, 1u)).x, tables.read(uint2(whole + 2u, 1u)).x, hue - float(whole));
}

inline auto aces_cusp(const TableTexture tables, const float hue) -> float3 {
    uint low = 0u;
    uint high = tables.get_width();
    while (low < high) {
        const uint middle = (low + high) / 2u;
        if (tables.read(uint2(middle, 0u)).x < hue) {
            low = middle + 1u;
        } else {
            high = middle;
        }
    }
    const uint upper = metal::clamp(low, 1u, aces_hues + 1u);
    const float before = tables.read(uint2(upper - 1u, 0u)).x;
    return metal::mix(tables.read(uint2(upper - 1u, 2u)).xyz, tables.read(uint2(upper, 2u)).xyz, (hue - before) / (tables.read(uint2(upper, 0u)).x - before));
}

inline auto aces_toe(const float value, const float limit, const float shoulder, const float floor, const bool invert) -> float {
    const float k2 = metal::max(floor, 0.001f);
    const float k1 = metal::sqrt(shoulder * shoulder + k2 * k2);
    const float k3 = (limit + k1) / (limit + k2);
    const float b = k3 * value - k1;
    return value > limit ? value : invert ? (value * value + k1 * value) / (k3 * (value + k2)) : 0.5f * (b + metal::sqrt(b * b + 4.0f * k2 * k3 * value));
}

inline auto aces_chroma_compressed(const thread AcesOdtParameters& parameters, const TableTexture tables, const float3 jmh, const float toned, const bool invert) -> float {
    const float relative = toned / parameters.LimitJ;
    const float remaining = metal::max(0.0f, 1.0f - relative);
    const float norm = aces_norm(jmh.z) * parameters.ChromaScale;
    const float limit = metal::powr(relative, 1.0f / parameters.Model.Gamma) * aces_reach_m(tables, jmh.z) / norm;
    const float ratio = metal::powr(toned / jmh.x, 1.0f / parameters.Model.Gamma);
    const float expansion = remaining * parameters.Saturation;
    const float threshold = metal::sqrt(relative * relative + parameters.SaturationThreshold);
    const float compression = relative * parameters.Compression;
    return jmh.y == 0.0f ? 0.0f
           : invert      ? (limit - aces_toe(limit - aces_toe(jmh.y / norm, limit, compression, remaining, true), limit - 0.001f, expansion, threshold, true)) * norm / ratio
                         : aces_toe(limit - aces_toe(limit - jmh.y * ratio / norm, limit - 0.001f, expansion, threshold, false), limit, compression, remaining, false) * norm;
}

inline auto aces_intersected(const float j, const float m, const float focus, const float limit, const float gain) -> float {
    const float scaled = m / gain;
    const float a = scaled / focus;
    const bool below = j < focus;
    const float b = below ? 1.0f - scaled : -(1.0f + scaled + limit * a);
    const float c = below ? -j : limit * scaled + j;
    const float root = metal::sqrt(b * b - 4.0f * a * c);
    return -2.0f * c / (below ? b + root : b - root);
}

inline auto aces_projected(const thread AcesOdtParameters& parameters, const float j, const float m, const float approximated, const float3 cusp) -> float3 {
    const float focus = metal::mix(cusp.x, parameters.MidJ, metal::min(1.0f, aces_cusp_mid_blend - cusp.x / parameters.LimitJ));
    const float threshold = metal::mix(cusp.x, parameters.LimitJ, aces_focus_gain_blend);
    const float spread = metal::log10((parameters.LimitJ - threshold) / metal::max(0.0001f, parameters.LimitJ - approximated));
    const float gain = parameters.LimitJ * parameters.FocusDistance * (approximated > threshold ? spread * spread + 1.0f : 1.0f);
    const float source = aces_intersected(j, m, focus, parameters.LimitJ, gain);
    return float3(source, (source < focus ? source : parameters.LimitJ - source) * (source - focus) / (focus * gain), aces_intersected(cusp.x, cusp.y, focus, parameters.LimitJ, gain));
}

inline auto aces_crossed(const float axis, const float slope, const float inverse_gamma, const float j_maximum, const float m_maximum, const float reference) -> float {
    return reference * metal::pow(axis / reference, inverse_gamma) * m_maximum / (j_maximum - slope * m_maximum);
}

inline auto aces_boundary(const thread AcesOdtParameters& parameters, const float3 cusp, const float3 projection) -> float {
    const float lower = aces_crossed(projection.x, projection.y, parameters.LowerHullGammaInverse, cusp.x, cusp.y, projection.z);
    const float upper = aces_crossed(parameters.LimitJ - projection.x, -projection.y, cusp.z, parameters.LimitJ - cusp.x, cusp.y, parameters.LimitJ - projection.z);
    const float smoothing = aces_smooth_cusps * cusp.y;
    const float overlap = metal::max(smoothing - metal::abs(lower - upper), 0.0f) / smoothing;
    return metal::min(lower, upper) - overlap * overlap * overlap * smoothing / 6.0f;
}

inline auto aces_remapped(const float m, const float gamut, const float reach, const bool invert) -> float {
    const float proportion = metal::max(gamut / reach, aces_compression_threshold);
    const float threshold = proportion * gamut;
    const float scale = (reach - threshold) / ((reach - threshold) / (gamut - threshold) - 1.0f);
    const float distance = (m - threshold) / scale;
    return m <= threshold || proportion >= 1.0f ? m : threshold + (invert ? (distance >= 1.0f ? scale : scale * -(distance / (distance - 1.0f))) : scale * distance / (1.0f + distance));
}

inline auto aces_mapped(const thread AcesOdtParameters& parameters, const TableTexture tables, const float3 jmh, const float approximated, const float3 cusp, const bool invert) -> float3 {
    const float3 projection = aces_projected(parameters, jmh.x, jmh.y, approximated, cusp);
    const float boundary = aces_boundary(parameters, cusp, projection);
    const float m = aces_remapped(jmh.y, boundary, aces_crossed(projection.x, projection.y, 1.0f / parameters.Model.Gamma, parameters.LimitJ, aces_reach_m(tables, jmh.z), parameters.LimitJ), invert);
    return boundary <= 0.0f ? float3(jmh.x, 0.0f, jmh.z) : float3(projection.x + m * projection.y, m, jmh.z);
}

inline auto aces_gamut_compressed(const thread AcesOdtParameters& parameters, const TableTexture tables, const float3 jmh, const bool invert) -> float3 {
    if (jmh.x <= 0.0f) {
        return float3(0.0f, 0.0f, jmh.z);
    }
    if (jmh.y < 0.0f || jmh.x > parameters.LimitJ) {
        return float3(jmh.x, 0.0f, jmh.z);
    }
    const float3 cusp = aces_cusp(tables, jmh.z);
    const float approximated = invert && jmh.x > metal::mix(cusp.x, parameters.LimitJ, aces_focus_gain_blend) ? aces_mapped(parameters, tables, jmh, jmh.x, cusp, invert).x : jmh.x;
    return aces_mapped(parameters, tables, jmh, approximated, cusp, invert);
}

inline auto aces_output_forward(const thread AcesOdtParameters& parameters, const TableTexture tables, const float3 scene) -> float3 {
    const float3 jmh = aces_jmh(parameters.Model, aces_aab_from_rgb(parameters.Model, parameters.ReachToCone, metal::clamp(scene, 0.0f, parameters.ForwardLimit)));
    const float toned = aces_toned(parameters, jmh.x);
    const float3 compressed = aces_gamut_compressed(parameters, tables, float3(toned, aces_chroma_compressed(parameters, tables, jmh, toned, false), jmh.z), false);
    return metal::clamp(aces_rgb_from_aab(parameters.Model, parameters.LimitFromCone, aces_aab(parameters.Model, compressed)), 0.0f, parameters.Ceiling);
}

inline auto aces_output_inverse(const thread AcesOdtParameters& parameters, const TableTexture tables, const float3 display) -> float3 {
    const float3 toned = aces_gamut_compressed(parameters, tables, aces_jmh(parameters.Model, aces_aab_from_rgb(parameters.Model, parameters.LimitToCone, display)), true);
    const float lightness = aces_untoned(parameters, toned.x);
    return aces_rgb_from_aab(parameters.Model,
                             parameters.ReachFromCone,
                             aces_aab(parameters.Model, float3(lightness, aces_chroma_compressed(parameters, tables, float3(lightness, toned.y, toned.z), toned.x, true), toned.z)));
}

template <typename Margin>
inline auto brent_root(const Margin margin, const float lower, const float upper, const float accuracy) -> float {
    constexpr uint iterations = 100u;
    float a = lower;
    float b = upper;
    float c = upper;
    float fa = margin(lower);
    float fb = margin(upper);
    float fc = fb;
    float d = 0.0f;
    float e = 0.0f;
    float half_width = metal::numeric_limits<float>::quiet_NaN();
    for (uint iteration = 0u; iteration <= iterations; ++iteration) {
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
        const float tolerance = metal::numeric_limits<float>::epsilon() * metal::abs(b) + 0.5f * accuracy;
        const float previous = half_width;
        half_width = (c - b) / 2.0f;
        if (metal::abs(half_width) <= tolerance || metal::abs(fb) < accuracy || half_width == previous) {
            return b;
        }
        const float s = fb / fa;
        const float q = fa / fc;
        const float r = fb / fc;
        const float interpolated = a == c ? 2.0f * half_width * s : s * (2.0f * half_width * q * (q - r) - (b - a) * (r - 1.0f));
        const float denominator = (a == c ? 1.0f - s : (q - 1.0f) * (r - 1.0f) * (s - 1.0f)) * (interpolated > 0.0f ? -1.0f : 1.0f);
        const bool bracketed = metal::abs(e) >= tolerance && metal::abs(fa) > metal::abs(fb);
        const bool accepted = bracketed && 2.0f * metal::abs(interpolated) < metal::min(3.0f * half_width * denominator - metal::abs(tolerance * denominator), metal::abs(e * denominator));
        e = accepted ? d : half_width;
        d = accepted ? metal::abs(interpolated) / denominator : half_width;
        a = b;
        fa = fb;
        b += metal::abs(d) > tolerance ? d : half_width >= 0.0f ? tolerance : -tolerance;
        fb = margin(b);
    }
    return b;
}

template <typename Margin>
inline auto aces_root(const Margin margin, const float lower, const float upper, const float accuracy) -> float {
    return margin(upper) >= 0.0f ? upper : brent_root(margin, lower, upper, accuracy);
}

inline auto aces_reach_limit(const thread AcesOdtParameters& parameters, const float hue) -> float {
    const float achromatic = metal::powr(parameters.LimitJ / aces_reference_luminance, 1.0f / parameters.Model.Gamma);
    const float cosine = metal::cospi(hue / 180.0f);
    const float sine = metal::sinpi(hue / 180.0f);
    return aces_root(
        [&](const float m) {
            const float3 rgb = aces_rgb_from_aab(parameters.Model, parameters.ReachFromCone, float3(achromatic, m * cosine, m * sine));
            return metal::min3(rgb.r, rgb.g, rgb.b);
        },
        0.0f,
        aces_reach_maximum,
        1e-2f);
}

inline auto aces_reached_hue(const thread AcesOdtParameters& parameters, const float3 corner) -> float {
    const float achromatic = metal::powr(parameters.LimitJ / aces_reference_luminance, 1.0f / parameters.Model.Gamma);
    const float scale = aces_root([&](const float s) { return achromatic - aces_aab_from_rgb(parameters.Model, parameters.ReachToCone, s * corner).x; }, 0.0f, parameters.ForwardLimit, 1e-3f);
    return aces_jmh(parameters.Model, aces_aab_from_rgb(parameters.Model, parameters.ReachToCone, corner * scale)).z;
}

inline auto aces_bounded(const thread AcesOdtParameters& parameters, const float3 corner) -> float3 {
    return aces_jmh(parameters.Model, aces_aab_from_rgb(parameters.Model, parameters.LimitToCone, corner * parameters.Ceiling));
}

inline auto aces_nominal_hue(const thread AcesOdtParameters& parameters, const uint index) -> float {
    float found[12];
    for (uint corner = 0u; corner < 6u; ++corner) {
        found[2u * corner] = aces_reached_hue(parameters, aces_corners[corner]);
        found[2u * corner + 1u] = aces_bounded(parameters, aces_corners[corner]).z;
    }
    float sorted[12];
    uint length = 0u;
    for (uint at = 0u; at < 12u; ++at) {
        bool seen = false;
        for (uint kept = 0u; kept < at; ++kept) {
            seen = seen || found[kept] == found[at];
        }
        if (!seen) {
            uint place = length;
            while (place > 0u && sorted[place - 1u] > found[at]) {
                sorted[place] = sorted[place - 1u];
                --place;
            }
            sorted[place] = found[at];
            ++length;
        }
    }
    int counts[12];
    int last = -1;
    int floor = sorted[0] == 0.0f ? 0 : 1;
    for (uint at = 0u; at < length; ++at) {
        const int nearest = metal::min(metal::max(int(metal::round(sorted[at])), floor), int(aces_hues) - 1);
        if (nearest != last) {
            counts[at] = nearest;
            last = nearest;
        } else if (at >= 2u && counts[at - 2u] != counts[at - 1u] - 1) {
            counts[at - 1u] = counts[at - 1u] - 1;
            counts[at] = nearest;
            last = nearest;
        } else {
            counts[at] = metal::min(nearest + 1, int(aces_hues) - 1);
            last = nearest + 1;
        }
        floor = last;
    }
    uint span = 0u;
    while (span < length && counts[span] <= int(index)) {
        ++span;
    }
    const float start = span == 0u ? 0.0f : sorted[span - 1u];
    const float end = span == length ? float(aces_hues) : sorted[span];
    const int first = span == 0u ? 0 : counts[span - 1u];
    const int bound = span == length ? int(aces_hues) : counts[span];
    return start + float(int(index) - first) * ((end - start) / float(bound - first));
}

inline auto aces_hull_gamma_inverse(const thread AcesOdtParameters& parameters, const float2 cusp, const float hue) -> float {
    float3 projections[5];
    for (uint test = 0u; test < 5u; ++test) {
        const float j = metal::mix(cusp.x, parameters.LimitJ, aces_hull_tests[test]);
        projections[test] = aces_projected(parameters, j, cusp.y, j, float3(cusp, 0.0f));
    }
    const float gamma = aces_root(
        [&](const float candidate) {
            float worst = -metal::numeric_limits<float>::infinity();
            for (uint test = 0u; test < 5u; ++test) {
                const float m = aces_boundary(parameters, float3(cusp, 1.0f / candidate), projections[test]);
                const float3 rgb = aces_rgb_from_aab(parameters.Model, parameters.LimitFromCone, aces_aab(parameters.Model, float3(projections[test].x + projections[test].y * m, m, hue)));
                worst = metal::max(worst, 1.0f - metal::max3(rgb.r, rgb.g, rgb.b) / parameters.Ceiling);
            }
            return worst;
        },
        aces_hull_gamma_accuracy,
        aces_hull_gamma_step * metal::ceil(aces_hull_gamma_maximum / aces_hull_gamma_step),
        aces_hull_gamma_accuracy);
    return 1.0f / gamma;
}

inline auto aces_cusp_at(const thread AcesOdtParameters& parameters, const float hue) -> float3 {
    float3 corners[6];
    uint least = 0u;
    for (uint corner = 0u; corner < 6u; ++corner) {
        corners[corner] = aces_bounded(parameters, aces_corners[corner]);
        least = corners[corner].z < corners[least].z ? corner : least;
    }
    uint upper = 1u;
    for (uint cycled = 1u; cycled < 8u; ++cycled) {
        upper += corners[(cycled + 5u + least) % 6u].z + float(aces_hues) * float(int((cycled + 5u) / 6u) - 1) <= hue ? 1u : 0u;
    }
    const uint below = (upper - 1u + 5u + least) % 6u;
    const uint above = (upper + 5u + least) % 6u;
    const float below_hue = corners[below].z + float(aces_hues) * float(int((upper - 1u + 5u) / 6u) - 1);
    const float2 smoothed = float2(1.0f, 1.0f + aces_smooth_m * aces_smooth_cusps);
    const float3 low = aces_corners[below] * parameters.Ceiling;
    const float3 high = aces_corners[above] * parameters.Ceiling;
    const float t = below_hue == hue ? 0.0f
                                     : aces_root(
                                           [&](const float candidate) {
                                               const float turn = hue - aces_jmh(parameters.Model, aces_aab_from_rgb(parameters.Model, parameters.LimitToCone, metal::mix(low, high, candidate))).z;
                                               return turn - float(aces_hues) * metal::rint(turn / float(aces_hues));
                                           },
                                           0.0f,
                                           1.0f,
                                           1e-7f);
    const float2 cusp = aces_jmh(parameters.Model, aces_aab_from_rgb(parameters.Model, parameters.LimitToCone, metal::mix(low, high, t))).xy * smoothed;
    return float3(cusp, aces_hull_gamma_inverse(parameters, cusp, hue));
}

inline auto aces_table_entry(const thread AcesOdtParameters& parameters, const uint2 position) -> float4 {
    const uint nominal = (position.x + aces_hues - 1u) % aces_hues;
    const float turn = float(int((position.x + aces_hues - 1u) / aces_hues) - 1);
    return position.y == 0u   ? float4(aces_nominal_hue(parameters, nominal) + float(aces_hues) * turn, 0.0f, 0.0f, 0.0f)
           : position.y == 1u ? float4(aces_reach_limit(parameters, float(nominal)), 0.0f, 0.0f, 0.0f)
                              : float4(aces_cusp_at(parameters, aces_nominal_hue(parameters, nominal)), 0.0f);
}
#endif
