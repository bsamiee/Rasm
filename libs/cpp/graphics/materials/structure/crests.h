#pragma once

#include "data/parameters/parameter.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "constituents.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "roughness.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 1.0F) SUBJECT(relief) material_crests {
    float wavelength PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Distance between crests along the way that formed them, 0 for none") USUAL(0.03F, 30.0F) SUBJECT(pattern) PER_SURFACE;
    float steepness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of a crest over that distance, falling to 0 where crests die out") USUAL(0.04F, 0.25F) SUBJECT(relief);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Way the wind, the water or the flow ran where it follows no drawing") SUBJECT(pattern) PER_SURFACE;
    float compression PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "How far crests close up where a drawn way climbs faster than the ground runs, from their own distance with new ones between at 0 to as many as before in less room at 1") SUBJECT(pattern);
    material_guide way PARAMETER(parameter_unit_meter,
        -INFINITY,
        INFINITY,
        "Distance the wind, the water, the flow or the rake had come by each place. Crests stand on its level lines, so the distance from a drawn line lays them beside it and the distance along one "
        "lays them across") SUBJECT(pattern);
    float run PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Mean length of a crest over the wavelength before it ends on its neighbor, 0 for crests that never end, as the teeth of a rake draw them")
        USUAL(2.0F, 20.0F) SUBJECT(pattern) PER_SURFACE;
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of half a turn the crests spread over") USUAL(0.05F, 0.5F) SUBJECT(pattern) PER_SURFACE;
    float sharpness PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Brink over a flat trough at 1, sand at 0.5, straight flanks at 0, round ropes with creases between them at -1") SUBJECT(relief);
    float repose PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Steepest slope of the lee flank, which crests crowded together keep by standing lower. 0 where both flanks are alike") USUAL(0.5F, 0.6F)
        SUBJECT(relief);
    float flows PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the tongues that ran down the lee flank over the height of the crest, most of it halfway down") USUAL(0.0F, 0.15F)
        SUBJECT(relief);
    float tongue PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between those tongues along the crest") USUAL(0.01F, 0.5F) SUBJECT(pattern) PER_SURFACE;
    float sorting PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Change of the logarithm of tone at a crest, where its coarse grains gather") USUAL(-0.3F, 0.3F) SUBJECT(color);
    float depth PARAMETER(
        parameter_unit_meter, 0.0F, 100.0F, "Loose matter formed into crests, at most what the surface holds, 0 for all of it. Low ground fills first and high ground is bare where it ran out")
        USUAL(0.0F, 0.05F) SUBJECT(relief);
    float hiding PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light turned back per meter of that matter, 0 where the surface shows its color already") USUAL(5000.0F, 100000.0F)
        SUBJECT(color);
    uint32_t seed SEED("Draw of the crests");
#ifdef __METAL_VERSION__
    auto height() const -> float { return wavelength * steepness; }

    auto active() const -> bool { return height() > 0.0F; }

    auto spacings() const -> metal::array<shading_pattern_steps, 1> { return {{way.field != 0U ? shading_pattern_steps{} : grid_steps(float2(wavelength, 0.0F), direction)}}; }

    auto operator()(const Surface_location& at, const Pattern_period period = {}) const -> Dual<2>;

private:
    struct Crest {
        Dual<2> level MEANING("Height over the foot of a crest, over the height stated");
        Dual<2> laid MEANING("Matter lying there, over the height stated");
        Dual<2> covered;
    };

    struct Shape {
        float lee;
        float sharpness;
        float top MEANING("Share of its flanks matter covers, down from the brink");

        struct Flank {
            float trough;
            float run;
            float climb;
            float start;
        };

        auto flank(const float x) const -> Flank {
            const float trough = metal::floor(x + lee);
            const float wide = x < trough ? -lee : 1.0F - lee;
            return {trough, wide, metal::max((x - trough) / wide + top - 1.0F, 0.0F), 1.0F + sharpness - 2.0F * sharpness * top};
        }

        auto feature() const -> float { return lee * top; }

        auto integral(const float x) const -> float4 {
            const Flank side = flank(x);
            const float a = side.start;
            const float b = sharpness;
            const auto filled = [&](const float p) { return p * p * float2(a / 2.0F + b * p / 3.0F, p * (a * a / 3.0F + p * (a * b / 2.0F + b * b * p / 5.0F))); };
            return float4(side.trough * filled(top) + side.run * filled(side.climb), side.climb * (a + b * side.climb), side.climb > 0.0F ? (a + 2.0F * b * side.climb) / side.run : 0.0F);
        }

        auto steepness(const float x) const -> float {
            const Flank side = flank(x);
            const float a = side.start;
            const float b = sharpness;
            const auto climbed = [&](const float p) { return p * (a * a + p * (2.0F * a * b + p * (4.0F * b * b / 3.0F))); };
            return side.trough * climbed(top) / (lee * (1.0F - lee)) + climbed(side.climb) / side.run;
        }

        auto bend(const float x) const -> float {
            const Flank side = flank(x);
            return side.climb > 0.0F ? 2.0F * sharpness / (side.run * side.run) : 0.0F;
        }
    };

    auto coherence() const -> float;
    auto reached(const float supply) const -> float;
    auto traveled(const Surface_location& at, const Pattern_period period, const float2 pitch) const -> Dual<2>;
    auto formed(const Surface_location at, const Pattern_period period, const Dual<2> supply) const -> Crest;

public:
#endif
    STAGE
} material_crests;

static_assert(sizeof(material_crests) == 128U && alignof(material_crests) == 8U && __builtin_offsetof(material_crests, way) == 16U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PATTERN]

inline auto material_crests::coherence() const -> float {
    constexpr float widest = 8.0F;
    constexpr float tapering = 8.887870F;
    const float level = sinc(spread);
    const float mean = sinc(0.5F * spread);
    const float2 turning = 0.5F * math_tau * math_tau * float2(1.0F + level - 2.0F * mean * mean, 1.0F - level);
    const float left = metal::length(float2(turning.x - turning.y, safe_div(4.0F * math_tau, run))) - turning.x - turning.y;
    return metal::sqrt(tapering / metal::max(left, tapering / (widest * widest)));
}

inline auto material_crests::traveled(const Surface_location& at, const Pattern_period period, const float2 pitch) const -> Dual<2> {
    const auto straight = [&] {
        const float2 wave = metal::transpose(repeating(spacings()[0], period).stated)[0] / wavelength;
        return Dual<2>(metal::dot(wave, at.point.xy), wave * pitch);
    };
    const auto drawn = [&] {
        const float span = metal::max(at.footprint(), finest_relief);
        const Dual<2> come = way(with<&Surface_location::dx, &Surface_location::dy, &Surface_location::curvature>(at, float3(span, 0.0F, 0.0F), float3(0.0F, span, 0.0F), metal::float3x3(0.0F)));
        return come.pulled_back(Dual<2>::diagonal(pitch / span)) * (1.0F / wavelength);
    };
    const Dual<2> crests = way.field != 0U ? drawn() : straight();
    return crests - metal::rint(crests.value);
}

inline auto material_crests::reached(const float supply) const -> float {
    const float whole = 0.5F - sharpness / 6.0F;
    const auto scarce = [&] {
        return fold(Steps<2U>(), metal::powr(supply / whole, 0.5F + metal::min(sharpness, 0.0F) / 6.0F), [&](const uint, const float top) {
            const float beyond = top * top * (0.5F * (1.0F + sharpness) - 2.0F / 3.0F * sharpness * top) - supply;
            return metal::saturate(top - safe_div(beyond, top * (1.0F + sharpness - 2.0F * sharpness * top)));
        });
    };
    return supply < whole ? scarce() : 1.0F;
}

[[gnu::always_inline]] inline auto material_crests::formed(const Surface_location at, const Pattern_period period, const Dual<2> supply) const -> Crest {
    return by_reference([&]() __attribute__((always_inline)) -> Crest {
        constexpr uint impulses = 3U;
        const Lattice_repeat cell = Lattice_repeat::fitted(period, float2(wavelength * coherence()));
        const auto place = placed(in_plane(at) * (1.0F / cell.pitch), seed).tiled(int2(cell.count));
        const auto local = place.local_place();
        const float2 unit = wavelength / cell.pitch;
        const Dual<2> passed = traveled(at, period, cell.pitch);
        const auto course = gradient(passed.without_unresolved_variance());
        const Dual<2> pace = length(course * unit);
        const auto kept = course * (pace.value > 0.0F ? powr(pace, compression - 1.0F) : Dual<2>(1.0F));
        const float seen = frequency_clamp(metal::length(local.across(passed)));
        const auto strayed = [&]() __attribute__((always_inline)) {
            const auto wave = splatted<2>(Dual_vector<2, 2>{}, local, Steps<impulses>(), [&](const Dual_vector<2, 2> sum, const Impulse<2>& packet) {
                const float2 draw = unit_draws(pcg(packet.words)).xy;
                const float2 heading = bearing(M_PI_F * spread * (draw.x - 0.5F));
                const auto offset = Dual_vector<2, 2>::variables(packet.delta);
                const Dual<2> phase = 2.0F * (dot(kept, offset.turned<2>(float2(heading.x, -heading.y))) - dot(course, offset) + draw.y);
                const float2 circle(metal::cospi(phase.value), metal::sinpi(phase.value));
                const float2 rate = M_PI_F * float2(-circle.y, circle.x);
                return sum + Dual_vector<2, 2>::made([&](const int part) __attribute__((always_inline)) {
                    return packet.window * phase.mapped(circle[part], rate[part], -M_PI_F * M_PI_F * circle[part]);
                });
            });
            return turn(wave[0], wave[1]);
        };
        const Dual<2> phase = run * seen > 0.0F ? passed + strayed() : passed;
        const Dual<2> sure = phase.without_unresolved_variance();
        const Dual<2> crowding = length(gradient(sure) * unit);
        const Dual<2> eased = crowding.value > 1.0F ? 1.0F / crowding : Dual<2>(1.0F);
        const float lee = metal::clamp(safe_div(steepness * (1.0F + metal::abs(sharpness)), metal::tan(repose), 0.5F), 0x1p-6F, 0.5F);
        const Shape ridge{lee, sharpness, reached(supply.value / eased.value)};
        const auto side = ridge.flank(phase.value);
        const Dual<2> up = (sure - side.trough) * (1.0F / side.run);
        const auto slid = [&] {
            constexpr float carried = 8.0F / 15.0F;
            const float2 across = kept.value();
            const Dual<2> beyond = (side.trough + side.run - sure) * safe_div(1.0F, metal::length_squared(across));
            const auto brink = Dual_vector<2, 2>::made([&](const int axis) { return local.at[axis] + beyond * across[axis]; });
            const Dual<2> lobes = gradient_noise(branch(seed, impulses))(local.moved(brink).scaled(cell.pitch / tongue)) * flows;
            const Dual<2> middle = (up + ridge.top - 1.0F) * safe_div(1.0F, ridge.top);
            const Dual<2> shown = side.run < 0.0F && side.climb > 0.0F ? lobes.without_unresolved_variance() * (4.0F * middle * (1.0F - middle)) : Dual<2>();
            const float share = carried * ridge.feature();
            return shown + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), lobes.variance * share, lobes.slope_covariance * share);
        };
        const auto outward = [&](const Dual<2>& held) { return composed<2>(held, place.at); };
        const Dual<2> climbed = local.averaged(Profile<Shape>{ridge}, with<&Dual<2>::variance>(phase, phase.variance + 0.25F * (1.0F - seen)));
        const Dual<2> level = outward((flows * tongue > 0.0F ? climbed + slid() : climbed) * eased);
        const Dual<2> covered = ridge.top < 1.0F ? mix(Dual<2>(ridge.top), shape_coverage(outward(1.0F - ridge.top - up)), seen) : Dual<2>(1.0F);
        const Dual<2> beyond = supply - outward(eased) * ridge.integral(1.0F).x;
        return {level, max(level + beyond * (covered * safe_div(1.0F, ridge.top)), 0.0F), covered};
    });
}

inline auto material_crests::operator()(const Surface_location& at, const Pattern_period period) const -> Dual<2> { return active() ? formed(at, period, 1.0F).level : Dual<2>(); }

// --- [LOOSE_MATTER]

[[gnu::always_inline]] inline auto material_crests::operator()(const Surface_state held) const -> Surface_state {
    constexpr float lowest = 0x1p-20F;
    const auto& around = held.surroundings;
    const auto drifted = [&]() __attribute__((always_inline)) -> Surface_state {
        const Dual<2> moved = depth > 0.0F ? min(around.loose, depth) : around.loose;
        const Dual<2> left = depth > 0.0F ? max(around.loose - depth, 0.0F) : Dual<2>();
        const Dual<2> low = -local_relief(held, 0.5F * wavelength);
        const float bare = 1.0F - positive_share(moved + low).value + positive_share(low - moved).value;
        const Dual<2> under = with<&Dual<2>::variance, &Dual<2>::slope_covariance>(held.coat - moved, held.height.variance * bare, held.height.slope_covariance * bare);
        const float tallest = metal::max(height(), lowest);
        const Crest crest = formed(held.site, held.period, (positive_part(moved + low) - positive_part(low - moved)).without_unresolved_variance() * (1.0F / tallest));
        const Dual<2> laid = crest.laid * tallest;
        const Dual<2> top = under + laid;
        const float covered = left.value > 0.0F ? 1.0F : crest.covered.value;
        const bool shown = hiding > 0.0F;
        const auto grains = shown ? with<&shading_surface_properties::diffuse_roughness>(dielectric_surface(float3(around.matter), 1.0F), 1.0F) : held.surface;
        const float hidden = shown ? -expm1(-safe_div((left + laid).value, covered) * hiding) : 1.0F;
        return held.replaced(recolored(grains, grains.base.rgb * metal::exp(sorting * crest.level.value)), covered * hidden, held.constituent + uint(shown), held.pores, shown ? 1.0F : held.color_ior)
            .with<&Surface_state::surroundings, &Surface_state::height, &Surface_state::coat>(
                with<&Surface_surroundings::loose>(around, left + laid), mix(held.height, top, Dual<2>(covered * hidden)), top);
    };
    return wavelength > 0.0F && around.loose.value > 0.0F ? drifted() : held;
}

#endif
