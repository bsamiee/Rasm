#pragma once

#ifdef __METAL_VERSION__
#include "numerics/rational.h"
#include "primitives.h"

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
    metal::float3x3 area;
    metal::float3x3 inverse;
    float determinant;
    float roughness;

    static auto fibers(const metal::float3x3 directions, const float along) -> Microflakes {
        const float alpha = metal::clamp(along * along, slimmest_fiber * slimmest_fiber, 1.0F);
        const metal::float3x3 area = metal::float3x3(1.0F) - (1.0F - alpha * alpha) * directions;
        const metal::float3x3 cofactors(metal::cross(area[1], area[2]), metal::cross(area[2], area[0]), metal::cross(area[0], area[1]));
        const float determinant = metal::dot(area[0], cofactors[0]);
        return {area, cofactors * (1.0F / determinant), determinant, metal::sqrt(metal::sqrt(area[2].z))};
    }

    static auto upright(const float roughness) -> Microflakes { return fibers(metal::float3x3(float3(0.0F), float3(0.0F), float3(0.0F, 0.0F, 1.0F)), roughness); }

    auto projected_area(const float3 direction) const -> float { return metal::sqrt(metal::dot(direction, area * direction)); }

    auto distribution(const float3 half_vector) const -> float {
        const float quadratic = metal::dot(half_vector, inverse * half_vector);
        return M_1_PI_F / (metal::sqrt(determinant) * quadratic * quadratic);
    }

    auto reflected(const float cosine) const -> float { return rational(flake_reflected, float3(cosine, roughness, 0.0F)); }

    auto reflected() const -> float { return rational(mean_flake_reflected, float3(0.0F, roughness, 0.0F)); }

    auto repeated(const float cosine) const -> float { return metal::min(rational(flake_repeated, float3(cosine, roughness, 0.0F)), reflected(cosine)); }

    auto repeated() const -> float { return rational(mean_flake_repeated, float3(0.0F, roughness, 0.0F)); }

    auto trapped(const float alpha_beneath, const float cosine) const -> float { return rational(flake_trapped, float3(cosine, roughness, alpha_beneath)); }

    auto trapped(const float alpha_beneath) const -> float { return rational(mean_flake_trapped, float3(0.0F, roughness, alpha_beneath)); }

    auto operator()(const float3 view, const float3 light) const -> float {
        const auto facing = [&] {
            const float depth = projected_area(view) / view.z + projected_area(light) / light.z;
            const float single = 0.25F * distribution(safe_normalize(view + light)) * (1.0F - metal::exp(-depth)) / (depth * view.z);
            return metal::fma(M_1_PI_F * light.z / repeated(), repeated(view.z) * repeated(light.z), single);
        };
        return view.z > 0.0F && light.z > 0.0F ? facing() : 0.0F;
    }
};

}

#endif
