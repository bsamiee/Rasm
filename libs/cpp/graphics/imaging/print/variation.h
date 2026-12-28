#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Film_variation {
    float amount PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the film as a share of its thickness");
    float width PARAMETER(parameter_unit_meter, 1.0e-5F, 1.0F, "Distance between changes across the direction");
    float length PARAMETER(parameter_unit_meter, 1.0e-5F, 10.0F, "Distance between changes along the direction");
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction the pattern runs in");
} Film_variation;

static_assert(sizeof(Film_variation) == 16U && alignof(Film_variation) == 4U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILMS]

static inline auto varied(const Film_variation variation, const float2 point, const float texel, const uint field) -> float {
    const float2 along = rotation(-variation.angle) * point;
    const auto drawn = [&] { return gradient_noise(along / float2(variation.length, variation.width), field) / noise_deviation * frequency_clamp(texel / variation.width); };
    return variation.amount > 0.0F ? drawn() : 0.0F;
}

static inline auto roughened(const float2 point, const float size, const float texel, const uint field, const float falloff = 0.8F) -> float {
    constexpr uint octaves = 7U;
    const float4 sums = fold(Steps<octaves>(), float4(0.0F), [&](const uint octave, const float4 held) {
        const float finer = metal::exp2(float(octave));
        const float weight = metal::exp2(-falloff * float(octave));
        const float seen = frequency_clamp(texel * finer / size);
        return held + float4(seen > 0.0F ? weight * seen * gradient_noise(point * finer / size, branch(field, octave)) : 0.0F, weight * weight, 0.0F, 0.0F);
    });
    return sums.x / (noise_deviation * metal::sqrt(sums.y));
}

static inline auto tide_mark(const float distance, const float width) -> float { return metal::exp(-metal::abs(distance) / width); }

static inline auto share_below(const float share, const float level, const float grains_per_texel) -> float {
    const float seen = frequency_clamp(grains_per_texel);
    const float width = metal::sqrt(1.0F - seen * seen + grains_per_texel * grains_per_texel);
    return share <= 0.0F ? 0.0F : share >= 1.0F ? 1.0F : normal_survival((level * seen - normal_quantile(share)) / metal::max(width, FLT_EPSILON));
}

// --- [MARKS]

template <typename Filling, typename Mark>
static inline auto boolean_coverage(const Boolean_model law, const float2 point, const float texel, const uint field, const Filling filling, const Mark mark) -> float {
    const auto painted = [&](const float held, const Boolean_element<2> element) {
        return metal::max(held, mark(float2(element.local[0].value, element.local[1].value) * element.radius, element.radius, element.draw));
    };
    const auto merged = [&](const float held, const float drawn, const Boolean_level level) {
        return held + (1.0F - held) * (drawn * level.seen + with<&Boolean_level::share>(level, level.share * filling(level.radius)).covered().value);
    };
    return boolean_fold<2>(law, point, metal::float2x2(texel), field, 0.0F, painted, merged);
}

static inline auto specks(const Boolean_model law, const float2 point, const float texel, const uint field) -> float {
    constexpr float middle = 0.69F;
    constexpr float2 lobes(0.3F, 0.15F);
    const auto filling = [&](const float) { return middle * middle * (1.0F + 0.5F * metal::length_squared(lobes)); };
    return boolean_coverage(law, point, texel, field, filling, [&](const float2 offset, const float radius, const float4 drawn) {
        const float angle = metal::precise::atan2(offset.y, offset.x) + math_tau * drawn.y;
        const float outline = 1.0F + metal::dot(lobes, metal::cos(float2(2.0F * angle, 5.0F * angle + math_tau * drawn.z)));
        return shape_coverage(metal::length(offset) - middle * radius * outline, texel);
    });
}

static inline auto hairs(const Boolean_model law, const float2 point, const float texel, const uint field, const float thickness) -> float {
    const auto filling = [&](const float radius) { return metal::saturate(M_1_PI_F * thickness / radius); };
    return boolean_coverage(law, point, texel, field, filling, [&](const float2 offset, const float radius, const float4 drawn) {
        const float2 along = rotation(math_tau * drawn.y) * offset;
        const float bend = (2.0F * drawn.z - 1.0F) / radius;
        const float distance = metal::abs(along.y - bend * along.x * along.x * (1.0F + along.x / radius)) * metal::rsqrt(1.0F + 4.0F * bend * bend * along.x * along.x);
        return drawn.w * outline_coverage(distance, thickness, texel) * shape_coverage(metal::abs(along.x) - radius, texel);
    });
}

#endif
