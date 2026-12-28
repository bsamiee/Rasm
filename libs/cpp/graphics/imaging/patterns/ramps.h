#pragma once

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint color_field_points = 1U << 13U;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Gradient_kind_code : uint32_t {
    gradient_kind_code_linear,
    gradient_kind_code_radial,
    gradient_kind_code_angular,
    gradient_kind_code_box
} Gradient_kind_code;

typedef struct Ramp_bins {
    metal_wave_profile_code profile;
    float offset;
    float duty;
} Ramp_bins;

typedef struct Ramp_gradient {
    metal_packed_float3x2 frame;
    packed_float2 extent;
    Gradient_kind_code kind;
#ifdef __METAL_VERSION__
    auto wrap() const -> metal_wrap_mode_code { return kind == gradient_kind_code_angular ? metal_wrap_mode_code_periodic : metal_wrap_mode_code_clamp; }

    template <int N>
    auto operator()(const Dual<N> x, const Dual<N> y) const -> Dual<N> {
        const Dual<N> across = x * (1.0F / extent.x);
        const Dual<N> up = y * (1.0F / extent.y);
        switch (kind) {
        case gradient_kind_code_linear:
            return across * 0.5F + 0.5F;
        case gradient_kind_code_radial:
            return x.value != 0.0F || y.value != 0.0F ? length(across, up) : up;
        case gradient_kind_code_angular:
            return x.value != 0.0F || y.value != 0.0F ? turn(x, y) + 0.5F : Dual<N>(0.5F, INFINITY);
        case gradient_kind_code_box:
            return max(abs(across), abs(up));
        }
    }
#endif
} Ramp_gradient;

typedef struct Stripe_layer {
    metal_packed_float3x2 frame;
    packed_float2 bend;
    float wavelength;
    float start;
    float radial;
#ifdef __METAL_VERSION__
    auto wrap() const -> metal_wrap_mode_code { return metal_wrap_mode_code_periodic; }

    template <int N>
    auto operator()(const Dual<N> x, const Dual<N> y) const -> Dual<N> {
        const Dual<N> straight = abs(x) * bend.y + y * bend.x;
        const Dual<N> travel = mix(straight, x.value != 0.0F || y.value != 0.0F ? length(x, y) : straight, radial);
        return travel.mapped(coordinate_remainder(travel.value, wavelength) / wavelength + metal::fract(start), 1.0F / wavelength);
    }
#endif
} Stripe_layer;

typedef struct Color_field_layer {
    float falloff;
    float grain;
    float hue;
    metal_seed_parameters seed;
} Color_field_layer;

static_assert(sizeof(Ramp_bins) == 12U && alignof(Ramp_bins) == 4U);
static_assert(sizeof(Ramp_gradient) == 36U && alignof(Ramp_gradient) == 4U);
static_assert(sizeof(Stripe_layer) == 44U && alignof(Stripe_layer) == 4U);
static_assert(sizeof(Color_field_layer) == 24U && alignof(Color_field_layer) == 4U);
static_assert(__builtin_offsetof(Ramp_gradient, kind) == 32U && __builtin_offsetof(Stripe_layer, wavelength) == 32U);

#ifdef __METAL_VERSION__
struct Color_sum {
    float4 moments;
    float weight;
    float nearest;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COLOR_FIELDS]

template <bool Clip = true, typename Site, typename Color>
static inline auto color_field_shade(const float2 uv, const float2 aspect, const float falloff, const float hue, const float grain, const uint count, const Site site, const Color lab) -> float4 {
    const auto added = [=](const uint index, const Color_sum held) {
        const float distance = metal::length_squared((uv - site(index)) * aspect);
        const float nearest = metal::min(held.nearest, distance);
        const float2 kept = metal::fast::exp(-falloff * (float2(held.nearest, distance) - nearest));
        return Color_sum{held.moments * kept.x + premultiply(lab(index), kept.y), held.weight * kept.x + kept.y, nearest};
    };
    const Color_sum sum = fold(Steps<color_field_points>(count), Color_sum{float4(0.0F), 0.0F, MAXFLOAT}, added);
    const float opacity = sum.moments.w;
    const auto mixed = [&] {
        const float3 rgb = oklab_to_rgb(float3(sum.moments.x, rotation(hue) * sum.moments.yz) / opacity) + grain;
        return float4(Clip ? metal::max(rgb, 0.0F) : rgb, opacity / sum.weight);
    };
    return opacity > 0.0F ? mixed() : float4(0.0F);
}
#endif
