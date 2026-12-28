#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "constituents.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 1.0F) material_crests {
    float wavelength PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Distance between crests along the way that formed them, 0 for none") USUAL(0.03F, 30.0F) SUBJECT(pattern) PER_PIECE;
    float steepness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of a crest over that distance, falling to 0 where crests die out") USUAL(0.04F, 0.25F) SUBJECT(relief);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Way the wind, the water or the flow ran where it follows no drawing") SUBJECT(pattern) PER_PIECE;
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
        USUAL(2.0F, 20.0F) SUBJECT(pattern) PER_PIECE;
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of half a turn the crests spread over") USUAL(0.05F, 0.5F) SUBJECT(pattern) PER_PIECE;
    float sharpness PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Brink over a flat trough at 1, sand at 0.5, straight flanks at 0, round ropes with creases between them at -1") SUBJECT(relief);
    float repose PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Steepest slope of the lee flank, which crests crowded together keep by standing lower. 0 where both flanks are alike") USUAL(0.5F, 0.6F)
        SUBJECT(relief);
    float flows PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the tongues that ran down the lee flank over the height of the crest, most of it halfway down") USUAL(0.0F, 0.15F)
        SUBJECT(relief);
    float tongue PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between those tongues along the crest") USUAL(0.01F, 0.5F) SUBJECT(pattern) PER_PIECE;
    float sorting PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Change of the logarithm of tone at a crest, where its coarse grains gather") USUAL(-0.3F, 0.3F) SUBJECT(color);
    float depth PARAMETER(
        parameter_unit_meter, 0.0F, 100.0F, "Loose matter formed into crests, at most what the surface holds, 0 for all of it. Low ground fills first and high ground is bare where it ran out")
        USUAL(0.0F, 0.05F) SUBJECT(relief);
    float hiding PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light turned back per meter of that matter, 0 where the surface shows its color already") USUAL(5000.0F, 100000.0F)
        SUBJECT(color);
    uint32_t seed SEED("Draw of the crests");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return wavelength * steepness > 0.0F; }

    auto height() const -> float { return wavelength * steepness; }

    auto operator()(const Surface_location at, const Pattern_period period = {}) const -> Dual<2>;

private:
    auto lee() const -> float;
    auto coherence() const -> float;
    auto reached(const float supply) const -> float;
    auto traveled(const Surface_location at, const Pattern_period period, const float2 pitch) const -> Dual<2>;
    auto formed(const Surface_location at, const Pattern_period period, const Dual<2> supply) const -> struct Crest_sample;

public:
#endif
    STAGE
} material_crests;

static_assert(sizeof(material_crests) == 128U && alignof(material_crests) == 8U && __builtin_offsetof(material_crests, way) == 16U);

#ifdef __METAL_VERSION__

struct Crest_sample {
    Dual<2> level MEANING("Height over the foot of a crest, over the height stated");
    Dual<2> laid MEANING("Matter lying there, over the height stated");
    Dual<2> covered;
};

struct Crest_profile {
    float lee;
    float sharpness;
    float foot;

    struct Flank {
        float trough;
        float run;
        float climb;
    };

    auto top() const -> float { return 1.0F - foot; }

    auto flank(const float x) const -> Flank {
        const float trough = metal::floor(x + lee);
        const float run = x < trough ? -lee : 1.0F - lee;
        return {trough, run, metal::max((x - trough) / run - foot, 0.0F)};
    }

    auto feature() const -> float { return lee * top(); }

    auto integral(const float x) const -> float4 {
        const auto [trough, run, climb] = flank(x);
        const float a = start();
        const float b = sharpness;
        const auto filled = [&](const float p) {
            const float square = p * p;
            return square * float2(a / 2.0F + b * p / 3.0F, p * (a * a / 3.0F + p * (a * b / 2.0F + b * b * p / 5.0F)));
        };
        const float2 sum = trough * filled(top()) + run * filled(climb);
        return float4(sum, climb * (a + b * climb), climb > 0.0F ? (a + 2.0F * b * climb) / run : 0.0F);
    }

    auto steepness(const float x) const -> float {
        const auto [trough, run, climb] = flank(x);
        const float a = start();
        const float b = sharpness;
        const auto climbed = [&](const float p) { return p * (a * a + p * (2.0F * a * b + p * (4.0F * b * b / 3.0F))); };
        return trough * climbed(top()) / (lee * (1.0F - lee)) + climbed(climb) / run;
    }

    auto bend(const float x) const -> float {
        const auto [trough, run, climb] = flank(x);
        return climb > 0.0F ? 2.0F * sharpness / (run * run) : 0.0F;
    }

    auto averaged(const float x, const Blur blur) const -> Response<float> {
        const Flank side = flank(x);
        const float run = side.run;
        const float p = side.climb;
        const float span = blur.width / metal::abs(run);
        const auto unbroken = [&] {
            const float b = sharpness;
            const float square = span * span;
            const float second = square * (1.0F / 12.0F + 2.0F * blur.shoulder);
            const float fourth = square * square * (1.0F / 80.0F + 3.0F * blur.shoulder);
            const float rate = start() + 2.0F * b * p;
            const float variance = second * rate * rate + b * b * (fourth - second * second);
            const float slope_variance = 4.0F * b * b * second / (run * run);
            return Response<float>{p * (start() + b * p) + b * second, rate / run, bend(x), variance, slope_variance, 2.0F * b * float2(safe_div(second, blur.width), square)};
        };
        return p > 0.0F && metal::min(p, top() - p) >= 1.5F * span ? unbroken() : Profile<Crest_profile>{*this}.averaged(x, blur);
    }

private:
    auto start() const -> float { return 1.0F - sharpness + 2.0F * sharpness * foot; }
};

struct Crest_cover {
    Crest_profile ridge;

    auto feature() const -> float { return ridge.feature(); }

    auto integral(const float x) const -> float4 {
        const auto [trough, run, climb] = ridge.flank(x);
        const float covered = trough * ridge.top() + run * climb;
        return float4(covered, covered, float(climb > 0.0F || ridge.foot <= 0.0F), 0.0F);
    }

    auto steepness(const float) const -> float { return 0.0F; }

    auto bend(const float) const -> float { return 0.0F; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SHAPE]

inline auto material_crests::lee() const -> float { return metal::clamp(safe_div(steepness * (1.0F + metal::abs(sharpness)), metal::tan(repose), 0.5F), 0x1p-6F, 0.5F); }

inline auto material_crests::reached(const float supply) const -> float {
    const float whole = 0.5F - sharpness / 6.0F;
    const float held = metal::min(supply, whole);
    const float first = metal::powr(held / whole, (3.0F + metal::min(sharpness, 0.0F)) / 6.0F);
    return fold(Steps<3U>(), first, [&](const uint, const float width) {
        const float beyond = width * width * (0.5F * (1.0F + sharpness) - 2.0F / 3.0F * sharpness * width) - held;
        return metal::saturate(width - safe_div(beyond, width * (1.0F + sharpness - 2.0F * sharpness * width)));
    });
}

// --- [PATTERN]

inline auto material_crests::coherence() const -> float {
    constexpr float widest = 8.0F;
    constexpr float tapering = 8.887870F;
    const auto ended = [&] {
        const float level = sinc(spread);
        const float mean = sinc(0.5F * spread);
        const float2 turning = 0.5F * math_tau * math_tau * float2(1.0F + level - 2.0F * mean * mean, 1.0F - level);
        const float left = metal::length(float2(turning.x - turning.y, 4.0F * math_tau / run)) - turning.x - turning.y;
        return metal::sqrt(tapering / metal::max(left, tapering / (widest * widest)));
    };
    return run > 0.0F ? ended() : 1.0F;
}

inline auto material_crests::traveled(const Surface_location at, const Pattern_period period, const float2 pitch) const -> Dual<2> {
    const auto straight = [&] {
        const float2 wave = bearing(direction) / wavelength;
        const float2 whole = metal::select(wave, metal::rint(wave * period.length) / metal::max(period.length, FLT_MIN), period.length > 0.0F);
        const float2 held = metal::length(whole - wave) * wavelength <= period.stretch + 0x1p-20F ? whole : wave;
        return Dual<2>(metal::dot(held, at.point.xy), held * pitch);
    };
    const auto drawn = [&] {
        const float span = metal::max(at.footprint(), finest_relief);
        const Dual<2> come = way(Surface_location{at.point, float3(span, 0.0F, 0.0F), float3(0.0F, span, 0.0F)});
        return come.pulled_back(Dual<2>::diagonal(pitch / span)) * (1.0F / wavelength);
    };
    const Dual<2> crests = way.field != 0U ? drawn() : straight();
    return crests - metal::rint(crests.value);
}

[[gnu::always_inline]] inline auto material_crests::formed(const Surface_location at, const Pattern_period period, const Dual<2> supply) const -> Crest_sample {
    constexpr uint impulses = 3U;
    constexpr float carried = 8.0F / 15.0F;
    constexpr Lattice_kernel kernel = lattice_quadratures[1];
    constexpr float roughest = (0.5F + kernel.falloff / 2.0F) / kernel.width;
    const Lattice_repeat cell = Lattice_repeat::fitted(period, float2(wavelength * coherence()));
    const Dual_vector<2, 2> plane{{{plane_axis(at, float2(1.0F, 0.0F)), plane_axis(at, float2(0.0F, 1.0F))}}};
    const Place<2, 2, true, true> place{plane * (1.0F / cell.pitch), metal::float2x2(1.0F), int2(cell.count), seed, 0U};
    const auto local = place.local_place();
    const float2 unit = wavelength / cell.pitch;
    const Dual<2> passed = traveled(at, period, cell.pitch);
    const auto course = gradient(passed.without_unresolved_variance());
    const Dual<2> pace = length(course * unit);
    const auto kept = course * (pace.value > 0.0F ? powr(pace, compression - 1.0F) : Dual<2>(1.0F));
    const float seen = frequency_clamp(metal::length(local.across(passed)));
    const auto outward = [&](const Dual<2>& level) { return composed<2>(level, place.at); };
    const auto filled = [&](const Dual<2>& level, const Dual<2>& eased, const Dual<2>& covered, const Crest_profile ridge, const float held) -> Crest_sample {
        const Dual<2> height = outward(level * eased);
        const Dual<2> cover = outward(covered);
        return {height, max(height + (supply - outward(eased) * held) * (cover * safe_div(1.0F, ridge.top())), 0.0F), cover};
    };
    const auto near = [&]() __attribute__((always_inline)) -> Crest_sample {
        const auto strayed = [&]() __attribute__((always_inline)) {
            const auto wave = splatted<2>(Dual_vector<2, 2>{}, local, Steps<impulses>(), [&](const Dual_vector<2, 2> sum, const Impulse<2> packet) __attribute__((always_inline)) {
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
        const Dual<2> phase = run > 0.0F ? passed + strayed() : passed;
        const Dual<2> crowding = length(gradient(phase.without_unresolved_variance()) * unit);
        const Dual<2> eased = crowding.value > 1.0F ? 1.0F / crowding : Dual<2>(1.0F);
        const float held = metal::min(supply.value / eased.value, 0.5F - sharpness / 6.0F);
        const Crest_profile ridge{lee(), sharpness, 1.0F - reached(held)};
        const auto slid = [&] {
            const auto [trough, reach, climb] = ridge.flank(phase.value);
            const float2 across = kept.value();
            const Dual<2> beyond = (trough + reach - phase.without_unresolved_variance()) * safe_div(1.0F, metal::length_squared(across));
            const auto brink = Dual_vector<2, 2>::made([&](const int axis) { return local.at[axis] + beyond * across[axis]; });
            const Dual<2> up = ((phase.without_unresolved_variance() - trough) * (1.0F / reach) - ridge.foot) * safe_div(1.0F, ridge.top());
            const Dual<2> lobes = gradient_noise(branch(seed, impulses))(local.moved(brink).scaled(cell.pitch / tongue)) * (flows / noise_deviation);
            return reach < 0.0F && climb > 0.0F ? lobes * (4.0F * up * (1.0F - up)) : Dual<2>();
        };
        const Dual<2> climbed = local.averaged(ridge, phase);
        return filled(flows * tongue > 0.0F ? climbed + slid() : climbed, eased, local.averaged(Profile<Crest_cover>{{ridge}}, phase), ridge, held);
    };
    const auto far = [&]() -> Crest_sample {
        const float held = metal::min(supply.value, 0.5F - sharpness / 6.0F);
        const Crest_profile ridge{lee(), sharpness, 1.0F - reached(held)};
        const float4 mean = ridge.integral(1.0F);
        const float2 across = kept.value();
        const float2 beside = safe_normalize(float2(-across.y, across.x) * unit.yx) * cell.pitch * safe_div(1.0F, tongue);
        const auto slopes = Dual<2>::outer(across, across * ridge.steepness(1.0F)) + Dual<2>::outer(beside, beside * (carried * ridge.feature() * roughest * flows * flows));
        const Dual<2> level(mean.x, 0.0F, metal::float2x2(0.0F), metal::fdim(mean.y, mean.x * mean.x), slopes);
        return filled(level, 1.0F, Dual<2>(ridge.top(), 0.0F, metal::float2x2(0.0F), ridge.top() * ridge.foot), ridge, held);
    };
    const auto shown = [&]() __attribute__((always_inline)) -> Crest_sample {
        const Crest_sample close = near();
        const auto fading = [&] {
            const Crest_sample broad = far();
            return Crest_sample{mix(broad.level, close.level, seen), mix(broad.laid, close.laid, seen), mix(broad.covered, close.covered, seen)};
        };
        return seen < 1.0F ? fading() : close;
    };
    return seen > 0.0F ? shown() : far();
}

[[gnu::always_inline]] inline auto material_crests::operator()(const Surface_location at, const Pattern_period period) const -> Dual<2> {
    return active() ? formed(at, period, 1.0F).level : Dual<2>();
}

// --- [LOOSE_MATTER]

[[gnu::always_inline]] inline auto material_crests::operator()(const Surface_state held) const -> Surface_state {
    constexpr float lowest = 0x1p-20F;
    const auto& around = held.surroundings;
    const auto drifted = [&]() __attribute__((always_inline)) -> Surface_state {
        const Dual<2> moved = depth > 0.0F ? min(around.loose, depth) : around.loose;
        const Dual<2> left = depth > 0.0F ? max(around.loose - depth, 0.0F) : Dual<2>();
        const auto leveled = [&] {
            const float radius = 0.5F * wavelength;
            const float felt = metal::min(radius / around.finest, 1.0F);
            const Surface_shape shape = held.shape(radius);
            const float2 broad = held.site.differential(surface_axes(held.site) * float3(shape.slope, 0.0F));
            return Dual<2>(-0.5F * radius * radius * (shape.convexity.x + shape.convexity.y), (broad - held.coat.slope) * (felt * felt), metal::float2x2(0.0F), held.height.variance);
        };
        const Dual<2> low = around.finest > 0.0F ? leveled() : -held.height;
        const float buried = positive_share(moved + low).value - positive_share(low - moved).value;
        const Dual<2> supply = (positive_part(moved + low) - positive_part(low - moved)).without_unresolved_variance();
        const Dual<2> under = with<&Dual<2>::variance, &Dual<2>::slope_covariance>(held.coat - moved, held.height.variance * (1.0F - buried), held.height.slope_covariance * (1.0F - buried));
        const float tallest = metal::max(height(), lowest);
        const Crest_sample crest = formed(held.site, held.period, supply * (1.0F / tallest));
        const Dual<2> laid = crest.laid * tallest;
        const Dual<2> loose = left + laid;
        const float covered = left.value > 0.0F ? 1.0F : crest.covered.value;
        const bool shown = hiding > 0.0F;
        const auto grains = shown ? with<&metal_surface_properties::diffuse_roughness>(dielectric_surface(float3(around.matter), 1.0F), 1.0F) : held.surface;
        const auto sorted = recolored(grains, grains.base.rgb * metal::exp(sorting * crest.level.value));
        const float hidden = shown ? covered * -expm1(-safe_div(loose.value, covered) * hiding) : covered;
        return held.replaced(sorted, hidden, held.constituent + uint(shown)).with<&Surface_state::surroundings, &Surface_state::coat>(with<&Surface_surroundings::loose>(around, loose), under + laid);
    };
    return wavelength > 0.0F && around.loose.value > 0.0F ? drifted() : held;
}

#endif
