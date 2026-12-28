#pragma once

#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"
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

enum { sheet_crushings_limit = 12 };

#ifdef __METAL_VERSION__
constexpr constant float crumpled_hurst = 0.72F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) Sheet_stiffness {
    float thickness PARAMETER(parameter_unit_meter, 1.0e-8F, 0.02F, "Caliper of the sheet") USUAL(1.0e-5F, 5.0e-4F);
    float relaxation PARAMETER(parameter_unit_meter, 1.0e-5F, 10.0F, "Distance from a crease over which the sheet turns back to level, longer than a panel where panels stay flat")
        USUAL(0.002F, 0.05F);
    float softness PARAMETER(
        parameter_unit_one, 0.0F, 4.0F, "Width of a ridge over the cube root of caliper times squared length, which a sheet that never yields reaches, 0 where every ridge creases sharp")
        USUAL(0.1F, 1.0F);
    float crossing PARAMETER(parameter_unit_meter, 1.0e-5F, 0.1F, "Distance from a fold within which a later one lies pressed flat and both lose their face") USUAL(0.001F, 0.01F);
} Sheet_stiffness;

typedef enum __attribute__((enum_extensibility(closed))) Sheet_crossing : uint32_t {
    sheet_crossing_apart MEANING("Drawn on the flat sheet and held to its own side"),
    sheet_crossing_turning MEANING("Pressed through the layers folded before it, a mountain turning to a valley at each, as on a map"),
    sheet_crossing_zigzag MEANING("Pressed through the layers and held to its own side, as the zigzags of a Miura fold")
} Sheet_crossing;

typedef struct SUBJECT(form) Sheet_crease {
    packed_float2 from PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Point the crease starts at");
    packed_float2 to PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Point it ends at. The side to its right stays down while the other turns over");
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Angle the sheet keeps at the crease, below 0 for a valley") USUAL(-0.6F, 0.6F);
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of the bend") USUAL(5.0e-5F, 1.0e-3F);
    float taper PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance over which the crease dies out toward each end, closing in a cone, 0 for one that runs on across the sheet") USUAL(0.0F, 0.05F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance to the next crease beside it, turned the other way, 0 for one alone") USUAL(0.0F, 0.2F);
    float wear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face broken along its middle") USUAL(0.05F, 0.7F);
    float band PARAMETER(parameter_unit_meter, 1.0e-6F, 0.1F, "Width of the broken band where half of that wear is left") USUAL(0.0003F, 0.0015F);
    Sheet_crossing crossing;
} Sheet_crease;

ROWS(Sheet_crease);

typedef struct SUBJECT(form) Sheet_crushing {
    float size PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Length of the ridges the first crushing left") USUAL(0.02F, 0.15F);
    float ratio PARAMETER(parameter_unit_one, 0.2F, 0.95F, "Length of the ridges of one crushing over that of the one before") USUAL(0.5F, 0.8F);
    uint32_t count PARAMETER(parameter_unit_one, 0, sheet_crushings_limit, "Times the sheet gave way, each breaking the facets of the one before, 0 for a flat one");
    float slope PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Root mean square slope of the facets where every crushing reached") USUAL(0.03F, 0.4F);
    float evenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet the last crushing reached, the first having reached all of it") USUAL(0.05F, 0.8F);
    float patch PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between a battered place and a smooth one") USUAL(0.03F, 0.3F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the sharpest ridge") USUAL(5.0e-5F, 2.0e-3F);
    float wear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face broken along the steepest ridges");
    uint32_t seed SEED("Draw of the crushing");
} Sheet_crushing;

static_assert(sizeof(Sheet_stiffness) == 16U && sizeof(Sheet_crease) == 44U && sizeof(Sheet_crushing) == 36U);

#ifdef __METAL_VERSION__

struct Creased_sheet {
    Dual_vector<2, 2> flat MEANING("Place on the sheet laid flat");
    Dual_vector<2, 2> folded MEANING("Place on the packet its folds make");
    Dual<2> facing MEANING("1 face up and -1 turned over, through 0 at each fold") = 1.0F;
    Dual<2> height = 0.0F;
    float2 drawn MEANING("Step from here, in the frame of the slopes, to the matter that lay here before the sheet drew in") = 0.0F;
    float strain MEANING("Share of the face broken here") = 0.0F;
    float beside MEANING("1 on a crease, fading over the reach of a crossing") = 0.0F;
    float crossing MEANING("1 where two creases cross, fading over that reach") = 0.0F;
    Dual<2> away MEANING("Distance to the nearest crease or crushed ridge, below 0 to its left") = INFINITY;
    float sharpness MEANING("How sharp it is, 1 for a fold along its whole length") = 0.0F;
    Dual<2> run MEANING("Distance along it. That of a crushed ridge jumps where the ridge turns") = 0.0F;
    uint nearest MEANING("Name of it, each repeat and each crushing drawn apart, 0 for none") = 0U;
    uint count MEANING("Creases folded so far") = 0U;

    static auto laid(const Dual<2> across, const Dual<2> down) -> Creased_sheet {
        const Dual_vector<2, 2> place{{{across, down}}};
        return {.flat = place, .folded = place};
    }

    auto worn(const float wear, const float near) const -> Creased_sheet {
        return with<&Creased_sheet::strain, &Creased_sheet::beside, &Creased_sheet::crossing>(
            *this, 1.0F - (1.0F - strain) * (1.0F - wear), metal::max(beside, near), metal::max(crossing, beside * near));
    }
};

struct Crease_section {
    Dual<2> crest;
    float rate;
    float steady;

    static auto alone(const Dual<2> apart, const Dual<2> reach) -> Crease_section {
        const Dual<2> crest = exp(-apart / reach);
        return {crest, crest.value, 1.0F};
    }

    static auto among(const Dual<2> apart, const Dual<2> reach, const float half_pitch) -> Crease_section {
        const Dual<2> middle = half_pitch / reach;
        const Dual<2> left = max((half_pitch - apart) / reach, 0.0F);
        const float fallen = metal::exp(left.value - middle.value);
        const float returned = metal::exp(-2.0F * middle.value);
        const float steady = -expm1(-2.0F * middle.value) / (1.0F + returned);
        const float whole = 1.0F / (1.0F + returned);
        const float level = fallen * -expm1(-2.0F * left.value);
        const float rate = fallen * (1.0F + metal::exp(-2.0F * left.value));
        return {left.mapped(level, rate, level) * middle.mapped(whole, -whole * steady, whole * (2.0F * steady * steady - 1.0F)), rate * whole, steady};
    }

    auto drawn(const float apart, const float reach) const -> float { return 0.25F * ((1.0F - steady * steady) * apart + reach * (steady - crest.value * rate)); }
};

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [FOLDS]

[[gnu::always_inline]] static inline auto creased(const thread Creased_sheet& sheet, const Sheet_crease crease, const Sheet_stiffness stiffness, const Dual<2> strayed = 0.0F) -> Creased_sheet {
    constexpr float finest = 1.0e-7F;
    const float2 from(crease.from);
    const float2 span = float2(crease.to) - from;
    const float extent = metal::length(span);
    const float2 along = extent > 0.0F ? span / extent : float2(1.0F, 0.0F);
    const float2 normal(-along.y, along.x);
    const auto place = crease.crossing == sheet_crossing_apart ? sheet.flat : sheet.folded;
    const Dual<2> offset = dot(place, normal) - metal::dot(from, normal) + strayed;
    const Dual<2> run = dot(place, along) - metal::dot(from, along);
    const float order = crease.pitch > 0.0F ? metal::rint(offset.value / crease.pitch) : 0.0F;
    const float side = 1.0F - 4.0F * metal::fract(0.5F * order);
    const Dual<2> beside = offset - order * crease.pitch;
    const float pixel = metal::length(beside.slope);
    const float tilt = 0.5F * crease.angle;
    const float rounding = metal::max(metal::abs(tilt) * crease.radius, 0.5F * pixel);
    const float half_pitch = metal::length(float2(0.5F * crease.pitch, rounding));
    const Dual<2> apart = length(beside, Dual<2>(rounding));

    const auto ending = [&] {
        const float reach = metal::max(metal::min(crease.taper, 0.5F * extent), FLT_MIN);
        const Dual<2> left = saturate((0.5F * extent - abs(run - 0.5F * extent)) * (1.0F / reach));
        return left * (2.0F - left);
    };
    const Dual<2> kept = crease.taper > 0.0F ? ending() : Dual<2>(1.0F);
    const Dual<2> reach = kept * stiffness.relaxation;
    const bool raised = reach.value > finest;
    const Crease_section section = !raised ? Crease_section{0.0F, 0.0F, 0.0F} : crease.pitch > 0.0F ? Crease_section::among(apart, reach, half_pitch) : Crease_section::alone(apart, reach);
    const Dual<2> facing = crease.crossing == sheet_crossing_turning ? sheet.facing : Dual<2>(1.0F);
    const float seen = crease.pitch > 0.0F ? frequency_clamp(pixel / crease.pitch) : 1.0F;
    const float ratio = half_pitch / metal::max(reach.value, finest);
    const float power = tilt * tilt * 0.5F * (1.0F - section.steady * section.steady + safe_div(section.steady, ratio));
    const Dual<2> rise = section.crest * reach * facing * (tilt * side * seen);
    const Dual<2> hidden_rise = crease.pitch > 0.0F ? hidden(offset, power, seen) : Dual<2>();

    const float distance = metal::abs(beside.value);
    const float shift = section.drawn(distance, reach.value);
    const float whole = crease.pitch > 0.0F ? 2.0F * distance / crease.pitch * 0.25F * ((1.0F - section.steady * section.steady) * 0.5F * crease.pitch + reach.value * section.steady) : 0.0F;
    const float drawn = metal::copysign((shift - whole) * tilt * tilt * facing.value * facing.value * seen, beside.value);

    const float zone = 0.5F * M_SQRT1_2_F * crease.band / metal::sqrt(M_LN2_F);
    const float spread = metal::length(float2(zone, pixel));
    const auto fading = [&](const float width) { return metal::exp(-0.5F * metal::pow(distance / width, 2.0F)); };
    const float wear = crease.wear * kept.value;
    const Creased_sheet pressed = sheet.worn(wear * fading(spread) * zone / spread, kept.value * fading(metal::length(float2(stiffness.crossing, pixel))));
    const uint own = sheet.count + 1U;
    const bool closer = kept.value > 0.0F && distance < metal::abs(sheet.away.value);

    const auto turned_over = [&]() -> Creased_sheet {
        const Dual<2> turned = 0.5F * crease.pitch + (apart - half_pitch) * side;
        const Dual<2> moved = turned - offset;
        const Dual<2> face = beside * side / length(beside, Dual<2>(stiffness.crossing));
        return with<&Creased_sheet::folded, &Creased_sheet::facing>(pressed, Dual_vector<2, 2>{{{sheet.folded[0] + moved * normal.x, sheet.folded[1] + moved * normal.y}}}, sheet.facing * face);
    };
    const bool folds_over = crease.taper <= 0.0F && crease.crossing != sheet_crossing_apart;
    return with<&Creased_sheet::height, &Creased_sheet::drawn, &Creased_sheet::away, &Creased_sheet::sharpness, &Creased_sheet::run, &Creased_sheet::nearest, &Creased_sheet::count>(
        folds_over ? turned_over() : pressed,
        sheet.height + rise + hidden_rise,
        sheet.drawn + safe_normalize(beside.slope) * drawn,
        select(sheet.away, beside, closer),
        closer ? kept.value : sheet.sharpness,
        select(sheet.run, run, closer),
        closer ? branch(own, as_type<uint>(int(order))) : sheet.nearest,
        own);
}

// --- [CRUSHING]

static inline auto faceted(const Repeating_lattice lattice, const float2 point, const float2 shift, const float rounding, const uint field) -> Dual<2> {
    const float2 at = lattice.inverse * point + shift;
    const float2 cell = metal::floor(at);
    const float2 local = at - cell;
    const bool lower = local.x + local.y < 1.0F;
    const int step = lower ? 1 : -1;
    const int2 corner = int2(cell) + (lower ? 0 : 1);
    const float2 share = lower ? local : 1.0F - local;
    const float3 weights(1.0F - share.x - share.y, share);
    const int nearest = weights.x <= metal::min(weights.y, weights.z) ? 0 : weights.y <= weights.z ? 1 : 2;
    const int3 turned = int3(nearest, (nearest + 1) % 3, (nearest + 2) % 3);
    const metal::float2x2 rate = metal::transpose(lattice.inverse) * float(step);
    const auto placed_on = [&](const int which) { return corner + int2(which == 1 ? step : 0, which == 2 ? step : 0); };
    const auto level = [&](const int2 site) { return 2.0F * unit_draws(lattice.wrapped(site), field).x - 1.0F; };
    const auto weight = [&](const int which) { return Dual<2>(weights[which], which == 0 ? -rate[0] - rate[1] : rate[which - 1]); };
    const int2 far = placed_on(turned.x);
    const int2 first = placed_on(turned.y);
    const int2 second = placed_on(turned.z);
    const float3 heights(level(far), level(first), level(second));
    const Dual<2> inward = weight(turned.x);
    const Dual<2> left = weight(turned.y);
    const Dual<2> right = weight(turned.z);
    const Dual<2> plane = inward * heights.x + left * heights.y + right * heights.z;
    const Dual<2> breadth = left * right * (4.0F * rounding) / squared(left + right);
    const auto rounded = [&] {
        const float kink = heights.x + level(first + second - far) - heights.y - heights.z;
        return plane + squared(breadth - inward) / breadth * (0.25F * kink);
    };
    return inward.value < breadth.value ? rounded() : plane;
}

static inline auto crushed(const thread Creased_sheet& sheet, const Sheet_crushing crushing, const Sheet_stiffness stiffness, const Pattern_period period = {}) -> Creased_sheet {
    constexpr float sixty = M_PI_F / 3.0F;
    constexpr float height_of_triangle = 0.8660254F;
    constexpr float drawn_slope = 1.1547005F;
    constexpr float widest = 0.14F;
    constexpr float irregular = 0.2F;
    constexpr float irregular_span = 2.1F;
    constexpr float border = 0.35F;

    struct Crumpled {
        Dual<2> height = 0.0F;
        float whole = 1.0F;
        float beside = 0.0F;
        Dual<2> away = INFINITY;
        float sharpness = 0.0F;
        Dual<2> run = 0.0F;
        uint name = 0U;
    };

    const Steps<sheet_crushings_limit> steps(crushing.count);
    const float2 place = sheet.flat.value();
    const Surface_location at{float3(place, 0.0F), float3(sheet.flat[0].slope.x, sheet.flat[1].slope.x, 0.0F), float3(sheet.flat[0].slope.y, sheet.flat[1].slope.y, 0.0F)};
    const float pixel = at.footprint();
    const auto triangles = [&](const float span, const float angle) { return repeating(metal::float2x2(bearing(angle) * span, bearing(angle + sixty) * span), period.length); };

    const auto battered = [&]() -> Creased_sheet {
        const float loose = irregular_span * crushing.size;
        const Repeating_lattice coarse = triangles(loose, 0.4F);
        const Dual<2> across = faceted(coarse, place, 0.0F, 0.0F, branch(crushing.seed, 1U)) * (irregular * loose);
        const Dual<2> down = faceted(coarse, place, 0.0F, 0.0F, branch(crushing.seed, 2U)) * (irregular * loose);
        const float2 moved = place + float2(across.value, down.value);
        const metal::float2x2 stretch(float2(1.0F + across.slope.x, down.slope.x), float2(across.slope.y, 1.0F + down.slope.y));
        const float growth = metal::powr(crushing.ratio, 2.0F * (crumpled_hurst - 1.0F));
        const float powers = 2.0F * safe_div(metal::powr(growth, float(steps.count)) - 1.0F, growth - 1.0F, float(steps.count));

        const Crumpled found = fold(steps, Crumpled{}, [&](const uint turn, const Crumpled held) -> Crumpled {
            const uint generation = steps.count - 1U - turn;
            const float span = crushing.size * metal::powr(crushing.ratio, float(generation));
            const float seen = frequency_clamp(pixel / span);
            const float grade = crushing.slope * metal::sqrt(metal::powr(growth, float(generation)) / powers);
            const float reached = metal::mix(1.0F, crushing.evenness, float(generation) / float(metal::max(steps.count, 2U) - 1U));
            const uint field = branch(crushing.seed, 3U + generation);
            const auto mirrored = [&]() -> Crumpled {
                const float4 draw = unit_draws(field, 0U, 0U, 1U);
                const float breadth = 0.5F * metal::max(crushing.width + stiffness.softness * metal::powr(stiffness.thickness * span * span, 1.0F / 3.0F), pixel);
                const Repeating_lattice lattice = triangles(span, math_golden_angle * float(generation) + math_tau * draw.x);
                const Dual<2> guide = faceted(lattice, moved, draw.yz, metal::min(breadth / (height_of_triangle * span), widest), field).pulled_back(stretch) * (grade * span / drawn_slope);
                const Dual<2> from = held.height - guide;
                const float steepness = metal::length(from.slope);
                const Dual<2> crest = length(from, Dual<2>(metal::max(breadth * steepness, FLT_EPSILON * span)));
                const auto patches = [&] {
                    const Dual<2> standard = gradient_noise(branch(field, 1U)).repeating(period.length, crushing.patch)(place, pixel);
                    return smoothstep(-border, border, standard.without_unresolved_variance() + normal_quantile(reached));
                };
                const Dual<2> share = (reached < 1.0F ? patches() : Dual<2>(1.0F)) * seen;
                const float zone = metal::length(float2(crushing.width, stiffness.thickness));
                const float blurred = metal::length(float2(zone, pixel));
                const Dual<2> aside = from.without_unresolved_variance() * safe_div(1.0F, steepness);
                const float away = steepness > 0.0F ? metal::abs(aside.value) : INFINITY;
                const float severity = share.value * -expm1(-metal::pow(safe_div(steepness, crushing.slope), 2.0F));
                const auto fading = [&](const float width) { return metal::exp(-0.5F * metal::pow(metal::min(away / width, 16.0F), 2.0F)); };
                const float beside = severity * fading(metal::length(float2(stiffness.crossing, pixel)));
                const float2 heading(-aside.slope.y, aside.slope.x);
                const bool stronger = beside > held.beside;
                return {
                    held.height + (crest * (draw.w < 0.5F ? -1.0F : 1.0F) - from) * share,
                    held.whole * (1.0F - crushing.wear * severity * fading(blurred) * zone / blurred),
                    metal::max(held.beside, beside),
                    select(held.away, aside, stronger),
                    stronger ? severity : held.sharpness,
                    select(held.run, Dual<2>(metal::dot(place, heading), heading), stronger),
                    stronger ? field : held.name
                };
            };
            const Crumpled next = seen > 0.0F ? mirrored() : held;
            return with<&Crumpled::height>(next, next.height + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, 2.0F * grade * grade * reached * (1.0F - seen * seen)));
        });
        const Creased_sheet ridged = with<&Creased_sheet::height>(sheet.worn(1.0F - found.whole, found.beside), sheet.height + composed<2>(found.height, sheet.flat));
        const auto led = [&] {
            return with<&Creased_sheet::away, &Creased_sheet::sharpness, &Creased_sheet::run, &Creased_sheet::nearest>(
                ridged, composed<2>(found.away, sheet.flat), found.sharpness, composed<2>(found.run, sheet.flat), found.name);
        };
        return found.beside > sheet.beside ? led() : ridged;
    };
    return steps.count > 0U && crushing.slope > 0.0F ? battered() : sheet;
}

#endif
