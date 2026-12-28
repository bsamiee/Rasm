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

#ifdef __METAL_VERSION__
    template <bool Inverse>
    [[gnu::always_inline, gnu::flatten]] auto rendered(const Step_texels tables, const float3 color) const -> float3 {
        const float3 jmh = Inverse ? to_jmh(limit_to_cone, color) : to_jmh(reach_to_cone, metal::clamp(color, 0.0F, forward_limit));
        const float2 direction = hue_axis(jmh.z);
        const auto chromatic = [&] {
            const float reach = table_sample(tables, jmh.z, 0U).x;
            const float2 scale(reach, chroma_norm(direction, chroma_scale));
            const auto gamut = [&](const float2 jm) { return gamut_compressed<Inverse>(tables, jmh.z, jm, reach); };
            const float2 jm = Inverse ? gamut(jmh.xy) : jmh.xy;
            const float toned = tonescaled<Inverse>(jm.x);
            const float chroma = chroma_compressed<Inverse>(float2(Inverse ? toned : jm.x, jm.y), Inverse ? jm.x : toned, scale);
            return Inverse ? float2(toned, chroma) : gamut(float2(toned, chroma));
        };
        const float3 aab = to_aab(jmh.y > 0.0F ? chromatic() : float2(tonescaled<Inverse>(jmh.x), 0.0F), direction);
        return Inverse ? to_rgb(reach_from_cone, aab) : metal::clamp(to_rgb(limit_from_cone, aab), 0.0F, ceiling);
    }

    [[gnu::always_inline, gnu::flatten]] auto table_entry(const uint2 position, const uint width) const -> float4 {
        const uint intervals = metal::max(width - 1U, 1U);
        const float nominal = float(position.x % intervals) * (hue_turn / float(intervals));
        return position.y == 0U ? float4(reach_limit(nominal), 0.0F, 0.0F, 0.0F) : float4(cusp_at(knotted<1U>(nominal)), 0.0F);
    }

private:
    static constexpr constant float hue_turn = 360.0F;
    static constexpr constant float reference_luminance = 100.0F;
    static constexpr constant float cone_exponent = 0.42F;
    static constexpr constant float cone_offset = 0.2713F * reference_luminance;
    static constexpr constant float tonescale_contrast = 1.15F;
    static constexpr constant float tonescale_flare = 0.04F;
    static constexpr constant float smooth_cusps = 0.12F;
    static constexpr constant float focus_gain_blend = 0.3F;
    static constexpr constant float compression_threshold = 0.75F;
    static constexpr constant float hull_gamma_step = 0.4F;
    static constexpr constant float hull_gamma_accuracy = 1e-5F;

    template <typename T>
    static auto cone_response(const T value) -> T {
        const T response = metal::fast::powr(metal::abs(value), cone_exponent);
        return metal::copysign(response / (cone_offset + response), value);
    }

    template <typename T>
    static auto cone_light(const T value) -> T {
        const T limited = metal::min(metal::abs(value), 0.99F);
        return metal::copysign(metal::fast::powr(cone_offset * limited / (1.0F - limited), 1.0F / cone_exponent), value);
    }

    auto to_rgb(const metal_packed_float3x3 from_cone, const float3 aab) const -> float3 {
        return transform(from_cone) * cone_light(transform(cone_from_aab) * aab);
    }

    auto to_jmh(const metal_packed_float3x3 to_cone, const float3 rgb) const -> float3 {
        const float3 aab = transform(aab_from_cone) * cone_response(transform(to_cone) * rgb);
        const float hue = metal::any(aab.yz != 0.0F) ? metal::precise::atan2(aab.z, aab.y) * (hue_turn / (2.0F * M_PI_F)) : 0.0F;
        const float3 jmh = float3(reference_luminance * metal::fast::powr(metal::max(aab.x, 0.0F), gamma), metal::fast::length(aab.yz), hue < 0.0F ? hue + hue_turn : hue);
        return metal::select(jmh, float3(0.0F), bool3(aab.x <= 0.0F));
    }

    auto to_aab(const float2 jm, const float2 direction) const -> float3 {
        return float3(metal::fast::powr(jm.x / reference_luminance, 1.0F / gamma), jm.y * direction);
    }

    template <bool Inverse>
    auto tonescaled(const float lightness) const -> float {
        const float response = white * metal::fast::powr(metal::abs(lightness) / reference_luminance, 1.0F / gamma);
        const float linear = cone_light(response) / adaptation;
        const auto expanded = [&] {
            const float z = metal::clamp(linear, 0.0F, inverse_limit);
            const float level = (z + metal::fast::sqrt(z * (4.0F * tonescale_flare + z))) * 0.5F;
            return level > 0.0F ? s2 / (metal::fast::powr(m2 / level, 1.0F / tonescale_contrast) - 1.0F) : 0.0F;
        };
        const auto compressed = [&] {
            const float level = m2 * metal::fast::powr(linear / (linear + s2), tonescale_contrast);
            return level * level / (level + tonescale_flare);
        };
        const float toned = Inverse ? expanded() : compressed();
        const float adapted = cone_response(toned * adaptation) / white;
        return reference_luminance * metal::fast::powr(adapted, gamma);
    }

    static auto hue_axis(const float hue) -> float2 {
        const float turn = hue * (2.0F / hue_turn);
        return float2(metal::cospi(turn), metal::sinpi(turn));
    }

    static auto table_sample(const Step_texels tables, const float hue, const uint row) -> float4 {
        const uint last = tables.get_width() - 1U;
        const float sample = metal::clamp(hue, 0.0F, hue_turn) * (float(last) / hue_turn);
        const uint lower = metal::min(uint(sample), last);
        const float4 value = tables.read(uint2(lower, row));
        return lower < last && sample > float(lower) ? metal::mix(value, tables.read(uint2(lower + 1U, row)), sample - float(lower)) : value;
    }

    static auto chroma_norm(const float2 direction, const float scale) -> float {
        const auto [c, s] = direction;
        const float norm =
            11.34072F * c + 16.46899F * (2.0F * c * c - 1.0F) + 7.88380F * (4.0F * c * c * c - 3.0F * c) + 14.66441F * s - 6.37224F * 2.0F * c * s + 9.19364F * (3.0F * s - 4.0F * s * s * s) + 77.12896F;
        return norm * scale;
    }

    template <uint Domain>
    auto knotted(const float at) const -> float {
        const auto knot = [&](const uint index) { return float2(nominal_hues[index], float(nominal_counts[index])); };
        const uint above = partition_point(0U, nominal_length, [&](const uint index) { return knot(index)[Domain] <= at; });
        const float2 low = above == 0U ? float2(0.0F) : knot(above - 1U);
        const float2 high = above == nominal_length ? float2(hue_turn) : knot(above);
        const float span = high[Domain] - low[Domain];
        const float share = span > 0.0F ? metal::saturate((at - low[Domain]) / span) : 1.0F;
        return metal::mix(low[1U - Domain], high[1U - Domain], share);
    }

    template <bool Inverse>
    static auto toe(const float limit, const float shoulder, const float floor) {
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
    auto chroma_compressed(const float2 jm, const float toned, const float2 scale) const -> float {
        const auto compressed = [&]() __attribute__((always_inline)) -> float {
            const float relative = toned / limit_j;
            const float remaining = metal::max(0.0F, 1.0F - relative);
            const float limit = metal::fast::powr(relative, 1.0F / gamma) * scale.x / scale.y;
            const float ratio = metal::fast::powr(toned / jm.x, 1.0F / gamma);
            const auto expanded = toe<Inverse>(limit - 0.001F, remaining * saturation, metal::fast::sqrt(relative * relative + saturation_threshold));
            const auto pressed = toe<Inverse>(limit, relative * compression, remaining);
            return Inverse ? (limit - expanded(limit - pressed(jm.y / scale.y))) * scale.y / ratio : pressed(limit - expanded(limit - jm.y * ratio / scale.y)) * scale.y;
        };
        return jm.y == 0.0F ? 0.0F : compressed();
    }

    static auto intersected(const float2 j, const float2 m, const float focus, const float limit) -> float2 {
        const float2 a = m / focus;
        const bool2 below = j < focus;
        const float2 b = metal::select(-(1.0F + m + limit * a), 1.0F - m, below);
        const float2 c = metal::select(limit * m + j, -j, below);
        const float2 root = metal::sqrt(metal::max(metal::fma(b, b, -4.0F * a * c), 0.0F));
        return -2.0F * c / (b + metal::select(-root, root, below));
    }

    auto projection_of(const float2 jm, const float approximated, const float2 cusp) const -> float3 {
        const float limit = limit_j;
        const float focus = metal::mix(cusp.x, mid_j, metal::min(1.0F, 1.3F - cusp.x / limit));
        const float spread = metal::max(0.0F, metal::log10((limit - metal::mix(cusp.x, limit, focus_gain_blend)) / metal::max(0.0001F, limit - approximated)));
        const float gain = limit * focus_distance * (spread * spread + 1.0F);
        const float2 axis = intersected(float2(jm.x, cusp.x), float2(jm.y, cusp.y) / gain, focus, limit);
        return float3(axis.x, metal::select(limit - axis.x, axis.x, axis.x < focus) * (axis.x - focus) / (focus * gain), axis.y);
    }

    static auto hull_crossed(const float2 line, const float inverse_gamma, const float3 hull) -> float {
        return hull.z > 0.0F ? hull.z * metal::fast::powr(metal::max(line.x / hull.z, 0.0F), inverse_gamma) * hull.y / (hull.x - line.y * hull.y) : 0.0F;
    }

    auto hull_boundary(const float3 cusp, const float3 projection) const -> float {
        const float lower = hull_crossed(projection.xy, lower_hull_gamma_inverse, float3(cusp.xy, projection.z));
        const float upper = hull_crossed(float2(limit_j - projection.x, -projection.y), cusp.z, float3(limit_j - cusp.x, cusp.y, limit_j - projection.z));
        const float smoothing = smooth_cusps * cusp.y;
        const float overlap = smoothing > 0.0F ? metal::max(1.0F - metal::abs(lower - upper) / smoothing, 0.0F) : 0.0F;
        return metal::min(lower, upper) - overlap * overlap * overlap * smoothing / 6.0F;
    }

    template <bool Inverse>
    static auto remapped(const float m, const float gamut, const float reach) -> float {
        const float proportion = metal::max(gamut / reach, compression_threshold);
        const float threshold = proportion * gamut;
        const auto bent = [&] {
            const float scale = proportion == compression_threshold ? (reach - threshold) * ((gamut - threshold) / (reach - gamut)) : gamut * (1.0F - proportion) * (1.0F + proportion);
            const float offset = m - threshold;
            const float lower = metal::min(offset, scale);
            const float upper = metal::max(offset, scale);
            return threshold + (Inverse ? offset < scale ? offset / ((scale - offset) / scale) : scale : lower / (1.0F + lower / upper));
        };
        return m <= threshold || proportion >= 1.0F ? m : bent();
    }

    template <bool Inverse>
    auto gamut_mapped(const float2 jm, const float approximated, const float4 hull) const -> float2 {
        const float3 projection = projection_of(jm, approximated, hull.xy);
        const float boundary = hull_boundary(hull.xyz, projection);
        const auto mapped = [&] {
            const float m = jm.y <= compression_threshold * boundary
                                ? jm.y
                                : remapped<Inverse>(jm.y, boundary, hull_crossed(projection.xy, 1.0F / gamma, float3(limit_j, hull.w, limit_j)));
            return float2(metal::fma(m, projection.y, projection.x), m);
        };
        return boundary > 0.0F ? mapped() : float2(jm.x, 0.0F);
    }

    template <bool Inverse>
    auto gamut_compressed(const Step_texels tables, const float hue, const float2 jm, const float reach) const -> float2 {
        const auto compressed = [&] {
            const float4 hull = float4(table_sample(tables, knotted<0U>(hue), 1U).xyz, reach);
            const float2 mapped = gamut_mapped<Inverse>(jm, jm.x, hull);
            return Inverse && jm.x > metal::mix(hull.x, limit_j, focus_gain_blend) ? gamut_mapped<Inverse>(jm, mapped.x, hull) : mapped;
        };
        return jm.x <= 0.0F || jm.y <= 0.0F || jm.x > limit_j ? float2(metal::max(jm.x, 0.0F), 0.0F) : compressed();
    }

    template <typename Margin>
    static auto root_of(const Margin margin, const float2 span, const float accuracy) -> float {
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

    auto reach_limit(const float hue) const -> float {
        const float achromatic = metal::fast::powr(limit_j / reference_luminance, 1.0F / gamma);
        const float2 direction = hue_axis(hue);
        const auto least = [&](const float m) {
            const float3 rgb = to_rgb(reach_from_cone, float3(achromatic, m * direction));
            return metal::min3(rgb.r, rgb.g, rgb.b);
        };
        return root_of(least, float2(0.0F, 1300.0F), 1e-2F);
    }

    auto hull_gamma_inverse(const float2 cusp, const float2 direction) const -> float {
        const auto projected = [&](const float test) {
            const float j = metal::mix(cusp.x, limit_j, test);
            return projection_of(float2(j, cusp.y), j, cusp);
        };
        const metal::array<float3, 5> projections{{projected(0.01F), projected(0.1F), projected(0.5F), projected(0.8F), projected(0.99F)}};
        const auto shortfall = [&](const float candidate) {
            const float inverse = 1.0F / candidate;
            const auto peak = [&](const uint index, const float held) {
                const float3 projection = projections[index];
                const float m = hull_boundary(float3(cusp, inverse), projection);
                const float3 rgb = to_rgb(limit_from_cone, to_aab(float2(metal::fma(projection.y, m, projection.x), m), direction));
                return metal::min(held, metal::max3(rgb.r, rgb.g, rgb.b));
            };
            const float lowest = fold(Steps<5U>(), float(INFINITY), peak, [&](const float held) { return held >= ceiling; });
            return 1.0F - lowest / ceiling;
        };
        const float2 range = float2(hull_gamma_accuracy, hull_gamma_step * metal::ceil(5.0F / hull_gamma_step));
        return 1.0F / root_of(shortfall, range, hull_gamma_accuracy);
    }

    auto cusp_at(const float hue) const -> float3 {
        const auto corner = [&](const uint index) { return float3((uint3(0b1100011U, 0b0001110U, 0b0111000U) >> index) & 1U) * ceiling; };
        const auto placed = [&](const float3 rgb) { return to_jmh(limit_to_cone, rgb); };
        const float red = placed(corner(0U)).z;
        const uint above = partition_point(1U, 6U, [&](const uint index) {
            const float at = placed(corner(index)).z;
            return uint(red <= at) + uint(at <= hue) + uint(hue < red) > 1U;
        });
        const float3 low = corner(above - 1U);
        const float3 high = corner(above);
        const auto remaining = [&](const float share) {
            const float turn = hue - placed(metal::mix(low, high, share)).z;
            return turn - hue_turn * metal::rint(turn / hue_turn);
        };
        const float share = root_of(remaining, float2(0.0F, 1.0F), 1e-7F);
        const float2 cusp = placed(metal::mix(low, high, share)).xy * float2(1.0F, 1.0F + 0.27F * smooth_cusps);
        return float3(cusp, hull_gamma_inverse(cusp, hue_axis(hue)));
    }
#endif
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
[[gnu::always_inline]] inline auto aces_applied(const float3 color, const Aces_parameters parameters, const Step_payload payload) -> float3 {
    const Step_texels tables = payload.texels(parameters.tables);
    return parameters.inverted != 0U ? parameters.rendering.rendered<true>(tables, color) : parameters.rendering.rendered<false>(tables, color);
}
#endif
