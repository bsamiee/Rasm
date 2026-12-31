#pragma once

#include "data/parameters/parameter.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"

#include "layers.h"
#include "lobes.h"
#include "properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) shading_surface_fiber {
    float roughness PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Spread of light along the fiber: filament silk low, scaled wool high") USUAL(0.15F, 0.6F);
    float spread PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Spread of light around the fiber, a clean cylinder low and a crushed or pithy one high") USUAL(0.2F, 0.7F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Refractive index") USUAL(1.46F, 1.64F);
    float tilt PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Lean of the scales, open toward the tip above 0. Human hair 0.035, spun filament 0") USUAL(0.0F, 0.07F);
} shading_surface_fiber;

static_assert(sizeof(shading_surface_fiber) == 16U && alignof(shading_surface_fiber) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET(shading_surface_fiber, hair) = {.roughness = 0.3F, .spread = 0.3F, .ior = 1.55F, .tilt = 0.035F};

#ifdef __METAL_VERSION__

namespace graphics::shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Fiber {
    shading_surface_fiber optics;
    float3 absorption;
    float3 axis;
    float3 normal;
    float4 metamerism = float4(0.0F);
    shading_fluorescence glow = {};

    static auto of(const shading_surface_fiber optics, const shading_surface_properties& surface, const float3 axis, const float3 normal) -> Fiber {
        return {optics, absorbing(surface.base.rgb * surface.base.a, optics.spread), axis, normal, surface.metamerism, glow_of(surface)};
    }

    static auto absorbing(const float3 color, const float spread) -> float3 {
        const float crossed = fold(Steps<sizeof(absorption_fit) / sizeof(float)>(), 0.0F, [&](const uint power, const float held) { return held * spread + absorption_fit[power]; });
        const float3 depth = metal::log(metal::max(color, FLT_MIN)) / crossed;
        return depth * depth;
    }

    static auto pigmented(const float eumelanin, const float pheomelanin) -> float3 { return melanin_absorption * float2(eumelanin, pheomelanin); }

    [[gnu::always_inline]] auto operator()(const Shading_context& context) const {
        return by_reference([&]() __attribute__((always_inline)) -> Lobes {
            const float ior = optics.ior / context.ior;
            const auto axes = basis(axis, context.view);
            const float sine = metal::clamp(metal::dot(context.view, axes[2]), -1.0F, 1.0F);
            const float cosine = metal::sqrt((1.0F - sine) * (1.0F + sine));
            const float3 side = -axes[1];
            const float offset = metal::clamp(metal::dot(normal, side), -1.0F, 1.0F);
            const Scattering light = split(ior, sine, cosine, offset);
            float4 leaned;
            const float4 risen = metal::sincos(optics.tilt * (3.0F * orders - 2.0F), leaned);
            const float deviation = metal::dot(longitudinal_roughness_fit, float3(optics.roughness, optics.roughness * optics.roughness, metal::powr(optics.roughness, 20.0F)));
            const float turning = metal::dot(azimuthal_roughness_fit, float3(optics.spread, optics.spread * optics.spread, metal::powr(optics.spread, 22.0F)));
            const float variance = deviation * deviation + metal::dot(axes[2], context.variance * axes[2]);
            const float azimuthal = metal::dot(side, context.variance * side);
            return {
                .frame = metal::float3x3(axes[2], side, axes[0]),
                .shares = light.shares,
                .sines = sine * leaned + cosine * risen,
                .cosines = metal::abs(cosine * leaned - sine * risen),
                .variances = variance * float4(1.0F, 0.25F, 4.0F, 4.0F),
                .headings = light.headings,
                .turning = M_PI_F * M_PI_F * M_PI_F / 24.0F * turning * turning + azimuthal,
                .outgoing = {.mirrored = light.shares * float4(1.0F)},
                .metamerism = metamerism,
                .glow = glow,
            };
        });
    }

    template <typename Around, typename Count>
    auto lit(const Shading_context& context, const Around& around, const Count& count) const -> Seen_light {
        const auto lobes = (*this)(context);
        constexpr uint samples = 4U;
        const float ior = optics.ior / context.ior;
        const auto accumulated = [&](const uint sample, const metal::float2x3 sum) {
            const float offset = (float(sample) + 0.5F) / float(samples);
            const auto light = split(ior, 0.0F, 1.0F, offset);
            return sum + metal::float2x3(light.shares * float4(1.0F), light.shares * float4(-metal::cos(light.headings.xyz), 0.0F));
        };
        const auto mean = fold(Steps<samples>(), metal::float2x3(float3(0.0F), float3(0.0F)), accumulated) * (1.0F / float(samples));
        const float3 forward = mean[1] * metal::exp(-0.5F * lobes.turning);
        const float3 extinction = 1.0F - forward;
        const auto passed = [&](const float3 way) { return metal::exp(-count(way) * extinction); };
        const float3 albedo = metal::select(metal::saturate(safe_div(mean[0] - forward, extinction)), float3(1.0F), absorption == 0.0F);
        return lobes.lit(around, passed, albedo);
    }

private:
    static constexpr constant float4 orders = float4(0.0F, 1.0F, 2.0F, 2.0F);
    static constexpr constant float3 longitudinal_roughness_fit = float3(0.726F, 0.812F, 3.7F);
    static constexpr constant float3 azimuthal_roughness_fit = float3(0.265F, 1.194F, 5.372F);
    static constexpr constant float absorption_fit[] = {0.245F, 5.574F, -10.73F, 2.532F, -0.215F, 5.969F};
    static constexpr constant metal::float2x3 melanin_absorption = metal::float2x3(float3(0.419F, 0.697F, 1.37F), float3(0.187F, 0.4F, 1.05F));

    struct Scattering {
        metal::float4x3 shares;
        float4 headings;
    };

    auto split(const float ior, const float sine, const float cosine, const float offset) const -> Scattering {
        const float bent = metal::clamp(offset * cosine * metal::rsqrt(metal::max(ior * ior - sine * sine, FLT_EPSILON)), -1.0F, 1.0F);
        const float inside = safe_div(metal::sqrt((1.0F - bent) * (1.0F + bent)), refraction_cosine(cosine, ior));
        const float mirrored = dielectric_fresnel(cosine * metal::sqrt(1.0F - offset * offset), ior);
        const float3 passed = metal::exp(-2.0F * inside * absorption);
        const float3 crossed = (1.0F - mirrored) * (1.0F - mirrored) * passed;
        const float3 returned = mirrored * passed;
        return {
            metal::float4x3(float3(mirrored), crossed, crossed * returned, safe_div(crossed, 1.0F - returned) * returned * returned),
            2.0F * (metal::asin(offset) - orders * metal::asin(bent)) + M_PI_F * orders
        };
    }

    struct Lobes {
        metal::float3x3 frame;
        metal::float4x3 shares;
        float4 sines;
        float4 cosines;
        float4 variances;
        float4 headings;
        float turning MEANING("Variance light gains in its turn around the fiber");
        Energy outgoing;
        float4 metamerism;
        shading_fluorescence glow;

        auto normal() const -> float3 { return frame[2]; }

        auto evaluate(const float3 toward, const float radius = 0.0F) const -> Bsdf_value {
            const float3 light = toward * frame;
            const float side = metal::length_squared(light.yz);
            const float4 turns = nearest_turn(metal::precise::atan2(light.y, light.z) - headings);
            const auto received = [&](const float variance) {
                const float width = logistic_width(variance / metal::max(side, FLT_EPSILON));
                const float4 slopes = metal::cosh(turns / width);
                const float4 around(1.0F / (width * metal::precise::tanh(M_PI_F / width) * (2.0F * slopes.xyz * slopes.xyz)), 1.0F / math_tau);
                return shares * (along(light.x, variance * side) * around);
            };
            const float3 sharp = received(0.0F);
            return {radius > 0.0F ? received(0.25F * radius * radius) : sharp, luminance(sharp)};
        }

        MEANING("Mean over a run of directions: by its spread along the fiber, and summed in closed form around it") auto evaluate(const Directions_run run) const -> float3 {
            constexpr float evened = 0.35F;
            constexpr float narrowest = 1.0e-3F;
            const auto placed = [&](const float3 toward) {
                const float3 light = toward * frame;
                return float2(light.x, metal::precise::atan2(light.y, light.z));
            };
            const float2 middle = placed(run.middle);
            const auto beside = [&](const float3 toward) {
                const float2 place = placed(toward);
                return float2(place.x, nearest_turn(place.y - middle.y));
            };
            const float2 from = beside(run.from);
            const float2 to = beside(run.to);
            const float sagging = middle.x - 0.5F * (from.x + to.x);
            const float leaning = to.x - from.x;
            const float spread = evened * evened * run.rise * run.rise + leaning * leaning / 12.0F + 4.0F / 45.0F * sagging * sagging;

            const float width = logistic_width();
            const float half_turn = metal::max(0.5F * metal::abs(to.y - from.y), narrowest);
            const float4 turns = nearest_turn(middle.y + 0.5F * (from.y + to.y) - headings);
            const float4 passed = metal::precise::tanh((turns + half_turn) / width) - metal::precise::tanh((turns - half_turn) / width);
            const float4 around(passed.xyz / (4.0F * half_turn * metal::precise::tanh(M_PI_F / width)), 1.0F / math_tau);
            return shares * (along(middle.x - sagging / 3.0F, spread) * around);
        }

        auto sample(const float3 random) const -> float3 {
            const float4 weights(luminance(shares[0]), luminance(shares[1]), luminance(shares[2]), luminance(shares[3]));
            const float3 cumulative_weights = weights.x + float3(0.0F, weights.y, weights.y + weights.z);
            const float weighted_draw = random.x * (cumulative_weights.z + weights.w);
            const uint lobe = uint(weighted_draw >= cumulative_weights.x) + uint(weighted_draw >= cumulative_weights.y) + uint(weighted_draw >= cumulative_weights.z);
            const float fraction = safe_div(weighted_draw - float4(0.0F, cumulative_weights)[lobe], weights[lobe], 0.5F);

            const float variance = variances[lobe];
            const float lean = 1.0F + variance * metal::log(metal::max(random.y, FLT_EPSILON) + (1.0F - random.y) * metal::exp(-2.0F / variance));
            const float sine = cosines[lobe] * metal::sqrt(metal::max(1.0F - lean * lean, 0.0F)) * metal::cospi(2.0F * random.z) - sines[lobe] * lean;
            const float width = logistic_width();
            const float logistic_draw = metal::clamp(2.0F * fraction - 1.0F, FLT_EPSILON - 1.0F, 1.0F - FLT_EPSILON);
            const float turn = lobe < 3U ? width * metal::atanh(logistic_draw * metal::precise::tanh(M_PI_F / width)) : M_PI_F * logistic_draw;
            const float2 heading = metal::sqrt(metal::max(1.0F - sine * sine, 0.0F)) * bearing(headings[lobe] + turn);
            return frame * float3(sine, heading.y, heading.x);
        }

        template <typename Around>
        auto lit(const Around& around) const -> Seen_light {
            return lit(around, [](const float3) { return float3(1.0F); }, float3(0.0F));
        }

        template <typename Around, typename Passed>
        auto lit(const Around& around, const Passed& passed, const float3 albedo) const -> Seen_light {
            struct Look {
                float3 radiance;
                float3 through;
                float3 incident;
            };

            const float nearer = metal::precise::tanh(0.5F * M_PI_F / logistic_width());
            const float front = 0.5F + 0.5F * nearer * nearer;
            const auto look = [&](const Look& sum, const Mirror_lobe& lobe, const float3 share) {
                const float3 through = passed(lobe.axis);
                const float3 light = contribution(share, [&] { return around.arriving(lobe); });
                return Look{sum.radiance + light * through, sum.through + share * through, sum.incident + light};
            };
            const auto side = [&](const float sign) { return Mirror_lobe::lambertian(sign * normal()); };
            const float3 ring = 0.5F * (shares * float4(float3(1.0F - front), 1.0F));
            const Look sides = look(look(Look{}, side(1.0F), ring), side(-1.0F), ring);
            const Look direct = fold(Steps<3U>(), sides, [&](const uint order, const Look sum) { return look(sum, blob(order, nearer), front * shares[int(order)]); });
            const float3 scattered = albedo * metal::fdim(outgoing.mirrored, direct.through);
            const Look diffuse = metal::any(scattered > 0.0F) ? fold(Steps<4U>(),
                                                                    Look{},
                                                                    [&](const uint index, const Look sum) {
                                                                        const float2 across = (index & 1U) != 0U ? float2(0.0F, 2.0F - float(index)) : float2(1.0F - float(index), 0.0F);
                                                                        return look(sum, Mirror_lobe::lambertian(frame * float3(-sines[1], cosines[1] * across)), float3(0.25F));
                                                                    })
                                                              : Look{};
            const float3 escape = 1.0F - albedo + albedo * diffuse.through;
            const float3 returned = scattered * safe_div(diffuse.radiance, escape, diffuse.incident);
            const float spread = variances[0] / metal::max(luminance(escape), FLT_EPSILON);
            const auto response = [&](const Directions_run run) {
                const float3 through = passed(run.middle);
                const float density = along(metal::dot(run.middle, frame[0]), sines[1], cosines[1], variances[1] + spread) / math_tau;
                return through * evaluate(run) + scattered * density * safe_div(through, escape, float3(1.0F));
            };
            const float fineness = 1.0F / (3.0F * metal::min3(variances[1], turning, 1.0F / 24.0F));
            const float3 shone = around.gathered(Axial_response{frame[0], metal::sqrt(variances[1]), fineness, response, metamerism});
            const auto excited = [&](const Mirror_lobe lobe) { return passed(lobe.axis).b * around.received(lobe, cosine_response(float3(0.0F)), glow).glow; };
            return {direct.radiance + returned + shone + (glow.yield > 0.0F ? 0.5F * (1.0F - shares[0]) * (excited(side(1.0F)) + excited(side(-1.0F))) : float3(0.0F)), float3(0.0F)};
        }

    private:
        auto logistic_width(const float variance = 0.0F) const -> float { return 2.0F * M_1_PI_F * metal::sqrt(3.0F * (turning + variance)); }

        template <typename Angle>
        static auto nearest_turn(const Angle angle) -> Angle {
            return angle - math_tau * metal::rint(angle / math_tau);
        }

        template <typename T>
        static auto along(const float projection, const T lobe_sines, const T lobe_cosines, const T variance) -> T {
            const float sine = metal::clamp(projection, -1.0F, 1.0F);
            const T across = lobe_cosines * metal::sqrt((1.0F - sine) * (1.0F + sine)) / variance;
            return metal::exp(across - (lobe_sines * sine + 1.0F) / variance) * scaled_bessel(across) / (variance * -expm1(-2.0F / variance));
        }

        MEANING("Share of each lobe by the sine along the fiber, over light whose sine has that variance") auto along(const float projection, const float spread = 0.0F) const -> float4 {
            return along(projection, sines, cosines, variances + spread);
        }

        MEANING("One of its three lobes as a room lights it, with half its light as near the middle") auto blob(const uint order, const float nearer) const -> Mirror_lobe {
            constexpr float normal_quartile = 0.6744898F;
            const float3 middle = frame * float3(-sines[order], cosines[order] * bearing(headings[order]).yx);
            const float area = normal_quartile * metal::sqrt(variances[order]) * logistic_width() * metal::atanh(0.5F * nearer) * cosines[order];
            const float width = metal::clamp(Mirror_lobe::width_over_quartile * metal::sqrt(area), Mirror_lobe::narrowest, 1.0F);
            return {.axis = middle, .normal = middle, .along = width, .across = width};
        }

        template <typename T>
        static auto scaled_bessel(const T argument) -> T {
            const T squared = argument * argument;
            return 0.5F * (1.0F + metal::exp(-2.0F * argument)) * metal::rsqrt(metal::sqrt(1.0F + 0.25F * squared)) * (1.0F + 0.24273F * squared) / (1.0F + 0.43023F * squared);
        }
    };
};

}

#endif
