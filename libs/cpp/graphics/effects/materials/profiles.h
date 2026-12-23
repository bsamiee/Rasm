#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/footprint.h"
#include "graphics/shading/fields.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Phase_window {
    float wide;
    float narrow;

    explicit Phase_window(const float2 steps, const float minimum = 0.0F)
        : wide(metal::max3(metal::abs(steps.x), metal::abs(steps.y), minimum)), narrow(metal::min(metal::abs(steps.x), metal::abs(steps.y))) {}

    auto reach() const -> float2 { return 0.5F * wide + float2(0.5F, -0.5F) * narrow; }

    template <typename Primitive>
    auto average(const float center, const Primitive primitive) const {
        const float2 limit = reach();
        const auto difference = [&](const float side) { return primitive(center + side * limit.x, false) - primitive(center + side * limit.y, false); };
        return narrow <= metal::sqrt(FLT_EPSILON) * wide ? (primitive(center + 0.5F * wide, true) - primitive(center - 0.5F * wide, true)) / wide
                                                         : (difference(1.0F) + difference(-1.0F)) / (wide * narrow);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILTERS]

static inline auto box_sinc(const float2 turns) -> float2 { return safe_div(M_1_PI_F * metal::sinpi(turns), turns, float2(1.0F)); }

static inline auto phase_detail(const float2 turns) -> float2 { return 1.0F - metal::smoothstep(float2(0.25F), float2(0.5F), metal::abs(turns)); }

static inline auto detail_sinc(const float2 turns) -> float2 { return phase_detail(turns) * box_sinc(metal::min(metal::abs(turns), 0.5F)); }

static inline auto box_positive(const float z, const float2 steps) -> float3 {
    const auto [wide, narrow] = Phase_window(steps);
    const float edge = metal::abs(z);
    const float strip = metal::fdim(0.5F * wide, edge);
    const float cap = metal::max((0.5F * wide - edge) + 0.5F * narrow, 0.0F);
    const float variance = narrow * narrow / 12.0F;
    const float3 full(1.0F, z, z * z + wide * wide / 12.0F + variance);
    const float3 tail = cap < narrow ? (0.5F * (cap / wide) * (cap / narrow)) * float3(1.0F, cap / 3.0F, cap * cap / 6.0F)
                                     : safe_div(float3(strip, 0.5F * (strip * strip + variance), strip * (strip * strip / 3.0F + variance)), float3(wide));
    return z >= 0.0F ? full + float3(-1.0F, 1.0F, -1.0F) * tail : tail;
}

// --- [BANDS]

struct Band_profile {
    float radius;

    static auto primitive(const float x, const bool twice = false) -> float4 {
        constexpr float4 total(2.0F, 16.0F / 15.0F, 0.0F, 256.0F / 105.0F);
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
        const Phase_window filter(steps, FLT_EPSILON * radius);
        const float reach = filter.reach().x;
        const auto integrated = [&] {
            const float4 mean = radius * primitive(2.0F);
            const float4 drift = (0.5F - radius) * mean + float4(0.0F, 0.0F, radius * mean.y, 0.0F);
            const auto integral = [&](const float at, const bool strip) {
                const float offset = periodic ? at - metal::floor(at + (0.5F - radius)) : at;
                const float4 local = radius * primitive(metal::clamp(offset / radius, 0.0F, 2.0F), !strip);
                const float4 twice = radius * local + metal::fdim(offset, 2.0F * radius) * mean;
                return strip ? (periodic ? local - offset * mean : local) : periodic ? twice - offset * (0.5F * offset * mean + drift) : twice;
            };
            const float4 moments = filter.average(radius - distance, integral) + (periodic ? mean : float4(0.0F));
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
        const bool outside = distance - reach >= radius && (!periodic || distance + reach <= 1.0F - radius);
        return radius <= 0.0F || outside ? float4(0.0F) : distance + reach < radius ? interior() : integrated();
    }

    auto isolated(const float distance, const float2 steps) const -> float4 { return (*this)(distance, steps, false); }
};

static inline auto linear_band(const float distance, const float2 steps, const float2 radius) -> float4 {
#pragma METAL fp math_mode(safe)
    const float side = metal::select(1.0F, -1.0F, distance < 0.0F && metal::any(steps != 0.0F));
    const auto at = [&](const float edge) { return box_positive(edge - side * distance, steps).xy; };
    const float2 outer = at(radius.x);
    const float2 opposite = at(-radius.x);
    const float2 right = outer - at(radius.y);
    const float2 left = at(-radius.y) - opposite;
    const float coverage = metal::saturate(outer.x - opposite.x);
    return float4(coverage, metal::clamp(right.y - left.y, 0.0F, coverage * (radius.x - radius.y)), side * (left.x - right.x), left.x + right.x);
}

// --- [WAVES]

static inline auto box_loss(const float2 steps) -> float {
    const float2 radians = M_PI_F * steps;
    const float2 q = radians * radians;
    const auto series = [&] {
        const float2 z = metal::min(q, 0.25F);
        return z * (1.0F / 6.0F - z * (1.0F / 120.0F - z * (1.0F / 5040.0F - z / 362880.0F)));
    };
    const bool2 small = q < 0.25F;
    const float2 loss = metal::all(small) ? series() : metal::select(1.0F - box_sinc(steps), series(), small);
    return metal::fma(-loss.x, loss.y, loss.x + loss.y);
}

struct Wave_moments {
    float height;
    float slope;
    float variance;
    float loss = 1.0F;

    static auto sampled(const float phase, const float2 steps, const float visible = 1.0F) -> Wave_moments {
        const float angle = 2.0F * metal::fract(phase);
        const float sine = metal::sinpi(angle);
        const float cosine = metal::cospi(angle);
        const float attenuation = metal::fma(visible, box_loss(steps), 1.0F - visible);
        const float second = 0.5F * metal::fma(visible, box_loss(2.0F * steps), 1.0F - visible);
        const float spread = metal::max(metal::fma(attenuation, 2.0F - attenuation, -second), 0.0F);
        const float transfer = 1.0F - attenuation;
        return {transfer * cosine, -transfer * sine, spread * sine * sine + second * cosine * cosine, attenuation};
    }

    static auto turned(const float phase, const float2 steps) -> Wave_moments {
        const float x = phase - metal::rint(phase);
        const Phase_window filter(steps);
        const auto sampled = [&] {
            const float spread = metal::length_squared(steps) / 12.0F;
            const float edge = metal::abs(x) - 0.5F;
            const float3 spill = box_positive(edge, steps);
            const float mean_slope = 16.0F * metal::copysign(1.0F, x) * (metal::abs(x) - spill.x);
            const float slope_variance = 256.0F * (spread + spill.x * (1.0F - spill.x + 2.0F * edge) - 2.0F * spill.y);
            return float3(8.0F * (x * x + spread - 2.0F * spill.y) - 1.0F, mean_slope, slope_variance);
        };
        const auto integrated = [&] {
            const auto primitive = [](const float position, const bool strip) {
                const float t = position - metal::rint(position);
                const float q = t * t;
                const float mean = (8.0F / 3.0F) * t * (q - 0.25F);
                return strip ? float2(mean, 8.0F * q) : float2((2.0F / 3.0F) * q * (q - 0.5F), mean);
            };
            const float2 profile = filter.average(x, primitive) - float2(1.0F / 3.0F, 0.0F);
            return float3(profile, 32.0F * (profile.x + 1.0F) - profile.y * profile.y);
        };
        const float3 profile = filter.reach().x <= 0.5F ? sampled() : integrated();
        return {metal::clamp(profile.x, -1.0F, 1.0F), profile.y / math_tau, metal::max(profile.z, 0.0F) / (math_tau * math_tau), box_loss(steps)};
    }

    auto response() const -> float { return 1.0F - loss; }
};

static inline auto sine_covariance(const float2 phase, const float2 first, const float2 second, const Wave_moments a, const Wave_moments b) -> float {
    const float2 angle = 2.0F * (metal::fract(phase.x) + float2(-1.0F, 1.0F) * metal::fract(phase.y));
    const float loss = metal::fma(-a.loss, b.loss, a.loss + b.loss);
    const float2 residual = loss - float2(box_loss(first - second), box_loss(first + second));
    const float covariance = 0.5F * metal::dot(metal::cospi(angle) * float2(1.0F, -1.0F), residual);
    const float bound = metal::sqrt(a.variance * b.variance);
    return metal::clamp(covariance, -bound, bound);
}

static inline auto slope_moment(const float2 a, const float2 b) -> float3 { return float3(metal::dot(a, b), a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x); }

static inline auto slope_moment(const metal::float2x2 basis, const float2 variance, const float covariance) -> float3 {
    return variance.x * slope_moment(basis[0], basis[0]) + variance.y * slope_moment(basis[1], basis[1]) + 2.0F * covariance * slope_moment(basis[0], basis[1]);
}

#endif
