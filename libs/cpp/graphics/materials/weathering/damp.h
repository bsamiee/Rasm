#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "growth.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_tide_years = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_capillary_rise {
    float thickness PARAMETER(parameter_unit_meter, 0.01F, 100.0F, "Thickness of the wall. A thick one feeds its faces longer, so water climbs with the root of it") USUAL(0.1F, 1.0F);
    float suction PARAMETER(parameter_unit_meter,
        0.0F,
        0.1F,
        "Depth of water a dry piece of the wall draws up in its first minute on a wet tray, units and joints together. 0.0003 for a dense limestone, 0.001 for brick in lime, 0.002 for a soft molded "
        "brick") USUAL(0.0001F, 0.003F);
    float water_content PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Share of its volume that water fills where it is soaked, near 0.85 of its open pores") USUAL(0.15F, 0.35F);
    packed_float2 evaporation PARAMETER(parameter_unit_meter,
        0.0F,
        20.0F,
        "Depth of water the air takes in a year from an open wet face, the one in view and then the one behind it: 0.55 for an English garden, 0.85 for Rome, 0.1 for a room and 0.05 for a closed "
        "cellar") USUAL(0.05F, 2.0F);
    packed_float2 open PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that each face lets through: 1 for a bare one, 0.1 under a tight render and 0 against earth");
    float season PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that rate midsummer adds and midwinter takes away") USUAL(0.0F, 0.8F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Deviation of the logarithm of that rate between years") USUAL(0.0F, 0.4F);
} material_capillary_rise;

static_assert(sizeof(material_capillary_rise) == 36U && alignof(material_capillary_rise) == 4U);

typedef struct ROLE(wear, 1.5F) material_rising_damp {
    material_capillary_rise wall MEANING("How the wall draws water and how the air takes it, which together set the height");
    material_deposit salt MEANING("Look of the dry salt");
    float years PARAMETER(parameter_unit_year, 0.0F, 10000.0F, "Time its foot stood in wet ground, each whole year ending in midwinter") USUAL(0.0F, 300.0F);
    float dry PARAMETER(parameter_unit_year, 0.0F, 10000.0F, "Time since that ground dried, the wall after it from the top down, while its salt stayed. 0 for one still wet") USUAL(0.0F, 100.0F);
    float foot PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Distance of the foot from the origin of the material along gravity, where no object states what it stands on");
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of the line over its height, as stones and joints draw unlike") USUAL(0.0F, 0.3F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 100.0F, "Distance over which the line rises and falls") USUAL(0.3F, 3.0F);
    float fringe PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Height over which the face passes from damp to dry at the line") USUAL(0.01F, 0.15F);
    float salinity PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, 1000.0F, "Salt in the water it draws: 0.06 from clean ground, 1 from a farmyard, 30 from the sea") USUAL(0.02F, 30.0F);
    float solubility PARAMETER(parameter_unit_kilogram_per_cubic_meter,
        0.0001F,
        10000.0F,
        "Salt that water can hold, the more soluble drying closer under the line: 2.6 for gypsum, 195 for sodium sulfate, 360 for common salt, 876 for sodium nitrate") USUAL(0.01F, 900.0F);
    float bloom PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share that dries on the face, most of it where the air is still and damp. The rest dries within and bursts the wall");
    float lifetime PARAMETER(parameter_unit_year, 0.0F, 10000.0F, "Mean time a bloom stays on the face before wind, rain or a brush takes it") USUAL(0.1F, 100.0F);
    float deliquescence PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share that melts in water it draws from the air and keeps the wall dark, as nitrates and chlorides do in a damp room");
    float bursting PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Depth of matter as hard as limestone broken loose by each depth of solid salt within, more from softer matter and less from harder")
        USUAL(0.0F, 20.0F);
    float flake PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness of the scales it breaks away in, 0 for sand") USUAL(0.0F, 0.002F);
    float softening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its hardness the matter behind that break lost");
    float soaking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its hardness the wall lacks while water fills its pores, half for bare earth and none for fired clay");
    float clinging PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of loose grains, and of salt over them, the face holds before they fall") USUAL(0.0001F, 0.003F);
    float patchiness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of the logarithm of the salt between places") USUAL(0.0F, 1.2F);
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of the largest place with more salt or less") USUAL(0.02F, 0.3F);
    uint32_t seed MEANING("Draw of the years, the line and its patches");
#ifdef __METAL_VERSION__
    auto risen(const Surface_state held) const -> struct Risen_damp;
#endif
    WEAR
} material_rising_damp;

static_assert(sizeof(material_rising_damp) == 216U && __builtin_offsetof(material_rising_damp, years) == 140U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float material_capillary_drying(const material_capillary_rise wall, const float wetness) {
    const float taken = wall.evaporation.x * wall.open.x + wall.evaporation.y * wall.open.y;
    return 2.0F * taken * __builtin_expf(-wall.variety * wetness) / (wall.water_content * wall.thickness);
}

static inline float material_capillary_swing(const material_capillary_rise wall) {
    const float year = 6.2831853F;
    const float drying = material_capillary_drying(wall, 0.0F);
    return wall.season * drying / __builtin_sqrtf(drying * drying + year * year);
}

static inline float material_capillary_height(const material_capillary_rise wall, const float years, const float wetness, const float swing) {
    const float minutes = 525949.0F;
    const float balance = 10.0F;
    const float lost = material_capillary_drying(wall, wetness) * years;
    const float held = lost > 0.001F ? (1.0F - __builtin_expf(-lost)) / lost : 1.0F - 0.5F * lost;
    const float drawn = wall.suction * __builtin_sqrtf(minutes * years * held * (1.0F + swing)) / wall.water_content;
    return 2.0F * balance * drawn / (drawn + __builtin_sqrtf(drawn * drawn + 4.0F * balance * balance));
}

#ifdef __METAL_VERSION__

#include "fronts.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Risen_damp {
    const material_rising_damp& damp;
    bool wet MEANING("False where no year reached");
    float swing MEANING("Share the squared height gains by midwinter");
    float drying MEANING("Times a year the air takes all the water the wall holds");
    Dual<2> above MEANING("Meters over the foot");
    metal::array<Dual<2>, 3> draws;
    Dual<2> supply MEANING("Meters of solid salt a year leaves on each meter of line and face");

    auto beneath(const float height, const float2 own = 0.0F) const -> Dual<2> {
        constexpr float alike = 0.95F;
        const Dual<2> stray = draws[0] * alike + draws[1] * own.x + draws[2] * own.y;
        return max(1.0F + stray * damp.unevenness, 0.0F) * height - above;
    }

    auto reached(const Dual<2>& depth, const float edge) const -> Dual<2> { return smootherstep(saturate(depth * (1.0F / edge) + 1.0F)); }

    auto saturated(const float elapsed) const -> float { return metal::min(damp.salinity / damp.solubility * (1.0F + 0.5F * drying * elapsed), 1.0F); }

    auto deposited(const Dual<2>& depth, const float height, const float strong, const float edge) const -> Dual<2> {
        const float band = height * (1.0F - metal::sqrt((1.0F - swing) / (1.0F + swing))) + strong + damp.fringe;
        const float turning = 0.5F * (strong + edge);
        const float blunt = metal::sqrt(turning / band);
        const Dual<2> below = max(depth, 0.0F);
        return reached(depth, edge) * exp(below * (-1.0F / band)) / sqrt((below + turning) * band) * (0.5F * height * (blunt + metal::sqrt(blunt * blunt + 4.0F * M_1_PI_F)));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_rising_damp::risen(const Surface_state held) const -> Risen_damp {
    constexpr float crystal_density = 2200.0F;
    constexpr float wettest_year = 5.2F;
    constexpr float highest_place = 4.0F;
    const Surface_location at = held.site;
    const Dual<2> above = height_over(held, foot);
    const float swing = material_capillary_swing(wall);
    const float highest = material_capillary_height(wall, years, wettest_year, swing) * (1.0F + highest_place * unevenness);
    const bool wet = highest > 0.0F && above.value < highest + fringe && held.pores.value > 0.0F;
    const auto strayed = [&](const uint lane) { return ground_noise(at, held.period.length, reach, brownian, branch(seed, 8U + lane)).without_unresolved_variance(); };
    return {
        .damp = *this,
        .wet = wet,
        .swing = swing,
        .drying = material_capillary_drying(wall, 0.0F),
        .above = above,
        .draws = wet && unevenness > 0.0F ? collected<3U>(strayed) : metal::array<Dual<2>, 3>{},
        .supply =
            wet ? min(held.pores * (1.0F / wall.water_content), 1.0F) * (uneven(at, patch, patchiness, branch(seed, 3U)) * wall.evaporation.x * wall.open.x * salinity / crystal_density) : Dual<2>()
    };
}

[[gnu::always_inline]] inline auto material_rising_damp::lost(const Surface_state held) const -> Dual<2> {
    constexpr float softest = 0.05F;
    const Risen_damp found = risen(held);
    const auto burst = [&] {
        const float usual = material_capillary_height(wall, years, 0.0F, found.swing);
        const Dual<2> dried = found.deposited(found.beneath(usual), usual, usual * found.saturated(years), fringe + usual * wall.variety) * found.supply;
        const Dual<2> broken = dried * (years * (1.0F - deliquescence) * (1.0F - bloom) * bursting) * (material_texel_unformed().hardness / max(held.hardness, softest));
        const Dual<2> gone = saturating_growth(broken, 0.5F * wall.thickness);
        const auto scaled = [&] {
            const Dual<2> layers = gone * (1.0F / flake);
            const float whole = metal::floor(layers.value);
            return mix(layers, shape_coverage(0.5F + whole - layers) + whole, frequency_clamp(metal::length(layers.slope))) * flake;
        };
        return flake > 0.0F ? scaled() : gone;
    };
    return found.wet ? burst() : Dual<2>();
}

[[gnu::always_inline]] inline auto material_rising_damp::operator()(const Surface_state held, const Dual<2> taken) const -> Surface_state {
    struct Tide_marks {
        float wettest;
        float aged;
        Dual<2> kept;
        Dual<2> mark;
        Dual<2> dried;
        Dual<2> bloomed;
    };

    constexpr float crystal_density = 2200.0F;
    constexpr float surface_dry = 0.3F;
    constexpr float unlike = 0.31225F;
    const Risen_damp found = risen(held);
    const auto soaked = [&]() __attribute__((always_inline)) {
        const float fading = 1.0F / metal::max(lifetime, FLT_EPSILON);
        const auto year_draws = [&](const uint year) { return unit_draws(seed, year, 2U).xy; };
        const auto beneath = [&](const float height, const uint year) { return found.beneath(height, unlike * bearing(math_tau * year_draws(year).y)); };
        const auto marked = [&](const float rank, const uint year, const float elapsed, const Tide_marks& before) __attribute__((always_inline)) {
            const float height = material_capillary_height(wall, elapsed, normal_quantile(rank), found.swing);
            const float strong = height * found.saturated(elapsed);
            const Dual<2> depth = beneath(height, year);
            return Tide_marks{
                rank, before.aged, before.kept * (1.0F - found.reached(depth - strong, fringe)), before.kept * found.deposited(depth, height, strong, fringe), before.dried, before.bloomed
            };
        };
        const auto passed = [&](const uint index, const Tide_marks before) __attribute__((always_inline)) {
            const float ago = dry + float(index);
            const float elapsed = years - float(index);
            const bool alone = index < uint(material_tide_years);
            const float span = alone ? metal::min(elapsed, 1.0F) : elapsed;
            const uint year = alone ? uint(years) - index : 0U;
            const float rank = metal::min(metal::powr(year_draws(year).x, 1.0F / metal::max(span, 1.0F)), 1.0F - FLT_EPSILON);
            const Tide_marks line = rank > before.wettest ? marked(rank, year, elapsed, before) : before;
            const float left = metal::exp(-ago * fading) * span * exprel(-span * fading);
            return Tide_marks{line.wettest, line.aged + line.mark.value * left * (ago + 0.5F * span), line.kept, line.mark, line.dried + line.mark * span, line.bloomed + line.mark * left};
        };

        const uint now = uint(years);
        const float lag = metal::precise::atan2(math_tau, found.drying);
        const float height = material_capillary_height(wall, years, normal_quantile(year_draws(now).x), found.swing * metal::cos(math_tau * metal::fract(years) - lag));
        const Dual<2> depth = beneath(height, now);
        const float risen_still = height * metal::exp(-0.5F * found.drying * dry);
        const Dual<2> standing = beneath(risen_still, now);
        const Dual<2> wet = found.reached(standing, fringe) * (metal::min(risen_still / fringe, 1.0F) * (1.0F - (1.0F - surface_dry) * saturate(found.above / max(standing + found.above, fringe))));
        const Tide_marks marks = fold(Steps<material_tide_years + 1>(metal::ceil(years)), Tide_marks{.kept = 1.0F - found.reached(depth - height * found.saturated(years), fringe)}, passed);

        const Dual<2> bloomed = marks.bloomed * found.supply * ((1.0F - deliquescence) * safe_div(bloom, 1.0F - salt.porosity));
        const Dual<2> brine = marks.dried * found.supply * (2.0F * deliquescence * crystal_density / (solubility * wall.water_content * wall.thickness));
        const Dual<2> crumbs = saturating_growth(taken.without_unresolved_variance(), clinging);
        const Deposit film{saturating_growth(bloomed, clinging), safe_div(marks.aged, marks.bloomed.value), {}, 0.0F};
        const Dual<2> clung = crumbs + film.depth;
        const float hidden = film.hiding(salt);
        const float powdered = -expm1(-crumbs.value * salt.scattering);
        const auto face = with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(
            held.surface, metal::mix(held.surface.roughness, 1.0F, powdered), metal::mix(held.surface.diffuse_roughness, 1.0F, powdered));
        return held.with<&Surface_state::surface,
            &Surface_state::constituent,
            &Surface_state::surroundings,
            &Surface_state::coat,
            &Surface_state::moisture,
            &Surface_state::hardness,
            &Surface_state::deposit,
            &Surface_state::age>(hidden > FLT_EPSILON ? shade_deposit(face, salt, film) : face,
            hidden > 0.5F ? held.constituent + 1U : held.constituent,
            held.surroundings.settled(crumbs, held.surface.base.rgb).settled(film.depth, float3(salt.fresh.color)),
            held.coat + clung,
            max(max(held.moisture.field(), wet), min(brine, 1.0F)),
            held.hardness * (1.0F - wet * soaking) * (1.0F - safe_div(taken, taken + clinging) * softening),
            held.deposit + (1.0F - held.deposit) * -expm1(-clung.value * salt.scattering),
            metal::min(held.age, dry + safe_div(years * clinging, taken.value, INFINITY)));
    };
    return found.wet ? soaked() : held;
}

#endif
