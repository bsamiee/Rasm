#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shading_sheet_crushings_limit = 12 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) shading_sheet_stiffness {
    float thickness PARAMETER(parameter_unit_meter, 1.0e-8F, 0.02F, "Caliper of the sheet") USUAL(1.0e-5F, 5.0e-4F);
    float relaxation PARAMETER(parameter_unit_meter, 1.0e-5F, 10.0F, "Distance from a crease over which the sheet turns back to level, longer than a panel where panels stay flat")
        USUAL(0.002F, 0.05F);
    float softness PARAMETER(
        parameter_unit_one, 0.0F, 4.0F, "Width of a ridge over the cube root of caliper times squared length, which a sheet that never yields reaches, 0 where every ridge creases sharp")
        USUAL(0.1F, 1.0F);
    float crossing PARAMETER(parameter_unit_meter, 1.0e-5F, 0.1F, "Distance from a fold within which a later one lies pressed flat and both lose their face") USUAL(0.001F, 0.01F);
} shading_sheet_stiffness;

typedef enum __attribute__((enum_extensibility(closed))) shading_sheet_crossing : uint32_t {
    shading_sheet_crossing_apart MEANING("Drawn on the flat sheet and held to its own side"),
    shading_sheet_crossing_turning MEANING("Pressed through the layers folded before it, a mountain turning to a valley at each, as on a map"),
    shading_sheet_crossing_zigzag MEANING("Pressed through the layers and held to its own side, as the zigzags of a Miura fold")
} shading_sheet_crossing;

typedef struct SUBJECT(form) shading_sheet_crease {
    packed_float2 from PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Point the crease starts at");
    packed_float2 to PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Point it ends at. The side to its right stays down while the other turns over");
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Angle the sheet keeps at the crease, below 0 for a valley") USUAL(-0.6F, 0.6F);
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of the bend") USUAL(5.0e-5F, 1.0e-3F);
    float taper PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance over which the crease dies out toward each end, closing in a cone, 0 for one that runs on across the sheet") USUAL(0.0F, 0.05F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance to the next crease beside it, turned the other way, 0 for one alone") USUAL(0.0F, 0.2F);
    float wear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face broken along its middle") USUAL(0.05F, 0.7F);
    float band PARAMETER(parameter_unit_meter, 1.0e-6F, 0.1F, "Width of the broken line where half of that wear is left") USUAL(0.0001F, 0.0015F);
    shading_sheet_crossing crossing;
} shading_sheet_crease;

ROWS(shading_sheet_crease);

typedef struct SUBJECT(form) shading_sheet_crushing {
    float size PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Length of the ridges the first crushing left") USUAL(0.02F, 0.15F);
    float ratio PARAMETER(parameter_unit_one, 0.2F, 0.95F, "Length of the ridges of one crushing over that of the one before") USUAL(0.5F, 0.8F);
    uint32_t count PARAMETER(parameter_unit_one, 0, shading_sheet_crushings_limit, "Times the sheet gave way, each breaking the facets of the one before, 0 for a flat one");
    float slope PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Root mean square slope of the facets where every crushing reached") USUAL(0.03F, 0.4F);
    float evenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet the last crushing reached, the first having reached all of it") USUAL(0.05F, 0.8F);
    float patch PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between a battered place and a smooth one") USUAL(0.03F, 0.3F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the sharpest ridge") USUAL(5.0e-5F, 2.0e-3F);
    float wear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face broken along the steepest ridges");
    uint32_t seed SEED("Draw of the crushing");
} shading_sheet_crushing;

static_assert(sizeof(shading_sheet_stiffness) == 16U && sizeof(shading_sheet_crease) == 44U && sizeof(shading_sheet_crushing) == 36U);

#ifdef __METAL_VERSION__

struct Nearest_crease {
    Dual<2> away MEANING("Meters to it across the sheet, below 0 to its left") = INFINITY;
    Dual_vector<2, 2> run MEANING("Meters along it by two headings a sixth of a turn apart, one of which runs on around each bend of a crushed ridge"){};
    float turned MEANING("Share of the second, 0 for a fold") = 0.0F;
    float sharpness MEANING("How sharp it is, 1 for a fold along its whole length") = 0.0F;
    float tilt MEANING("Radians each side leans from level beside it, above 0 for a ridge and below 0 for a valley") = 0.0F;
    float wear MEANING("Share of the face broken along its middle") = 0.0F;
    uint name MEANING("Each repeat and each crushing drawn apart, 0 for none") = 0U;
};

struct Creased_sheet {
    Dual_vector<2, 2> flat MEANING("Place on the sheet laid flat");
    Dual_vector<2, 2> folded MEANING("Place on the packet its folds make");
    Dual<2> facing MEANING("1 face up and -1 turned over, through 0 at each fold") = 1.0F;
    Dual<2> height = 0.0F;
    float2 drawn MEANING("Step from here, in the frame of the slopes, to the matter that lay here before the sheet drew in") = 0.0F;
    float strain MEANING("Share of the face broken here") = 0.0F;
    float beside MEANING("1 on a crease, fading over the reach of a crossing") = 0.0F;
    float crossing MEANING("1 where two creases cross, fading over that reach") = 0.0F;
    Nearest_crease nearest{};
    Dual<2> second MEANING("Distance to the fold nearest after that one, which crosses it where both are near") = INFINITY;
    uint second_name = 0U;
    uint count MEANING("Creases folded so far") = 0U;

    [[gnu::always_inline]] static auto laid(const Dual_vector<2, 2> place) -> Creased_sheet { return {.flat = place, .folded = place}; }

    [[gnu::always_inline]] auto worn(const float wear, const float near) const -> Creased_sheet {
        return with<&Creased_sheet::strain, &Creased_sheet::beside, &Creased_sheet::crossing>(
            *this, 1.0F - (1.0F - strain) * (1.0F - wear), metal::max(beside, near), metal::max(crossing, beside * near));
    }
};

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [FOLDS]

[[gnu::always_inline]] static inline auto creased(const thread Creased_sheet& sheet, const shading_sheet_crease crease, const shading_sheet_stiffness stiffness, const Dual<2> strayed = 0.0F)
    -> Creased_sheet {
    constexpr float finest = 1.0e-7F;
    constexpr float alone = 1024.0F;
    const float2 from(crease.from);
    const float2 span = float2(crease.to) - from;
    const float extent = metal::length(span);
    const float2 along = extent > 0.0F ? span / extent : float2(1.0F, 0.0F);
    const float2 normal(-along.y, along.x);
    const auto place = crease.crossing == shading_sheet_crossing_apart ? sheet.flat : sheet.folded;
    const Dual<2> offset = dot(place, normal) - metal::dot(from, normal) + strayed;
    const Dual<2> run = dot(place, along) - metal::dot(from, along);
    const float pitch = crease.pitch > 0.0F ? crease.pitch : alone;
    const float order = metal::rint(offset.value / pitch);
    const float side = 1.0F - 4.0F * metal::fract(0.5F * order);
    const Dual<2> beside = offset - order * pitch;
    const float pixel = metal::length(beside.slope);
    const float tilt = 0.5F * crease.angle;
    const float rounding = metal::max(metal::abs(tilt) * crease.radius, 0.5F * pixel);
    const float half_pitch = metal::length(float2(0.5F * pitch, rounding));
    const Dual<2> apart = length(beside, Dual<2>(rounding));

    const auto ending = [&] {
        const float dying = metal::max(metal::min(crease.taper, 0.5F * extent), FLT_MIN);
        const Dual<2> left = saturate((0.5F * extent - abs(run - 0.5F * extent)) * (1.0F / dying));
        return left * (2.0F - left);
    };
    const Dual<2> kept = crease.taper > 0.0F ? ending() : Dual<2>(1.0F);
    const Dual<2> reach = max(kept * stiffness.relaxation, finest);
    const Dual<2> falling = exp(-apart / reach);
    const Dual<2> returned = exp(half_pitch * -2.0F / reach);
    const Dual<2> crest = falling * -expm1((apart - half_pitch) * 2.0F / reach) / (returned + 1.0F);
    const float climb = 2.0F * falling.value / (1.0F + returned.value) - crest.value;
    const float steady = (1.0F - returned.value) / (1.0F + returned.value);
    const float seen = frequency_clamp(pixel / pitch);
    const float power = tilt * tilt * 0.5F * (1.0F - steady * steady + steady * reach.value / half_pitch);
    const Dual<2> facing = crease.crossing == shading_sheet_crossing_turning ? sheet.facing : Dual<2>(1.0F);
    const Dual<2> rise = crest * kept * facing * (stiffness.relaxation * tilt * side * seen) + unresolved_slopes(offset, power, seen);

    const float distance = metal::abs(beside.value);
    const float taken = 0.25F * reach.value * (steady * (1.0F - 2.0F * distance / pitch) - crest.value * climb);
    const float drawn = metal::copysign(taken * tilt * tilt * facing.value * facing.value * seen, beside.value);
    const float zone = 0.5F * M_SQRT1_2_F * crease.band / metal::sqrt(M_LN2_F);
    const float spread = metal::length(float2(zone, pixel));
    const auto fading = [&](const float width) { return kept.value * metal::exp(-0.5F * metal::pow(distance / width, 2.0F)); };
    const Creased_sheet pressed = sheet.worn(crease.wear * fading(spread) * zone / spread, fading(metal::length(float2(stiffness.crossing, pixel))));
    const auto turned_over = [&]() __attribute__((always_inline)) {
        const Dual<2> moved = 0.5F * pitch * (1.0F - side) + (apart + (0.5F * pitch - half_pitch)) * side - offset;
        const Dual<2> face = beside * side / length(beside, Dual<2>(stiffness.crossing));
        return with<&Creased_sheet::folded, &Creased_sheet::facing>(pressed, sheet.folded + Dual_vector<2, 2>{{{moved * normal.x, moved * normal.y}}}, sheet.facing * face);
    };
    const bool folds_over = crease.taper <= 0.0F && crease.crossing != shading_sheet_crossing_apart;
    const uint count = sheet.count + 1U;
    const Creased_sheet raised = with<&Creased_sheet::height, &Creased_sheet::drawn, &Creased_sheet::count>(
        folds_over ? turned_over() : pressed, sheet.height + rise, sheet.drawn + safe_normalize(beside.slope) * drawn, count);
    const Nearest_crease own{
        .away = beside, .run = {{{run, run}}}, .sharpness = kept.value, .tilt = tilt * side * kept.value * facing.value, .wear = crease.wear, .name = branch(count, as_type<uint>(int(order)))
    };
    const float met = kept.value > 0.0F ? distance : INFINITY;
    return met < metal::abs(sheet.nearest.away.value) ? with<&Creased_sheet::nearest, &Creased_sheet::second, &Creased_sheet::second_name>(raised, own, sheet.nearest.away, sheet.nearest.name)
           : met < metal::abs(sheet.second.value)     ? with<&Creased_sheet::second, &Creased_sheet::second_name>(raised, beside, own.name)
                                                      : raised;
}

// --- [CRUSHING]

static inline auto faceted(const Repeating_lattice lattice, const Dual_vector<2, 2>& place, const float2 shift, const float rounding, const uint field) -> Dual<2> {
    const auto at = lattice.inverse * place + shift;
    const float2 cell = metal::floor(at.value());
    const auto local = at - cell;
    const float side = local[0].value + local[1].value < 1.0F ? 1.0F : -1.0F;
    const auto share = local * side + float2(0.5F - 0.5F * side);
    const int2 corner = int2(cell) + int(side < 0.0F);
    const float3 weights(1.0F - share[0].value - share[1].value, share.value());
    const int nearest = weights.x <= metal::min(weights.y, weights.z) ? 0 : weights.y <= weights.z ? 1 : 2;
    const auto site = [&](const int turn) {
        const int which = (nearest + turn) % 3;
        return corner + int(side) * int2(int(which == 1), int(which == 2));
    };
    const auto weight = [&](const int turn) __attribute__((always_inline)) {
        const int which = (nearest + turn) % 3;
        return which == 0 ? 1.0F - share[0] - share[1] : select(share[0], share[1], which == 2);
    };
    const auto level = [&](const int2 held) { return 2.0F * unit_draws(lattice.wrapped(held), field).x - 1.0F; };
    const float3 heights(level(site(0)), level(site(1)), level(site(2)));
    const Dual<2> inward = weight(0);
    const Dual<2> left = weight(1);
    const Dual<2> right = weight(2);
    const Dual<2> plane = inward * heights.x + left * heights.y + right * heights.z;
    const Dual<2> breadth = left * right * (4.0F * rounding) / squared(left + right);
    const auto rounded = [&] {
        const float kink = heights.x + level(site(1) + site(2) - site(0)) - heights.y - heights.z;
        return plane + squared(breadth - inward) / breadth * (0.25F * kink);
    };
    return inward.value < breadth.value ? rounded() : plane;
}

[[gnu::always_inline]] static inline auto crushed(const thread Creased_sheet& sheet, const shading_sheet_crushing crushing, const shading_sheet_stiffness stiffness, const Pattern_period period = {})
    -> Creased_sheet {
    constexpr float sixty = M_PI_F / 3.0F;
    constexpr float height_of_triangle = 0.8660254F;
    constexpr float drawn_slope = 1.1547005F;
    constexpr float widest = 0.14F;
    constexpr float irregular = 0.2F;
    constexpr float irregular_span = 2.1F;
    constexpr float border = 0.35F;
    const Steps<shading_sheet_crushings_limit> steps(crushing.count);
    const float2 here = sheet.flat.value();
    const float pixel = Surface_location::of(Dual_vector<3, 2>{{{sheet.flat[0], sheet.flat[1], Dual<2>()}}}).footprint();
    const auto triangles = [&](const float span, const float angle) { return repeating(metal::float2x2(bearing(angle) * span, bearing(angle + sixty) * span), period.length); };

    const auto battered = [&]() __attribute__((always_inline)) -> Creased_sheet {
        const auto place = Dual_vector<2, 2>::variables(here);
        const float loose = irregular_span * crushing.size;
        const Repeating_lattice coarse = triangles(loose, 0.4F);
        const auto moved = place + Dual_vector<2, 2>::made([&](const int axis) { return faceted(coarse, place, 0.0F, 0.0F, branch(crushing.seed, 1U + uint(axis))) * (irregular * loose); });
        constexpr float hurst = 0.72F;
        const float growth = metal::powr(crushing.ratio, 2.0F * (hurst - 1.0F));
        const float powers = 2.0F * safe_div(metal::powr(growth, float(steps.count)) - 1.0F, growth - 1.0F, float(steps.count));

        const Creased_sheet found = fold(steps, Creased_sheet::laid(place), [&](const uint turn, const thread Creased_sheet& held) __attribute__((always_inline)) -> Creased_sheet {
            const uint generation = steps.count - 1U - turn;
            const float span = crushing.size * metal::powr(crushing.ratio, float(generation));
            const float seen = frequency_clamp(pixel / span);
            const float grade = crushing.slope * metal::sqrt(metal::powr(growth, float(generation)) / powers);
            const float reached = metal::mix(1.0F, crushing.evenness, float(generation) / float(metal::max(steps.count, 2U) - 1U));
            const uint field = branch(crushing.seed, 3U + generation);
            const auto mirrored = [&]() __attribute__((always_inline)) -> Creased_sheet {
                const float4 draw = unit_draws(field, 0U, 0U, 1U);
                const float breadth = 0.5F * metal::max(crushing.width + stiffness.softness * metal::powr(stiffness.thickness * span * span, 1.0F / 3.0F), pixel);
                const Repeating_lattice lattice = triangles(span, math_golden_angle * float(generation) + math_tau * draw.x);
                const Dual<2> guide = faceted(lattice, moved, draw.yz, metal::min(breadth / (height_of_triangle * span), widest), field) * (grade * span / drawn_slope);
                const Dual<2> from = held.height - guide;
                const float steepness = metal::length(from.slope);
                const Dual<2> crest = length(from, Dual<2>(metal::max(breadth * steepness, FLT_EPSILON * span)));
                const auto patches = [&]() __attribute__((always_inline)) {
                    const Dual<2> standard = gradient_noise(branch(field, 1U)).repeating(period.length, crushing.patch)(here, pixel);
                    return smoothstep(-border, border, standard.without_unresolved_variance() + normal_quantile(reached));
                };
                const Dual<2> share = (reached < 1.0F ? patches() : Dual<2>(1.0F)) * seen;
                const float zone = metal::length(float2(crushing.width, stiffness.thickness));
                const float blurred = metal::length(float2(zone, pixel));
                const Dual<2> aside = from.without_unresolved_variance() * safe_div(1.0F, steepness);
                const float away = steepness > 0.0F ? metal::abs(aside.value) : INFINITY;
                const float severity = share.value * -expm1(-metal::pow(safe_div(steepness, crushing.slope), 2.0F));
                const auto fading = [&](const float width) { return severity * metal::exp(-0.5F * metal::pow(metal::min(away / width, 16.0F), 2.0F)); };
                const float beside = fading(metal::length(float2(stiffness.crossing, pixel)));
                const float side = draw.w < 0.5F ? -1.0F : 1.0F;
                const Creased_sheet ridged = with<&Creased_sheet::height, &Creased_sheet::strain, &Creased_sheet::beside>(
                    held, held.height + (crest * side - from) * share, 1.0F - (1.0F - held.strain) * (1.0F - crushing.wear * fading(blurred) * zone / blurred), metal::max(held.beside, beside));
                const auto followed = [&]() __attribute__((always_inline)) -> Nearest_crease {
                    const float way = metal::precise::atan2(aside.slope.x, -aside.slope.y) / sixty;
                    const auto run = [&](const float further) __attribute__((always_inline)) { return dot(place, bearing((metal::floor(way) + further) * sixty)); };
                    return {aside, {{{run(0.0F), run(1.0F)}}}, metal::smoothstep(0.3F, 0.7F, metal::fract(way)), severity, -side * steepness * share.value, crushing.wear, field};
                };
                return beside > held.beside ? with<&Creased_sheet::nearest>(ridged, followed()) : ridged;
            };
            const Creased_sheet next = seen > 0.0F ? mirrored() : held;
            return with<&Creased_sheet::height>(next, next.height + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, 2.0F * grade * grade * reached * (1.0F - seen * seen)));
        });
        const auto carried = [&](const Dual<2>& level) { return composed<2>(level, sheet.flat); };
        const Nearest_crease near = found.nearest;
        return with<&Creased_sheet::height, &Creased_sheet::nearest>(sheet.worn(found.strain, found.beside),
            sheet.height + carried(found.height),
            found.beside > sheet.beside ? with<&Nearest_crease::away, &Nearest_crease::run>(near, carried(near.away), Dual_vector<2, 2>{{{carried(near.run[0]), carried(near.run[1])}}})
                                        : sheet.nearest);
    };
    return steps.count > 0U && crushing.slope > 0.0F ? battered() : sheet;
}

#endif
