#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

namespace graphics::shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Flakes {
    float2 density = float2(0.0F);
    float2 roughness = float2(0.0F);
    float coarse = 0.0F;

    static auto of(const float density, const float roughness) -> Flakes { return {float2(density, 0.0F), float2(roughness, 0.0F)}; }

    auto thinned(const float share) const -> Flakes { return with<&Flakes::density>(*this, density * share); }

    auto mixed(const Flakes other, const float share) const -> Flakes { return thinned(1.0F - share).joined(other.thinned(share), float2(1.0F - share, share)); }

    auto added(const Flakes other) const -> Flakes { return joined(other, float2(density.x + density.y, other.density.x + other.density.y)); }

    auto joined(const Flakes other, const float2 weights) const -> Flakes {
        const float4 count(density, other.density);
        const float4 given = weights.xxyy * float4(1.0F - coarse, coarse, 1.0F - other.coarse, other.coarse);
        const bool4 stands = count > 0.0F && given > 0.0F;
        const float4 brightness = metal::log2(metal::select(float4(1.0F), given / count, stands));
        const float2 high = metal::max(metal::select(float2(-FLT_MAX), brightness.xy, stands.xy), metal::select(float2(-FLT_MAX), brightness.zw, stands.zw));
        const float2 low = metal::min(metal::select(float2(FLT_MAX), brightness.xy, stands.xy), metal::select(float2(FLT_MAX), brightness.zw, stands.zw));
        const bool4 bright = stands && brightness > 0.5F * metal::max(high.x, high.y) + 0.5F * metal::min(low.x, low.y);
        const float4 widths = float4(roughness, other.roughness);
        const auto kind = [&](const bool4 chosen) {
            const float4 light = metal::select(float4(0.0F), given, chosen);
            const float whole = metal::dot(light, float4(1.0F));
            const float flicker = metal::dot(light, metal::select(float4(0.0F), light / count, chosen));
            return float3(safe_div(whole * whole, flicker), metal::sqrt(safe_div(metal::dot(light, widths * widths), whole)), whole);
        };
        const float3 fine = kind(stands && !bright);
        const float3 rare = kind(bright);
        return {float2(fine.x, rare.x), float2(fine.y, rare.y), safe_div(rare.z, fine.z + rare.z)};
    }
};

struct Glints {
    float2 place = float2(0.0F);
    metal::float2x2 footprint = metal::float2x2(0.0F);
    Flakes flakes = {};

    static constexpr constant float finest = 0x1p-10F;
    static constexpr constant int orientations = 8;

    auto operator()(const float distribution, const float3 half_vector, const float radius) const -> float {
        const float fine = flashed(0U, distribution, half_vector, radius);
        return flakes.coarse > 0.0F ? metal::mix(fine, flashed(1U, distribution, half_vector, radius), flakes.coarse) : fine;
    }

    template <int N, typename Corner>
    static auto simplex(const metal::vec<float, N> part, const Corner corner) -> float {
        const auto cuts = [&] {
            if constexpr (N == 3) {
                return float3(metal::max3(part.x, part.y, part.z), metal::median3(part.x, part.y, part.z), metal::min3(part.x, part.y, part.z));
            } else {
                const float2 upper = metal::max(part.xy, part.zw);
                const float2 lower = metal::min(part.xy, part.zw);
                const float2 middle(metal::min(upper.x, upper.y), metal::max(lower.x, lower.y));
                return float4(metal::max(upper.x, upper.y), metal::max(middle.x, middle.y), metal::min(middle.x, middle.y), metal::min(lower.x, lower.y));
            }
        }();
        const float initial = cuts.x < 1.0F ? corner(metal::vec<uint, N>(0U), 1.0F - cuts.x) : 0.0F;
        return fold(Steps<uint(N)>(), initial, [&](const uint index, const float sum) {
            const float share = cuts[index] - (index + 1U < uint(N) ? cuts[index + 1U] : 0.0F);
            return share > 0.0F ? sum + corner(metal::vec<uint, N>(part >= cuts[index]), share) : sum;
        });
    }

    [[gnu::noinline]] auto flashed(const uint kind, const float distribution, const float3 half_vector, const float radius) const -> float {
        const float area = metal::abs(wedge(footprint[0], footprint[1]));
        const auto flashing = [&] {
            const float grain = metal::max3(2.0F * flakes.roughness[kind] * flakes.roughness[kind], radius, finest);
            const float cosine = half_vector.z;
            const float chance = metal::min(distribution * cosine * cosine * (cosine * cosine) * grain * grain, 1.0F);
            const float expected = flakes.density[kind] * area * chance;
            const float2 slope = half_vector.xy / (cosine * grain);

            const auto counted = [&](const uint4 word, const float share) {
                const float mean = expected * share;
                const float empty = metal::exp(-mean);
                const float survival = exprel(-mean, empty);
                const float spread = metal::sqrt(3.0F * metal::fdim(survival, empty));
                const float2 draw = unit_draws(pcg(word)).xy;
                return float(draw.x < -expm1(-mean, empty)) * metal::fma(spread, 2.0F * draw.y - 1.0F, 1.0F) / survival;
            };
            const auto lattice = [&](const float3 scale, const float share) {
                const uint heading = scale.y > 0.0F ? uint(int(scale.z) & (orientations - 1)) : 0U;
                const float2 size = metal::exp2(float2(scale.x + scale.y, scale.x));
                const float4 position((heading != 0U ? place * rotation(float(heading) * M_PI_F / float(orientations)) : place) / size - 0.5F, slope);
                const uint4 cell = wrap_hash_cell<uint4>(metal::floor(position));
                const uint4 salt(shading_mixed_word(as_type<uint2>(scale.xy) ^ heading), kind, 0U);
                return simplex(metal::saturate(smootherstep(metal::fract(position))), [&](const uint4 step, const float weight) { return counted((cell + step) ^ salt, share * weight); });
            };

            const float2 squares = footprint[0] * footprint[0] + footprint[1] * footprint[1];
            const float2 lean(0.5F * (squares.x - squares.y), footprint[0].x * footprint[0].y + footprint[1].x * footprint[1].y);
            const float longest = metal::sqrt(0.5F * (squares.x + squares.y) + metal::length(lean));
            const float turn = metal::any(lean != 0.0F) ? 0.5F * M_1_PI_F * metal::precise::atan2(lean.y, lean.x) : 0.0F;
            const float3 scale(metal::log2(area / longest), metal::max(metal::log2(longest * longest / area), 0.0F), turn * float(orientations));
            const float3 below = metal::floor(scale);
            const float3 fraction = metal::saturate(smootherstep(scale - below));
            const float3 part(fraction.xy, below.y > 0.0F ? fraction.z : fraction.z * fraction.y);
            return safe_div(simplex(part, [&](const uint3 step, const float weight) { return lattice(below + float3(step), weight); }), expected, 1.0F);
        };
        return flakes.density[kind] * area > 0.0F && half_vector.z > finest ? flashing() : 1.0F;
    }
};

}

#endif
