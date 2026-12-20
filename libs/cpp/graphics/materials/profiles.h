#pragma once

#ifdef __METAL_VERSION__

#include "graphics/materials/footprint.h"
#include "graphics/shading/fields.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto box_sinc(const float2 turns) -> float2 { return safe_div(metal::sinpi(turns), M_PI_F * turns, float2(1.0F)); }

static inline auto detail_sinc(const float2 turns) -> float2 {
    const float2 limited = metal::min(turns, 0.5F);
    return (1.0F - metal::smoothstep(float2(0.25F), float2(0.5F), limited)) * box_sinc(limited);
}

template <typename T>
static inline auto periodic_band(const T phase, const T span, const T fraction) -> T {
#pragma METAL fp math_mode(safe)
    const T offset = phase - metal::rint(phase);
    const T cycles = metal::floor(span);
    const T tail = metal::fract(span);
    const T residual = offset + metal::fract(0.5F * cycles);
    const T distance = metal::abs(residual - metal::rint(residual));
    const T width = 0.5F * fraction;
    const auto overlap = [&](const T separation) { return metal::clamp((width - separation) + 0.5F * tail, T(0.0F), metal::min(fraction, tail)); };
    const T area = metal::fma(cycles, fraction, overlap(distance) + overlap(1.0F - distance));
    return metal::saturate(safe_div(area, span, T(metal::fract(offset + width) < fraction)));
}

static inline auto harmonic(const Surface_location at, const float phase, const float3 frequency) -> float2 {
    const float2 window = detail_sinc(metal::abs(at.differential(frequency)));
    const float response = window.x * window.y;
    return float2(response * metal::cospi(2.0F * phase), response);
}

struct Band_profile {
    float radius;

    static auto primitive(const float t, const float lead = 1.0F, const bool twice = false) -> float4 {
        constexpr float4 total(2.0F, 16.0F / 15.0F, 0.0F, 256.0F / 105.0F);
        const float x = t + lead;
        const float s = metal::min(x, 2.0F - x);
        const float q = s * s;
        const float area = s * q * (4.0F / 3.0F - s + q / 5.0F);
        const float4 value =
            twice ? float4(0.5F * q, q * q * (1.0F / 3.0F - s / 5.0F + q / 30.0F), area, 16.0F * q * q * (1.0F / 3.0F + s * (-3.0F / 5.0F + s * (13.0F / 30.0F + s * (s / 56.0F - 1.0F / 7.0F)))))
                  : float4(s, area, q * (2.0F - s) * (2.0F - s), 16.0F * s * q * (4.0F / 3.0F + s * (-3.0F + s * (13.0F / 5.0F + s * (s / 7.0F - 1.0F)))));
        const float4 reflected = value * float4(1.0F, 1.0F, -1.0F, 1.0F);
        return x <= 1.0F ? value : twice ? reflected + (1.0F - s) * total + float4(0.0F, 0.0F, total.y, 0.0F) : total - reflected;
    }

    auto operator()(const float phase, const float2 steps, const bool periodic = true) const -> float4 {
        const float center = periodic ? phase - metal::rint(phase) : phase;
        const float distance = metal::abs(center);
        const float2 width = metal::abs(steps);
        const float wide = metal::max3(width.x, width.y, FLT_EPSILON * radius);
        const float narrow = metal::min(width.x, width.y);
        const float2 reach = 0.5F * float2(wide + narrow, wide - narrow);
        const auto integrated = [&] {
            const bool strip = narrow <= metal::sqrt(FLT_EPSILON) * wide;
            const float edge = radius - distance;
            const float gap = 0.5F - radius;
            const float4 mean = radius * primitive(2.0F, 0.0F);
            const auto integral = [&](const float at) {
                const float mirrored = periodic ? metal::max(at, -at - 2.0F * gap) : at;
                const float periods = periodic ? metal::floor(mirrored + gap) : 0.0F;
                const float side = periodic ? metal::sign(at + gap) : 1.0F;
                const float offset = mirrored - periods;
                const float4 local = radius * primitive(metal::clamp(offset / radius, 0.0F, 2.0F), 0.0F, !strip);
                const float covered = metal::fdim(offset, 2.0F * radius) + periods * (offset + gap + 0.5F * periods);
                return strip ? (local + periods * mean) * float4(side, side, 1.0F, side)
                             : (radius * (local + float4(0.0F, 0.0F, periods * mean.y, 0.0F)) + covered * mean) * float4(1.0F, 1.0F, side, 1.0F);
            };
            const auto difference = [&](const float side) { return integral(edge + side * reach.x) - integral(edge + side * reach.y); };
            const float4 moments = strip ? (integral(edge + 0.5F * wide) - integral(edge - 0.5F * wide)) / wide : (difference(1.0F) + difference(-1.0F)) / (wide * narrow);
            return float4(metal::saturate(moments.xy), center > 0.0F ? -moments.z : moments.z, metal::max(moments.w, 0.0F));
        };
        const auto interior = [&] {
            const float t = center / radius;
            const float q = t * t;
            const float h = 1.0F - q;
            const float2 w = width / radius;
            const float2 w2 = w * w;
            const float m2 = (w2.x + w2.y) / 12.0F;
            const float m4 = metal::dot(w2, w2) / 80.0F + w2.x * w2.y / 24.0F;
            const float m6 = metal::dot(w2 * w2, w2) / 448.0F + 0.1875F * w2.x * w2.y * m2;
            const float slope = q * h * h + (1.0F + q * (15.0F * q - 12.0F)) * m2 + (15.0F * q - 2.0F) * m4 + m6;
            return float4(1.0F, h * h + (6.0F * q - 2.0F) * m2 + m4, -4.0F * t * (h - 3.0F * m2), 16.0F * slope);
        };
        const bool outside = distance - reach.x >= radius && (!periodic || distance + reach.x <= 1.0F - radius);
        return radius <= 0.0F || outside ? float4(0.0F) : distance + reach.x < radius ? interior() : integrated();
    }

    auto isolated(const float distance, const float2 steps) const -> float4 { return (*this)(distance, steps, false); }
};

static inline auto box_positive(const float z, const float2 steps) -> float3 {
    const float2 widths = metal::abs(steps);
    const float wide = metal::max(widths.x, widths.y);
    const float narrow = metal::min(widths.x, widths.y);
    const float edge = metal::abs(z);
    const float strip = metal::fdim(0.5F * wide, edge);
    const float cap = metal::max((0.5F * wide - edge) + 0.5F * narrow, 0.0F);
    const float variance = narrow * narrow / 12.0F;
    const float3 full(1.0F, z, z * z + wide * wide / 12.0F + variance);
    const float3 tail = cap < narrow ? (0.5F * (cap / wide) * (cap / narrow)) * float3(1.0F, cap / 3.0F, cap * cap / 6.0F)
                                     : safe_div(float3(strip, 0.5F * (strip * strip + variance), strip * (strip * strip / 3.0F + variance)), float3(wide));
    return z >= 0.0F ? full + float3(-1.0F, 1.0F, -1.0F) * tail : tail;
}

static inline auto box_window(const float2 steps) -> float {
    const float2 sinc = box_sinc(steps);
    return sinc.x * sinc.y;
}

struct Wave_moments {
    float height;
    float slope;
    float variance;
    float response;

    static auto sampled(const float phase, const float2 steps) -> Wave_moments {
        const float angle = 2.0F * metal::fract(phase);
        const float transfer = box_window(steps);
        const float sine = metal::sinpi(angle);
        const float second = box_window(2.0F * steps);
        const float variance = metal::fma(second - transfer * transfer, sine * sine, 0.5F * (1.0F - second));
        return {transfer * metal::cospi(angle), -transfer * sine, metal::max(variance, 0.0F), transfer};
    }

    static auto turned(const float phase, const float2 steps) -> Wave_moments {
        const auto wrapped = [](const auto turns) { return turns - metal::rint(turns); };
        const float x = wrapped(phase);
        const float2 width = metal::abs(steps);
        const float wide = metal::max(width.x, width.y);
        const float narrow = metal::min(width.x, width.y);
        const float2 reach = 0.5F * float2(wide + narrow, wide - narrow);
        const auto sampled = [&] {
            const float spread = metal::dot(width, width) / 12.0F;
            const float edge = metal::abs(x) - 0.5F;
            const float3 spill = box_positive(edge, steps);
            const float mean_slope = 16.0F * metal::copysign(1.0F, x) * (metal::abs(x) - spill.x);
            const float slope_variance = 256.0F * (spread + spill.x * (1.0F - spill.x + 2.0F * edge) - 2.0F * spill.y);
            return float3(8.0F * (x * x + spread - 2.0F * spill.y) - 1.0F, mean_slope, slope_variance);
        };
        const auto integrated = [&] {
            const auto strip = [&] {
                const float2 t = wrapped(x + 0.5F * float2(wide, -wide));
                const float2 q = t * t;
                const float2 h = (8.0F / 3.0F) * t * (q - 0.25F);
                return float2(h.x - h.y, 8.0F * (q.x - q.y)) / wide;
            };
            const auto area = [&] {
                const float4 t = wrapped(x + float4(reach, -reach.yx));
                const float4 q = t * t;
                const float4 signs(1.0F, -1.0F, -1.0F, 1.0F);
                return float2((2.0F / 3.0F) * metal::dot(signs, q * (q - 0.5F)), (8.0F / 3.0F) * metal::dot(signs, t * (q - 0.25F))) / (wide * narrow);
            };
            const float2 profile = (narrow <= metal::sqrt(FLT_EPSILON) * wide ? strip() : area()) - float2(1.0F / 3.0F, 0.0F);
            return float3(profile, 32.0F * (profile.x + 1.0F) - profile.y * profile.y);
        };
        const float3 profile = reach.x <= 0.5F ? sampled() : integrated();
        return {metal::clamp(profile.x, -1.0F, 1.0F), profile.y / math_tau, metal::max(profile.z, 0.0F) / (math_tau * math_tau), box_window(steps)};
    }
};

static inline auto sine_covariance(const float2 phase, const float2 first, const float2 second, const Wave_moments a, const Wave_moments b) -> float {
    const float2 angle = 2.0F * (metal::fract(phase.x) + float2(-1.0F, 1.0F) * metal::fract(phase.y));
    const float cross_moment = 0.5F * metal::dot(metal::cospi(angle), float2(box_window(first - second), -box_window(first + second)));
    const float bound = metal::sqrt(a.variance * b.variance);
    return metal::clamp(cross_moment - a.slope * b.slope, -bound, bound);
}

static inline auto slope_moment(const float2 a, const float2 b) -> float3 { return float3(metal::dot(a, b), a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x); }

static inline auto slope_moment(const metal::float2x2 basis, const float2 variance, const float covariance) -> float3 {
    return variance.x * slope_moment(basis[0], basis[0]) + variance.y * slope_moment(basis[1], basis[1]) + 2.0F * covariance * slope_moment(basis[0], basis[1]);
}

#endif
