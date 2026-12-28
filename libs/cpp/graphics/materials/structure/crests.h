#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/sample.h"
#include "graphics/shading/fields/site.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(field, 1.0F) material_crests {
    float wavelength PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Distance between crests along the way that formed them, 0 for none") USUAL(0.03F, 30.0F) SUBJECT(pattern);
    float index PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Wavelength over height, 0 for none") USUAL(4.0F, 25.0F) SUBJECT(relief);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Way the wind, the water or the flow ran") SUBJECT(pattern);
    float run PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Length of a crest over the wavelength before it forks, bends or ends on its neighbor") USUAL(2.0F, 20.0F) SUBJECT(pattern);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of half a turn the crests spread over") USUAL(0.05F, 0.5F) SUBJECT(pattern);
    float sharpness PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Brink over a flat trough at 1, sand at 0.5, straight flanks at 0, round ropes with creases between them at -1") SUBJECT(relief);
    float repose PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Steepest slope of the lee flank, 0 where both flanks are alike") USUAL(0.5F, 0.6F) SUBJECT(relief);
    float flows PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the tongues that ran down the lee flank over the height of the crest, most of it halfway down") USUAL(0.0F, 0.15F)
        SUBJECT(relief);
    float tongue PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between those tongues along the crest") USUAL(0.01F, 0.5F) SUBJECT(pattern);
    uint32_t seed SEED("Draw of the crests");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return wavelength > 0.0F && index > 0.0F; }

    auto height() const -> float { return active() ? wavelength / index : 0.0F; }

    auto operator()(const Surface_location at, const metal::float3x3 bend = metal::float3x3(0.0F)) const -> Dual<2>;

    template <typename Read>
    auto operator()(const Field_site at, const Read) const -> Field_sample {
        return (*this)(at.location());
    }
#endif
} material_crests;

#ifdef __METAL_VERSION__

struct Crest_profile {
    float lee;
    float sharpness;

    struct Flank {
        float trough;
        float run;
        float climb;
    };

    auto flank(const float x) const -> Flank {
        const float trough = metal::floor(x + lee);
        const float run = x < trough ? -lee : 1.0F - lee;
        return {trough, run, (x - trough) / run};
    }

    auto feature() const -> float { return lee; }

    auto integral(const float x) const -> float4 {
        const auto [trough, run, q] = flank(x);
        const float a = 1.0F - sharpness;
        const float b = sharpness;
        const float area = trough * (a / 2.0F + b / 3.0F) + run * q * q * (a / 2.0F + b * q / 3.0F);
        const float power = trough * (a * a / 3.0F + a * b / 2.0F + b * b / 5.0F) + run * q * q * q * (a * a / 3.0F + q * (a * b / 2.0F + b * b * q / 5.0F));
        return float4(area, power, q * (a + b * q), (a + 2.0F * b * q) / run);
    }

    auto steepness(const float x) const -> float {
        const auto [trough, run, q] = flank(x);
        const float a = 1.0F - sharpness;
        const float b = sharpness;
        const auto climbed = [&](const float share) { return share * (a * a + share * (2.0F * a * b + share * (4.0F * b * b / 3.0F))); };
        return trough * climbed(1.0F) / (lee * (1.0F - lee)) + climbed(q) / run;
    }

    auto bend(const float x) const -> float {
        const float run = flank(x).run;
        return 2.0F * sharpness / (run * run);
    }

    auto averaged(const float x, const Blur blur) const -> Response<float> {
        const Flank side = flank(x);
        const float run = side.run;
        const float q = side.climb;
        const float span = blur.width / metal::abs(run);
        const auto unbroken = [&] {
            const float b = sharpness;
            const float square = span * span;
            const float second = square * (1.0F / 12.0F + 2.0F * blur.shoulder);
            const float fourth = square * square * (1.0F / 80.0F + 3.0F * blur.shoulder);
            const float rate = 1.0F - b + 2.0F * b * q;
            const float variance = second * rate * rate + b * b * (fourth - second * second);
            const float slope_variance = 4.0F * b * b * second / (run * run);
            return Response<float>{q * (1.0F - b + b * q) + b * second, rate / run, bend(x), variance, slope_variance, 2.0F * b * float2(safe_div(second, blur.width), square)};
        };
        return metal::min(q, 1.0F - q) >= 1.5F * span ? unbroken() : Profile<Crest_profile>{*this}.averaged(x, blur);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_crests::operator()(const Surface_location at, const metal::float3x3 bend) const -> Dual<2> {
    constexpr float waves = 2.0F;
    constexpr uint impulses = 3U;
    constexpr float crowding = 2.0F;
    constexpr float carried = 8.0F / 15.0F;
    constexpr Lattice_kernel kernel = lattice_quadratures[1];
    constexpr float roughest = (0.5F + kernel.falloff / 2.0F) / kernel.width;
    const auto formed = [&] {
        const auto axis = [&](const float2 heading) {
            const float3 change = float3(heading, 0.0F) * bend;
            return with<&Dual<2>::curvature>(plane_axis(at, heading), metal::float2x2(change.xy, change.yz));
        };
        const float2 heading = bearing(direction);
        const Dual<2> ahead = axis(heading) * (1.0F / wavelength);
        const Dual<2> aside = axis(float2(-heading.y, heading.x));
        const Place<2, 2, true> place{{{{ahead * (1.0F / waves), aside * (1.0F / (metal::max(run, 1.0F) * wavelength))}}}, metal::float2x2(1.0F), int2(0), 0U, 0U};
        const auto wave = Wavelets<>{waves, spread, impulses, {0.0F}}(place.branched(seed));
        const Dual<2> phase = turn(wave[0], wave[1]);
        const float steepest = 1.0F + metal::abs(sharpness);
        const Crest_profile ridge{metal::min(safe_div(steepest, index * metal::tan(repose), 0.5F), 0.5F), sharpness};
        const Dual<2> cycles = length(gradient(ahead.without_unresolved_variance()));
        const float seen = frequency_clamp(cycles.value);
        const auto slid = [&] {
            const auto [trough, reach, climb] = ridge.flank(phase.value);
            const Dual<2> up = (phase.without_unresolved_variance() - trough) * (1.0F / reach);
            const Place<2, 2, true> slope{{{{aside * (1.0F / tongue), ahead}}}, metal::float2x2(1.0F), int2(0), 0U, 0U};
            const Dual<2> lobes = gradient_noise(branch(seed, 1U))(slope) * (flows / noise_deviation);
            const Dual<2> shown = reach < 0.0F && seen > 0.0F ? lobes * (4.0F * up * (1.0F - up)) * seen : Dual<2>();
            return shown + hidden(aside, carried * ridge.lee * roughest * flows * flows / (tongue * tongue), seen);
        };
        const Dual<2> climbed = place.averaged(ridge, phase);
        const Dual<2> relief = flows * tongue > 0.0F ? climbed + slid() : climbed;
        const Dual<2> eased = min(crowding * cycles / max(length(gradient(phase.without_unresolved_variance())), FLT_MIN), 1.0F);
        return relief * eased + hidden(ahead, ridge.steepness(1.0F), seen);
    };
    return active() ? formed() : Dual<2>();
}

#endif
