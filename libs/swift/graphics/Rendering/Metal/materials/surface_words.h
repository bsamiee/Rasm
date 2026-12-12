#pragma once

#include <metal_stdlib>

#include "graphics/shading/primitives.h"

// --- [MODELS] ----------------------------------------------------------------------------

struct Surface_words {
    const device float* values;

    auto operator[](const uint index) const -> float4 {
        const uint at = 4U * index;
        return float4(values[at], values[at + 1U], values[at + 2U], values[at + 3U]);
    }
};

struct Surface_location {
    float3 point;
    float3 dx;
    float3 dy;

    auto footprint() const -> float { return metal::max(metal::fast::length(dx), metal::fast::length(dy)); }
};

struct Surface_frame {
    float3 normal;
    float3 tangent;
    float3 bitangent;
};

// --- [CONSTANTS] -------------------------------------------------------------------------

constexpr constant float material_sqrt_three = 1.7320508075688772F;
constexpr constant metal::float3x3 srgb_to_display_p3(float3(0.82246197F, 0.03319420F, 0.01708263F), float3(0.17753803F, 0.96680580F, 0.07239744F), float3(0.0F, 0.0F, 0.91051993F));
constexpr constant metal::float3x3 display_p3_to_srgb(float3(1.22494018F, -0.04205695F, -0.01963755F), float3(-0.22494018F, 1.04205695F, -0.07863605F), float3(0.0F, 0.0F, 1.09827360F));

// --- [OPERATIONS] ------------------------------------------------------------------------

static inline auto surface_frame(const Surface_location location) -> Surface_frame {
    const float3 tangent = safe_normalize(location.dx);
    const float3 normal = safe_normalize(metal::cross(location.dx, location.dy));
    return metal::length_squared(normal) > 0.0F ? Surface_frame{normal, tangent, metal::cross(normal, tangent)}
                                                : Surface_frame{float3(0.0F, 0.0F, 1.0F), float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F)};
}

static inline auto surface_seed(const float2 words) -> uint { return uint(words.x) | (uint(words.y) << 16U); }

static inline auto height_normal(const float2 slope, const float2 span) -> float3 { return safe_normalize(float3(-slope / metal::max(span, float2(1e-6F)), 1.0F)); }

template <typename Height>
static inline auto material_slope(const Surface_location location, const float height, const Height sample) -> float2 {
    return float2(sample(location.point + location.dx), sample(location.point + location.dy)) - height;
}

static inline auto view_ray(const float2 uv, const float aspect, const float4 camera) -> float3 {
    const float3 forward = safe_normalize(camera.xyz);
    const float2 heading = float2(forward.z, -forward.x);
    const float2 across = metal::length_squared(heading) > 1e-6F ? safe_normalize(heading) : float2(1.0F, 0.0F);
    const float3 right = float3(across.x, 0.0F, across.y);
    const float3 vertical = metal::cross(forward, right);
    const float2 screen = (2.0F * uv - 1.0F) * float2(aspect, -1.0F) * camera.w;
    return safe_normalize(forward + screen.x * right + screen.y * vertical);
}

static inline auto display_encoded(const float3 rgb, const uint encoding) -> float3 {
    const float3 linear = encoding == 1U || encoding == 2U ? srgb_to_display_p3 * rgb : rgb;
    const auto transfer = [&]() {
        const float3 magnitude = metal::abs(linear);
        return metal::sign(linear) * metal::select(12.92F * magnitude, 1.055F * metal::fast::powr(magnitude, float3(1.0F / 2.4F)) - 0.055F, magnitude > 0.0031308F);
    };
    return encoding >= 2U ? transfer() : linear;
}

static inline auto display_decoded(const float3 rgb, const uint encoding) -> float3 {
    const auto transfer = [&]() {
        const float3 magnitude = metal::abs(rgb);
        return metal::sign(rgb) * metal::select(magnitude / 12.92F, metal::fast::powr((magnitude + 0.055F) / 1.055F, float3(2.4F)), magnitude > 0.04045F);
    };
    const float3 linear = encoding >= 2U ? transfer() : rgb;
    return encoding == 1U || encoding == 2U ? display_p3_to_srgb * linear : linear;
}
