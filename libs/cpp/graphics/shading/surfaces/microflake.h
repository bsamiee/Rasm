#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/rational.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"

namespace shading {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float slimmest_fiber = 0x1p-4F;

// --- [MONTE_CARLO_FITS]

constexpr constant Rational<5U, 5U> flake_reflected{
    {{0.51174F, {0, 3, 0}}, {0.67761F, {0, 5, 0}}, {0.46927F, {0, 6, 0}}, {-0.0343F, {1, 1, 0}}, {-0.64002F, {1, 4, 0}}},
    {{1.0F, {1, 2, 0}}, {0.66935F, {0, 3, 0}}, {1.50533F, {0, 5, 0}}, {2.83092F, {3, 0, 0}}, {-3.08059F, {3, 1, 0}}}
};
constexpr constant Rational<4U, 6U> flake_repeated{
    {{0.18239F, {1, 3, 0}}, {0.20519F, {1, 5, 0}}, {0.01114F, {0, 5, 0}}, {-0.08296F, {2, 2, 0}}},
    {{0.02275F, {1, 2, 0}}, {1.0F, {1, 4, 0}}, {0.1215F, {2, 4, 0}}, {0.11199F, {3, 0, 0}}, {0.36327F, {4, 0, 0}}, {0.05321F, {0, 5, 0}}}
};
constexpr constant Rational<6U, 4U> flake_trapped{
    {{0.59414F, {0, 2, 0}}, {46.90616F, {0, 3, 2}}, {0.88131F, {1, 3, 0}}, {-0.25088F, {1, 3, 1}}, {-0.21649F, {2, 1, 0}}, {-0.0326F, {1, 0, 0}}},
    {{1.0F, {0, 2, 0}}, {78.2695F, {0, 2, 2}}, {3.05891F, {2, 0, 0}}, {22.56354F, {0, 0, 2}}}
};
constexpr constant Rational<2U, 3U> mean_flake_reflected{{{0.2046F, {0, 2, 0}}, {0.3437F, {0, 3, 0}}}, {{1.0F, {0, 0, 0}}, {-1.03F, {0, 1, 0}}, {1.2565F, {0, 2, 0}}}};
constexpr constant Rational<2U, 3U> mean_flake_repeated{{{0.2209F, {0, 2, 0}}, {0.0955F, {0, 3, 0}}}, {{1.0F, {0, 0, 0}}, {-1.4223F, {0, 1, 0}}, {1.6872F, {0, 2, 0}}}};
constexpr constant Rational<3U, 5U> mean_flake_trapped{
    {{0.30674F, {0, 2, 0}}, {0.41325F, {0, 2, 1}}, {-0.01832F, {0, 1, 0}}}, {{1.0F, {0, 0, 0}}, {0.59208F, {0, 0, 1}}, {-0.69335F, {0, 1, 0}}, {0.90536F, {0, 3, 0}}, {0.97951F, {0, 3, 1}}}
};

// --- [TYPES] ---------------------------------------------------------------------------

struct Microflakes {
    float3 diagonal;
    float3 lower;

    static auto fibers(const metal::float3x3 directions, const float along) -> Microflakes {
        const float alpha = metal::clamp(along * along, slimmest_fiber * slimmest_fiber, 1.0F);
        const metal::float3x3 area = metal::float3x3(1.0F) - (1.0F - alpha * alpha) * directions;
        const float l00 = metal::sqrt(area[0].x);
        const float2 lower_column = area[0].yz / l00;
        const float l11 = metal::sqrt(metal::fma(-lower_column.x, lower_column.x, area[1].y));
        const float l21 = metal::fma(-lower_column.x, lower_column.y, area[1].z) / l11;
        const float l22 = metal::sqrt(metal::fma(-l21, l21, metal::fma(-lower_column.y, lower_column.y, area[2].z)));
        return {float3(l00, l11, l22), float3(lower_column, l21)};
    }

    static auto upright(const float roughness) -> Microflakes { return fibers(metal::float3x3(float3(0.0F), float3(0.0F), float3(0.0F, 0.0F, 1.0F)), roughness); }

    auto projected_area(const float3 direction) const -> float { return metal::length(diagonal * direction + float3(metal::dot(lower.xy, direction.yz), lower.z * direction.z, 0.0F)); }

    auto upright_area_squared() const -> float { return metal::dot(lower.yz, lower.yz) + diagonal.z * diagonal.z; }

    auto incidence(const float3 direction) const -> float {
        const float area = projected_area(direction);
        return metal::saturate(direction.z * metal::rsqrt(metal::fma(1.0F - upright_area_squared(), direction.z * direction.z, area * area)));
    }

    auto roughness() const -> float { return metal::sqrt(metal::sqrt(upright_area_squared())); }

    auto distribution(const float3 half_vector) const -> float {
        const float x = half_vector.x / diagonal.x;
        const float y = metal::fma(-x, lower.x, half_vector.y) / diagonal.y;
        const float z = (half_vector.z - metal::dot(float2(x, y), lower.yz)) / diagonal.z;
        const float quadratic = metal::length_squared(float3(x, y, z));
        return M_1_PI_F / (diagonal.x * diagonal.y * diagonal.z * quadratic * quadratic);
    }

    auto reflected(const float cosine) const -> float { return rational(flake_reflected, float3(cosine, roughness(), 0.0F)); }

    auto reflected(const float3 direction) const -> float { return reflected(incidence(direction)); }

    auto reflected() const -> float { return rational(mean_flake_reflected, float3(0.0F, roughness(), 0.0F)); }

    auto repeated(const float cosine) const -> float { return metal::min(rational(flake_repeated, float3(cosine, roughness(), 0.0F)), reflected(cosine)); }

    auto repeated() const -> float { return rational(mean_flake_repeated, float3(0.0F, roughness(), 0.0F)); }

    auto trapped(const float alpha_beneath, const float cosine) const -> float { return rational(flake_trapped, float3(cosine, roughness(), alpha_beneath)); }

    auto trapped(const float alpha_beneath, const float3 direction) const -> float { return trapped(alpha_beneath, incidence(direction)); }

    auto trapped(const float alpha_beneath) const -> float { return rational(mean_flake_trapped, float3(0.0F, roughness(), alpha_beneath)); }

    auto operator()(const float3 view, const float3 light) const -> float {
        const auto facing = [&] {
            const float projected = projected_area(view) * light.z + projected_area(light) * view.z;
            const float depth = projected / (view.z * light.z);
            const float single = 0.25F * distribution(safe_normalize(view + light)) * -expm1(-depth) * (light.z / projected);
            return metal::fma(M_1_PI_F * light.z / repeated(), repeated(incidence(view)) * repeated(incidence(light)), single);
        };
        return view.z > 0.0F && light.z > 0.0F ? facing() : 0.0F;
    }
};

}

#endif
