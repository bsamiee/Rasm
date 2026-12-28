#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float wrinkle_spacing = 2.0155F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) material_tie {
    packed_float2 place PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of the eyelet, nail, knot or sealed corner");
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance to the next one like it, to the right and down, 0 for one alone. Each comes round with a repeating tile")
        USUAL(0.0F, 2.0F);
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius within which it holds the sheet, 0 for none") USUAL(0.002F, 0.015F);
    float pull PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Stretch of the sheet at that radius, which eases with distance") USUAL(0.0F, 0.3F);
} material_tie;

ROWS(material_tie);

typedef struct SUBJECT(form) material_taut_line {
    packed_float2 from PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Point the line starts at, the side slack folds sag away from");
    packed_float2 to PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Point it ends at");
#ifdef __METAL_VERSION__
    auto run() const -> float2 { return float2(to) - float2(from); }

    MEANING("Meters along a way from its start") auto past(const Surface_location& at, const float2 way) const -> Dual<2> { return plane_axis(at, way) - metal::dot(float2(from), way); }

    auto ridge(const Surface_location& at, const float breadth) const -> Dual<2>;
#endif
} material_taut_line;

typedef struct SUBJECT(form) material_slack {
    material_taut_line lines MEANING("Two lines pulled tight, the sheet hanging in folds between them")[2];
    float excess PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Length of the sheet between the lines past the distance between them, 0 for a taut one") USUAL(0.0F, 0.05F);
    float carried PARAMETER(parameter_unit_one, 0.0001F, 1.0F, "Stretch left along the folds, which crowds them as it grows") USUAL(0.005F, 0.1F);
    float fullness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the distance between folds that each rises over, the sheet lying flat in the rest") USUAL(0.2F, 0.7F);
    float broken PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Farthest a fold ends short of the other line, as a share of the distance between them") USUAL(0.0F, 0.7F);
    float ridge PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height the taut lines stand over the sheet") USUAL(0.0F, 0.0005F);
#ifdef __METAL_VERSION__
    auto middle() const -> float2 { return 0.5F * (float2(lines[0].from) + float2(lines[1].from)) + 0.25F * (lines[0].run() + lines[1].run()); }

    auto hung(const Surface_location& at, const float thickness, const uint field) const -> Dual<2>;
#endif
} material_slack;

ROWS(material_slack);

typedef struct ROLE(finish, 0.3F) SUBJECT(form) material_tension {
    material_tie_rows ties MEANING("Places that hold the sheet");
    material_slack_rows slacks MEANING("Places where it was left loose");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Thickness of the sheet once drawn, which a wrinkle's width follows, 0 for the one the sheet itself states") USUAL(0.00001F, 0.001F);
    float opening PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Radius of the hole over that of its metal ring, 0 for ties without an eyelet") USUAL(0.0F, 0.7F);
    packed_float3 ring REFLECTANCE("Color of that ring, linear Rec.709");
    float ring_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that ring") USUAL(0.1F, 0.4F);
    float strain PARAMETER(parameter_unit_one, 0.0F, 5.0F, "Stretch of the sheet between the edges it is pulled over") USUAL(0.0F, 2.5F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of that pull");
    float span PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between those edges, or from tie to tie") USUAL(0.1F, 2.0F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the width a pull takes away that folds into wrinkles, the rest narrowing the sheet") USUAL(0.0F, 0.2F);
    float joining PARAMETER(parameter_unit_one, 0.0F, 2.0F, "How folds join toward a tie: 0 where each runs its whole length alone, 1 where the pull eases with distance, 2 where it stays even")
        USUAL(0.0F, 1.0F);
    float stagger PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Spread in where neighbors join, 0 where all of them join at one distance from the tie") USUAL(0.4F, 0.9F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Farthest a fold runs from its tie before the sheet takes it up, half of them ending within a third of that, 0 for no limit")
        USUAL(0.0F, 0.03F);
    float sag PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Depth the sheet hangs between what holds it, billowing below 0") USUAL(0.0F, 0.05F);
    float banding PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between the thick and thin bands an uneven draw leaves across the pull, 0 for an even one") USUAL(0.0F, 0.1F);
    float yielding PARAMETER(parameter_unit_one, 0.0F, 5.0F, "Stretch at which the plastic begins to whiten") USUAL(0.1F, 2.0F);
    float whitening PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light the voids of a sheet stretched to twice that turn aside, evenly every way") USUAL(0.0F, 40000.0F);
    uint32_t seed SEED("Draw of the wrinkles");
#ifdef __METAL_VERSION__
    auto laid(const Surface_location at, const Pattern_period period, const float stated) const -> struct Taut_sheet;
    MEANING("Substance once it was stretched so far, clouded by the voids that opened") auto drawn(const material_constituent body, const float reached) const -> material_constituent;

    MEANING("Thickness it keeps there over the one it was drawn to") auto thinned(const float reached) const -> float { return (1.0F + strain) / (1.0F + reached); }

    [[gnu::always_inline]] auto eyelet() const -> shading_surface_properties { return material_constituent{.color = ring, .metalness = 1.0F, .roughness = ring_roughness}.surface(); }
#endif
    STAGE
} material_tension;

#ifdef __METAL_VERSION__

struct Taut_sheet {
    Dual<2> rise MEANING("Meters its wrinkles stand over the sheet laid flat, below 0 where it sags") = 0.0F;
    Dual<2> strain = 0.0F;
    Dual<2> hole MEANING("Share of the pixel inside an eyelet") = 0.0F;
    Dual<2> ring = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SLACK]

inline auto material_taut_line::ridge(const Surface_location& at, const float breadth) const -> Dual<2> {
    const float whole = metal::length(run());
    const float2 heading = safe_normalize(run());
    const Dual<2> along = past(at, heading) / whole;
    const auto standing = [&] { return mound(past(at, float2(-heading.y, heading.x)), breadth, at.footprint()) * smoothstep(0.0F, 1.0F, along * (1.0F - along) * 4.0F); };
    return whole > 0.0F && along.value > 0.0F && along.value < 1.0F ? standing() : Dual<2>();
}

inline auto material_slack::hung(const Surface_location& at, const float thickness, const uint field) const -> Dual<2> {
    constexpr float arc = 3.0F / 8.0F;
    constexpr float bump = 105.0F / 128.0F;
    const metal::array<float2, 2> headings{{safe_normalize(lines[0].run()), safe_normalize(lines[1].run())}};
    const float2 fall = safe_normalize(headings[0] + headings[1]);
    const float2 across_top = float2(lines[1].from) - float2(lines[0].from);
    const float2 top = float2(lines[0].from) + 0.5F * across_top;
    const float side = metal::sign(wedge(fall, across_top + 0.5F * (lines[1].run() - lines[0].run())));
    const metal::array<float2, 2> normals{{float2(-headings[0].y, headings[0].x) * side, float2(headings[1].y, -headings[1].x) * side}};
    const Dual<2> first = lines[0].past(at, normals[0]);
    const Dual<2> gap = first + lines[1].past(at, normals[1]);

    const float opening = metal::dot(normals[0] + normals[1], fall);
    const float width = metal::max(0.5F * metal::dot(across_top, normals[0] - normals[1]), 0.0F);
    const float reach = metal::dot(0.5F * (lines[0].run() + lines[1].run()), fall);
    const float stiffness = wrinkle_spacing * metal::sqrt(thickness) * metal::powr(carried, -0.25F);
    const auto widened = [&](const auto place) {
        using metal::max;
        return max(place * opening + width, 0.0F);
    };
    const float rise = 0.5F * fullness;

    const auto folded = [&] {
        const Dual<2> across = first / gap;
        const Dual<2> bow = across * (1.0F - across) * 4.0F;
        const Dual<2> level = plane_axis(at, fall) - metal::dot(top, fall) - gap * bow * metal::sqrt(arc * excess);
        const Dual<2> spacing = sqrt(widened(level) + FLT_MIN) * stiffness;
        const Dual<2> phase = level * 2.0F / (spacing + stiffness * metal::sqrt(width));
        const float most = metal::floor(2.0F * reach / (stiffness * (metal::sqrt(widened(reach)) + metal::sqrt(width))));
        const float number = metal::floor(phase.value);
        const float seen = frequency_clamp(at.footprint() / (fullness * spacing.value));
        const auto fold_at = [&] {
            const float4 draw = unit_draws(field, as_type<uint>(int(number)), 0U);
            const float missing = broken * draw.y;
            const Dual<2> run = (across - missing * float(draw.z > 0.5F)) / (1.0F - missing);
            const Dual<2> beyond = (phase - number - 0.5F - (0.5F - rise) * (2.0F * draw.x - 1.0F)) / rise;
            const Dual<2> crest = squared(max(1.0F - squared(beyond), 0.0F));
            const Dual<2> ending = smoothstep(0.0F, 1.0F, max(run * (1.0F - run) * 4.0F, 0.0F));
            return crest * ending * spacing * (metal::sqrt(bump * excess * rise * (0.4F + 1.2F * draw.w)) * seen);
        };
        const float hanging = metal::smoothstep(0.0F, 1.0F, bow.value) * spacing.value;
        const float lost = 2.0F * excess * (1.0F - 0.5F * broken) * hanging * hanging;
        const float stood = hanging * metal::sqrt(bump * excess * rise);
        const float mean = stood * rise * (16.0F / 15.0F) * (1.0F - seen);
        const float power = stood * stood * rise * (256.0F / 315.0F) * (1.0F - seen * seen);
        const bool inside = level.value > 0.0F && number < most;
        return inside ? fold_at() + with<&Dual<2>::value, &Dual<2>::variance>(hidden(phase, lost, seen), mean, metal::fdim(power, mean * mean)) : Dual<2>();
    };
    const bool between = first.value > 0.0F && first.value < gap.value;
    const Dual<2> folds = excess * fullness > 0.0F && between ? folded() : Dual<2>();
    const float breadth = rise * stiffness * metal::sqrt(widened(0.5F * reach));
    return folds + (ridge > 0.0F ? max(lines[0].ridge(at, breadth), lines[1].ridge(at, breadth)) * ridge : Dual<2>());
}

// --- [TENSION]

[[gnu::always_inline]] inline auto material_tension::laid(const Surface_location at, const Pattern_period period, const float stated) const -> Taut_sheet {
    return by_reference([&]() __attribute__((always_inline)) -> Taut_sheet {
        constexpr float narrowing = 0.45F;
        constexpr float amplitude = M_SQRT2_F * M_1_PI_F;
        constexpr float cell = 0.6F;
        constexpr float unbroken = 0.5F;
        constexpr float contrast = 0.6F;
        constexpr float lobes = 3.0F;
        const float caliper = thickness > 0.0F ? thickness : stated;
        const float stiffness = wrinkle_spacing * metal::sqrt(caliper);
        const auto place = in_plane(at);
        const auto over_ties = [&](const auto start, const auto visit) {
            return fold(Steps<field_rows_limit>(ties.count), start, [&](const uint index, const auto held) {
                const material_tie tie = ties.first[index];
                const float2 step = copy_steps(period, float2(tie.pitch));
                const auto around = [&](const Dual_vector<2, 2> offset, const auto before) {
                    const auto near = [&](const int axis) { return step[axis] > 0.0F ? max(1.0F - squared(offset[axis] / step[axis]), 0.0F) : Dual<2>(1.0F); };
                    return visit(index, tie, offset, near(0) * near(1), before);
                };
                return tie.radius > 0.0F ? over_copies(place - float2(tie.place), step, held, around) : held;
            });
        };
        const auto stretched = [&]() __attribute__((always_inline)) -> Taut_sheet {
            const auto axis = rotation(-direction);
            const Surface_location own = metal::float3x3(float3(axis[0], 0.0F), float3(axis[1], 0.0F), float3(0.0F, 0.0F, 1.0F)) * at;
            const float width = stiffness * metal::sqrt(span) * metal::powr(strain, -0.25F);
            const float height = amplitude * metal::sqrt(gathering * narrowing * strain) * width;
            const Dual<2> folds = height > 0.0F ? undulation(own, float3(unbroken * span, cell * width, 1.0F), branch(seed, 1U)) * (M_SQRT1_2_F * height) : Dual<2>();
            const Dual<2> uneven = banding > 0.0F ? max(1.0F + contrast * undulation(own, float3(banding, 8.0F * banding, 1.0F), branch(seed, 2U)), 0.0F) : Dual<2>(1.0F);
            return {folds, strain * uneven};
        };
        const auto tied = [&](const uint index, const material_tie tie, const Dual_vector<2, 2> offset, const Dual<2> near, const Taut_sheet held) __attribute__((always_inline)) -> Taut_sheet {
            const Dual<2> away = length(offset);
            const Dual<2> eased = away.value > tie.radius ? tie.radius / away : Dual<2>(1.0F);
            const auto gathered = [&] {
                const float scale = stiffness * metal::powr(tie.pull * tie.radius, -0.25F);
                const float settled = metal::max(span, tie.radius);
                const float around_tie = math_tau * metal::powr(settled, 0.25F) / scale;
                const float joined = metal::ceil(0.25F * joining * metal::log2(settled / tie.radius));
                const float fewest = metal::max(metal::rint(around_tie * metal::exp2(-joined)), 1.0F);
                const Dual<2> number = max(powr(away / settled, 0.25F * joining) * around_tie, fewest);
                const Dual<2> doubling = log(number / fewest) * M_LOG2E_F;
                const float octave = metal::floor(doubling.value);
                const float folds_here = fewest * metal::exp2(octave);
                const Dual<2> around = turn(offset[0], offset[1]);
                const float2 draw = unit_draws(seed, index).xy;
                const Dual<2> phase = around * folds_here + (draw.x * metal::exp2(octave) + 0.5F * float(octave > 0.0F));
                const float crest = metal::rint(phase.value);
                const float own = crest - folds_here * metal::floor(crest / folds_here);
                const float start = stagger * unit_draws(seed, index, as_type<uint>(int(octave)), as_type<uint>(int(own))).x;
                const Dual<2> split = smoothstep(start, 1.0F - stagger + start, doubling - octave);
                const Dual<2> wave = mix(cospi(phase * 2.0F), -cospi(phase * 4.0F), split) * (1.0F + contrast * cospi((around * lobes + draw.y) * 2.0F));
                const auto ended = [&]() __attribute__((always_inline)) {
                    const Dual<2> shorter = cospi((around * lobes + draw.y) * 2.0F) + cospi((around * (2.0F * lobes + 1.0F) + draw.x) * 2.0F) - 2.0F;
                    return 1.0F - smoothstep(0.5F, 1.0F, (away - tie.radius) / (exp(shorter * (0.75F * M_LN2_F)) * reach));
                };
                const Dual<2> fading = near / (1.0F + squared(away * safe_div(1.0F, span))) * (reach > 0.0F ? ended() : Dual<2>(1.0F));
                const float share = metal::sqrt(gathering * tie.pull);
                const float width = math_tau * away.value / number.value;
                const float seen = frequency_clamp(at.footprint() / width);
                const Dual<2> height = (amplitude * share * math_tau * tie.radius) / number * fading * smoothstep(tie.radius, 2.0F * tie.radius, away);
                const float slope = 2.0F * share * eased.value * fading.value;
                const float power = (0.5F + 0.25F * contrast * contrast) * height.value * height.value * (1.0F - seen * seen);
                return wave * height * seen + with<&Dual<2>::variance>(at.hidden(slope * slope, seen), power);
            };
            const Dual<2> folds = away.value > tie.radius && tie.pull * gathering > 0.0F ? gathered() : Dual<2>();
            const float hollow = opening * tie.radius;
            const auto ringed = [&](const Taut_sheet sheet) __attribute__((always_inline)) -> Taut_sheet {
                const Dual<2> hole = shape_coverage(away - hollow);
                const Dual<2> crown = 1.0F - squared((away * 2.0F - (tie.radius + hollow)) / (tie.radius - hollow));
                return {sheet.rise + max(crown, 0.0F) * (0.25F * (tie.radius - hollow)), sheet.strain, max(sheet.hole, hole), max(sheet.ring, shape_coverage(away - tie.radius) * (1.0F - hole))};
            };
            const Taut_sheet drawn = with<&Taut_sheet::rise, &Taut_sheet::strain>(held, held.rise + folds, held.strain + tie.pull * eased);
            return opening > 0.0F ? ringed(drawn) : drawn;
        };
        const auto hung = [&] {
            const Dual<2> between = ties.count > 0U ? Dual<2>(1.0F) : 0.5F - 0.5F * cospi(plane_axis(at, bearing(direction)) / span * 2.0F);
            return over_ties(between, [&](const uint, const material_tie, const Dual_vector<2, 2> offset, const Dual<2>, const Dual<2> hanging) __attribute__((always_inline)) {
                return hanging * -expm1(length_squared(offset) * (-4.0F / (span * span)));
            }) * -sag;
        };
        const Taut_sheet drawn = strain * span > 0.0F ? stretched() : Taut_sheet{0.0F, strain};
        const Taut_sheet held = over_ties(drawn, tied);
        const Dual<2> loose = fold(Steps<field_rows_limit>(slacks.count), held.rise, [&](const uint index, const Dual<2> rise) {
            const material_slack slack = slacks.first[index];
            const float2 middle = slack.middle();
            return over_copies(place - middle, period.length, rise, [&](const Dual_vector<2, 2>& offset, const Dual<2> before) {
                return before + slack.hung(at.shifted(float3(offset.value() + middle - at.point.xy, 0.0F)), caliper, branch(branch(seed, 3U), index));
            });
        });
        return with<&Taut_sheet::rise>(held, span > 0.0F && sag != 0.0F ? loose + hung() : loose);
    });
}

inline auto material_tension::drawn(const material_constituent body, const float reached) const -> material_constituent {
    const float returned = whitening * (yielding > 0.0F ? metal::smoothstep(yielding, 2.0F * yielding, reached) : 1.0F);
    const auto voided = [&] {
        const material_constituent own = body.solved();
        const float turned = metal::dot(float3(own.scattering), float3(1.0F / 3.0F));
        return own.attenuating(float3(own.absorption), float3(own.scattering) + returned, own.asymmetry * safe_div(turned, turned + returned));
    };
    return returned > 0.0F ? voided() : body;
}

[[gnu::always_inline]] inline auto material_tension::operator()(const Surface_state held) const -> Surface_state {
    const auto taut = [&]() __attribute__((always_inline)) {
        const Taut_sheet found = laid(held.site, held.period, held.surface.thickness);
        const auto filled = [&] { return drawn(material_constituent::of(held.surface), found.strain.value).filling(held.surface, held.surface.thickness * thinned(found.strain.value)); };
        const auto sheet = held.surface.transmission.a > 0.0F ? filled() : held.surface;
        const auto open = with<&shading_surface_properties::opacity>(sheet, sheet.opacity * (1.0F - found.hole.value));
        return held.with<&Surface_state::surface>(phase_mixed(open, eyelet(), found.ring.value)).raised(found.rise);
    };
    return thickness + held.surface.thickness > 0.0F ? taut() : held;
}

#endif
