#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "sett.h"
#include "yarn.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_cord_strands = 96, material_course_points = 24 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_cord_lay : uint32_t {
    material_cord_lay_twisted MEANING("Strands wind round each other, as in rope, twine and wire rope"),
    material_cord_lay_braided MEANING("Half the strands wind one way round the cord and half the other, as in a sheath"),
    material_cord_lay_plaited MEANING("Each strand travels across a flat band and back")
} material_cord_lay;

typedef struct material_cord {
    material_yarn strand MEANING("Yarn, wire, rod or peel of one strand. A cord of one strand is that yarn");
    packed_float3 dyes COLOR("Colors the order names, linear Rec.709")[material_sett_dyes];
    packed_float3 filling COLOR("Color of the core where it shows between strands, linear Rec.709");
    material_sett order MEANING("Colors of the strands in their order round the cord or across the band");
    material_cord_lay lay MEANING("Way the strands cross");
    uint32_t strands PARAMETER(parameter_unit_one, 0, material_cord_strands, "Strands in the cord, below 2 for a single one");
    uint32_t over PARAMETER(parameter_unit_one, 0, 16, "Strands one passes over before it passes under as many, in a braid or a plait");
    float turn PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Length of cord in which a strand comes back to its place, Z above 0") USUAL(0.005F, 0.2F);
    float core PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Diameter the strands close around, 0 where they fill the cord themselves");
    float clasp PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Thickness twisted strands part around at every crossing, as a pair of weavers around a stake");
    float compression PARAMETER(parameter_unit_one, 0.0F, 0.99F, "Thickness a strand loses to its width where others bear on it") USUAL(0.0F, 0.6F);
    uint32_t wire PARAMETER(parameter_unit_one, 0, 1, "1 where the strands are drawn from the substance before this stage, as wire from its alloy");
#ifdef __METAL_VERSION__
    auto formed() const -> struct Cord_form;
    auto dyed(float2 range) const -> float3;
    auto whole(struct Cord_form form) const -> material_yarn;
    auto sampled(struct Cord_form form, struct Cord_path path, metal::float2x2 footprint) const -> Cloth_sample;
    auto averaged(struct Cord_form form, float2 heading) const -> Cloth_sample;
    auto laid(Cloth_sample sample, Surface_state held) const -> Surface_state;
    auto hung(Cloth_sample sample, Surface_state held) const -> Surface_state;
#endif
} material_cord;

typedef struct material_course {
    packed_float3 points PARAMETER(
        parameter_unit_one, -64.0F, 64.0F, "Points that draw the thread, along, across and up. The thread keeps inside them and turns sharply where one repeats")[material_course_points];
    uint32_t count PARAMETER(parameter_unit_one, 0, material_course_points, "Points in use, at least 4, 0 for no thread");
#ifdef __METAL_VERSION__
    auto stride(float3 scale) const -> float;
    auto sampled(material_yarn yarn, struct Course_path path, metal::float2x2 footprint) const -> Cloth_sample;
#endif
} material_course;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"

struct Cord_form {
    float radius;
    float depth;
    float breadth;
    float rise;
    float slant;
};

struct Cord_path {
    Dual<2> along;
    Dual<2> across;
    float2 heading;
    Dual<2> lift = 0.0F;
    uint key;
    float pitch = 0.0F;
};

struct Laid_row {
    float number;
    Dual<2> along;
    Dual<2> across;
    uint4 draw;
};

struct Laid_rows {
    Repeating_lattice repeat;
    metal::float2x2 axes;
    float step;
    float pitch;
    float slide;

    static auto fitted(const float heading, const float step, const float pitch, const Pattern_period period) -> Laid_rows {
        const auto turn = rotation(heading);
        const Repeating_lattice repeat = repeating(metal::float2x2(turn[0] * step, turn[1] * pitch), period.length);
        const float length = metal::length(repeat.cell[0]);
        const float2 along = repeat.cell[0] / length;
        return {repeat, rotation(along), length, metal::determinant(repeat.cell) / length, metal::dot(repeat.cell[1], along)};
    }

    auto below(const float2 point, const float offset) const -> float { return metal::floor(metal::dot(point, axes[1]) / pitch - offset); }

    auto row(const float2 point, const float number, const float offset, const uint seed) const -> Laid_row {
        const int2 site = repeat.wrapped(int2(0, int(number)));
        const float2 local = point * axes;
        return {number, {local.x - number * slide + float(site.x) * step, axes[0]}, {local.y - (number + offset) * pitch, axes[1]}, pcg(uint4(as_type<uint>(site.y), seed, 0U, 9U))};
    }
};

struct Course_path {
    Dual<2> along;
    Dual<2> across;
    float2 heading;
    float3 scale;
    float stride;
    float flatness = 1.0F;
    float ground = -0x1p20F;
    uint key;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STACKING]

static inline auto stacked(const Cloth_sample first, const Cloth_sample second, const metal::float2x2 footprint) -> Cloth_sample {
    const auto met = [&] {
        const Cloth_sample a = first.resolved();
        const Cloth_sample b = second.resolved();
        const Dual<2> gap(a.height - b.height, a.grade - b.grade);
        const Dual<2> upper = smoothstep(-0.5F, 0.5F, gap / metal::max(strand_width(gap, footprint).value, FLT_EPSILON));
        return first * (1.0F - (1.0F - upper) * second.area()) + second * (1.0F - upper * first.area());
    };
    return first.cover > 0.0F && second.cover > 0.0F ? met() : first + second;
}

// --- [CORDS]

static inline auto wrapped(const float value, const float period) -> float { return value - period * metal::floor(value / period); }

static inline auto inverted(const metal::float2x2 held) -> metal::float2x2 { return metal::float2x2(float2(held[1].y, -held[0].y), float2(-held[1].x, held[0].x)) * (1.0F / metal::determinant(held)); }

static inline auto arcsine(const Dual<2> sine) -> Dual<2> {
    const float rate = metal::rsqrt(1.0F - sine.value * sine.value);
    return sine.mapped(metal::asin(sine.value), rate, sine.value * rate * rate * rate);
}

inline auto material_cord::formed() const -> Cord_form {
    const float squash = metal::sqrt(1.0F - compression);
    const float thickness = strand.diameter * squash;
    const float width = strand.diameter / squash;
    const float length = metal::abs(turn);
    const float circuit = float(strands);
    const auto twisted = [&]() -> Cord_form {
        const float step = math_tau / circuit;
        const float drawn = math_tau * thickness / length;
        const float tight = metal::min(drawn * drawn, 0.9F * step * step);
        const auto halved = [&](const uint, const float2 span) {
            const float middle = 0.5F * (span.x + span.y);
            return middle * (middle + 2.0F * metal::tan(0.5F * (step - middle))) > tight ? float2(span.x, middle) : float2(middle, span.y);
        };
        const float gap = fold(Steps<20U>(), float2(0.0F, step), halved).x;
        const float leaning = length / math_tau * metal::sqrt(tight - gap * gap) / (2.0F * metal::sin(0.5F * (step - gap)));
        const float radius = metal::max(leaning, 0.5F * (core + thickness));
        const float depth = metal::max(radius, 0.5F * (clasp + thickness));
        return {radius, depth, radius + 0.5F * strand.diameter, depth + 0.5F * strand.diameter, metal::length(float2(1.0F, math_tau * radius / length))};
    };
    const auto crossed = [&](const float filled) { return filled * length / metal::sqrt(metal::max(length * length - filled * filled, 0.01F * length * length)); };
    const auto braided = [&]() -> Cord_form {
        const float radius = metal::max(crossed(0.5F * circuit * width) / math_tau, core > 0.0F ? 0.5F * core + thickness : 0.0F);
        return {radius, radius, radius + thickness, radius + thickness, metal::length(float2(1.0F, math_tau * radius / length))};
    };
    const auto plaited = [&]() -> Cord_form {
        const float path = crossed(circuit * width);
        return {0.25F * path, 0.5F * thickness, 0.25F * path + 0.5F * width, thickness, metal::length(float2(1.0F, path / length))};
    };
    const auto crossing = [&]() -> Cord_form {
        switch (lay) {
        case material_cord_lay_twisted:
            return twisted();
        case material_cord_lay_braided:
            return braided();
        case material_cord_lay_plaited:
            return plaited();
        }
    };
    return strands < 2U || turn == 0.0F ? Cord_form{0.0F, 0.0F, 0.5F * width, 0.5F * thickness, 1.0F} : crossing();
}

inline auto material_cord::dyed(const float2 range) const -> float3 { return sett_mean(order, sett_yarns(order), float3(strand.color), dyes, range); }

inline auto material_cord::whole(const Cord_form form) const -> material_yarn {
    const float whole_diameter = 2.0F * form.rise;
    return form.radius > 0.0F ? with<&material_yarn::color, &material_yarn::diameter, &material_yarn::plies, &material_yarn::ply_twist>(
                                    strand, packed_float3(dyed(float2(0.0F, float(strands)))), whole_diameter, metal::min(strands, uint(material_yarn_plies)), 1.0F / turn)
                              : strand;
}

inline auto material_cord::sampled(const Cord_form form, const Cord_path path, const metal::float2x2 footprint) const -> Cloth_sample {
    constexpr uint beside = 3U;
    const float flatness = 1.0F - compression;
    const float half_width = 0.5F * strand.diameter * metal::rsqrt(flatness);
    const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));

    const auto alone = [&](const material_yarn yarn, const float3 color, const float squash) {
        const Yarn_section section = yarn_section(yarn,
            {.along = path.along, .across = path.across, .heading = path.heading, .lift = path.lift, .flatness = squash, .radius = 0.5F * yarn.diameter, .key = path.key, .pitch = path.pitch},
            footprint);
        return section.cover > 0.0F ? shade_yarn_section(yarn, section, color, footprint) * section.area() : Cloth_sample{};
    };

    const auto crossed = [&] {
        const bool flat = lay == material_cord_lay_plaited;
        const bool both = lay != material_cord_lay_twisted;
        const float circuit = lay == material_cord_lay_braided ? 0.5F * float(strands) : float(strands);
        const float run = float(metal::max(over, 1U));
        const float squash = both ? flatness : 1.0F;
        const float bearing_height = both ? 0.5F * strand.diameter * metal::sqrt(flatness) : 0.0F;
        const float sharpness = 1.0F - 1.0F / float(strands);
        const float sharpest = metal::asin(sharpness);
        const float rate = math_tau / turn;

        const auto level = [&](const float crossing, const float number, const float side) {
            const float place = wrapped(crossing, 2.0F * circuit);
            const bool forward = place < circuit;
            const float rank = (forward ? place : 2.0F * circuit - place) - 1.0F;
            const bool above = flat ? (wrapped(rank, 2.0F * run) < run) == forward : (wrapped(2.0F * number - crossing, 2.0F * run) < run) == (side > 0.0F);
            const bool turning = flat && (place == 0.0F || place == circuit);
            return turning ? 0.0F : above ? 1.0F : -1.0F;
        };
        const auto course = [&](const Dual<2> t, const float number, const float side) -> Yarn_crest {
            const Dual<2> phase = t * (1.0F / turn) + number / circuit;
            const Dual<2> place = phase * (2.0F * circuit);
            const float whole = metal::floor(place.value);
            const Dual<2> part = place - whole;
            const float2 levels = both ? float2(level(whole, number, side), level(whole + 1.0F, number, side)) : float2(0.0F);
            const float change = bearing_height * (levels.y - levels.x);
            const Dual<2> raised = bearing_height * levels.x + change * (0.5F - 0.5F * cospi(part));
            const Dual<2> climb = (change * M_PI_F * circuit / turn) * cospi(part - 0.5F);
            const float spin = flat ? math_tau : side * math_tau;
            const float2 swing = bearing(spin * phase.value);
            const Dual<2> cosine = phase.mapped(swing.x, -spin * swing.y, -spin * spin * swing.x);
            const Dual<2> sine = phase.mapped(swing.y, spin * swing.x, -spin * spin * swing.y);
            const auto banded = [&]() -> Yarn_crest {
                const Dual<2> bend = sharpness * cosine;
                const float reach = form.radius / sharpest;
                return {t, -reach * arcsine(bend), raised, 0.5F * strand.diameter, 1.0F, (reach * sharpness * rate) * sine / sqrt(1.0F - squared(bend)), climb};
            };
            const auto rounded = [&]() -> Yarn_crest {
                const Dual<2> reach = form.radius + raised;
                const Dual<2> facing = sqrt(squared(cosine) + (squash * squash) * squared(sine));
                const float turning = side * rate;
                const float parted = form.depth / form.radius;
                return {
                    t,
                    reach * sine,
                    parted * reach * cosine,
                    0.5F * strand.diameter * facing,
                    1.0F,
                    climb * sine + turning * reach * cosine,
                    parted * (climb * cosine - turning * reach * sine),
                    (0.5F * strand.diameter * (squash * squash - 1.0F) * turning) * sine * cosine / facing
                };
            };
            return flat ? banded() : rounded();
        };

        const float lateral = metal::clamp(path.across.value / form.radius, -1.0F, 1.0F);
        const float phase = (flat ? metal::acos(metal::clamp(-metal::sin(lateral * sharpest) / sharpness, -1.0F, 1.0F)) : metal::asin(lateral)) / math_tau;
        const float reach = half_width * (1.0F + strand.looseness) + pixel;
        const auto side_of = [](const uint index) { return index < beside ? 1.0F : -1.0F; };
        const auto number_of = [&](const uint index) { return metal::rint((side_of(index) * phase - path.along.value / turn) * circuit) + float(index % beside) - 1.0F; };
        const auto place_of = [&](const uint index) { return wrapped(number_of(index), circuit) + (lay == material_cord_lay_braided && index >= beside ? circuit : 0.0F); };
        const auto traced = [&](const uint index) {
            const float side = side_of(index);
            const float number = number_of(index);
            const auto followed = [&] {
                const Yarn_path found = sample_yarn_crest<6U>([&](const Dual<2> t) { return course(t, number, side); },
                    path.along,
                    path.across,
                    path.along.value - reach,
                    2.0F * reach,
                    form.slant,
                    squash,
                    footprint,
                    pcg(uint3(path.key, uint(place_of(index)), 8U)).x);
                return yarn_section(strand, with<&Yarn_path::heading, &Yarn_path::lift>(found, rotation(path.heading) * found.heading, found.lift + path.lift), footprint);
            };
            const bool seen = (index < beside || both) && metal::abs(course(path.along.value, number, side).y.value - path.across.value) < 1.25F * reach * form.slant;
            return seen ? followed() : Yarn_section{};
        };
        const auto sections = collected(traced, metal::make_integer_sequence<uint, 2U * beside>{});
        const float crown = path.lift.value + form.rise;
        const Cloth_sample outer = composite_yarn_sections(
            sections,
            [&](const uint index) {
                const float place = place_of(index);
                const Cloth_sample seen = shade_yarn_section(strand, sections[index], dyed(float2(place, place + 1.0F)), footprint);
                return with<&Cloth_sample::open>(seen, 1.0F - fiber_horizon(metal::max(crown - sections[index].height.value, 0.0F), 2.0F * half_width));
            },
            footprint);
        const auto filled = [&] {
            const auto inner = with<&material_yarn::diameter, &material_yarn::plies, &material_yarn::blend_share, &material_yarn::slubs>(strand, core, 0U, 0.0F, 0.0F);
            return outer + alone(inner, float3(filling), 1.0F) * (1.0F - outer.area());
        };
        return core > 0.0F && outer.cover < 1.0F ? filled() : outer;
    };
    const bool reached = metal::abs(path.across.value) < form.breadth * (1.0F + strand.looseness + 4.0F * strand.unevenness) + strand.wander * strand.diameter * 4.0F + pixel;
    return !reached && form.radius > 0.0F ? Cloth_sample{} : form.radius > 0.0F ? crossed() : alone(strand, float3(strand.color), flatness);
}

inline auto material_cord::averaged(const Cord_form form, const float2 heading) const -> Cloth_sample {
    constexpr float flank = 0.95F;
    const bool laid_round = form.radius > 0.0F && lay != material_cord_lay_plaited;
    const bool both = form.radius > 0.0F && lay != material_cord_lay_twisted;
    const float3 color = form.radius > 0.0F ? dyed(float2(0.0F, float(strands))) : float3(strand.color);
    const float steepness = metal::copysign(metal::sqrt(form.slant * form.slant - 1.0F), turn) * (laid_round ? M_2_PI_F : 1.0F);
    const auto one = [&](const float side) { return average_yarn_appearance(strand, color, rotation(heading) * metal::normalize(float2(1.0F, side * steepness)), 0.0F, compression); };
    const Cloth_sample mean = both ? one(1.0F) * 0.5F + one(-1.0F) * 0.5F : one(1.0F);
    const float2 aside(-heading.y, heading.x);
    const float rounded = laid_round ? metal::atanh(flank) / flank - 1.0F : 0.0F;
    const float worn = metal::min((2.0F / 3.0F) * strand.abrasion, 0.25F * strand.diameter);
    const float grooved = form.radius > 0.0F ? 0.5F * fiber_horizon(0.5F * strand.diameter, strand.diameter) : 0.0F;
    return with<&Cloth_sample::power, &Cloth_sample::height, &Cloth_sample::open>(
        mean, mean.power + rounded * float3(aside * aside, aside.x * aside.y), 0.25F * M_PI_F * form.rise - worn, mean.open * (1.0F - grooved));
}

inline auto material_cord::laid(const Cloth_sample sample, const Surface_state held) const -> Surface_state {
    const Surface_state bedded = sample.bedded(held);
    const auto drawn = [&] {
        const auto lit = sample.lit(held.surface);
        const auto alloy = with<&metal_surface_properties::roughness, &metal_surface_properties::anisotropy>(held.surface, lit.roughness, lit.anisotropy);
        return bedded.with<&Surface_state::surface>(phase_mixed(held.surface, alloy, metal::saturate(sample.cover)));
    };
    return wire != 0U ? drawn() : bedded;
}

inline auto material_cord::hung(const Cloth_sample sample, const Surface_state held) const -> Surface_state {
    const auto lit = sample.lit(held.surface);
    const auto drawn = with<&metal_surface_properties::roughness, &metal_surface_properties::anisotropy, &metal_surface_properties::opacity>(
        held.surface, lit.roughness, lit.anisotropy, held.surface.opacity * metal::saturate(sample.cover));
    return sample.over(held, 0.0F, wire != 0U ? drawn : lit);
}

// --- [COURSES]

inline auto material_course::stride(const float3 scale) const -> float {
    const uint steps = count > 3U ? count - 3U : 0U;
    const auto place = [&](const uint index) { return scale * float3(points[index]); };
    const auto measured = [&](const uint index, const float held) { return held + metal::distance(place(index + 1U), place(index + 2U)); };
    return fold(Steps<material_course_points>(steps), 0.0F, measured) / float(metal::max(steps, 1U));
}

inline auto material_course::sampled(const material_yarn yarn, const Course_path path, const metal::float2x2 footprint) const -> Cloth_sample {
    constexpr uint window = 4U;
    constexpr uint windows = (material_course_points - 3U + window - 1U) / window;
    const uint spans = count > 3U ? metal::min(count, uint(material_course_points)) - 3U : 0U;
    const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));
    const float reach = 0.5F * yarn.diameter * (1.0F + yarn.looseness) * metal::rsqrt(path.flatness) + pixel;
    const float2 site(path.along.value, path.across.value);

    const auto curve = [&](const Dual<2> t) -> Yarn_crest {
        const uint first = metal::min(uint(metal::max(t.value, 0.0F)), spans - 1U);
        const float f = t.value - float(first);
        const float g = 1.0F - f;
        const metal::float4x3 near(float3(points[first]), float3(points[first + 1U]), float3(points[first + 2U]), float3(points[first + 3U]));
        const auto weighed = [&](const float4 weights) { return path.scale * (near * weights); };
        const float3 at = weighed(float4(g * g * g, f * f * (3.0F * f - 6.0F) + 4.0F, g * g * (3.0F * g - 6.0F) + 4.0F, f * f * f) / 6.0F);
        const float3 rate = weighed(0.5F * float4(-g * g, f * (3.0F * f - 4.0F), g * (4.0F - 3.0F * g), f * f));
        const float3 bend = weighed(float4(g, 3.0F * f - 2.0F, 3.0F * g - 2.0F, f));
        const float3 jerk = weighed(float4(-1.0F, 3.0F, -3.0F, 1.0F));
        const auto lane = [&](const int axis) { return t.mapped(at[axis], rate[axis], bend[axis]); };
        const auto change = [&](const int axis) { return t.mapped(rate[axis], bend[axis], jerk[axis]); };
        return {lane(0), lane(1), lane(2), 0.5F * yarn.diameter, change(0), change(1), change(2)};
    };
    const auto drawn = [&](const uint index, const Cloth_sample below) {
        const uint start = index * window;
        const uint length = metal::min(window, spans - start);
        const float4 box = fold(Steps<window + 3U>(length + 3U), float4(INFINITY, INFINITY, -INFINITY, -INFINITY), [&](const uint point, const float4 held) {
            const float2 at = path.scale.xy * float3(points[start + point]).xy;
            return float4(metal::min(held.xy, at), metal::max(held.zw, at));
        });
        const auto followed = [&] {
            const Yarn_path found = sample_yarn_crest<2U * window>(curve, path.along, path.across, float(start), float(length), path.stride, path.flatness, footprint, path.key);
            const Yarn_section section = yarn_section(yarn, with<&Yarn_path::heading>(found, rotation(path.heading) * found.heading), footprint);
            const Dual<2> shown = smoothstep(-0.5F * yarn.diameter, 0.0F, found.lift - path.ground);
            const Yarn_section seen = section.covered(shown);
            const auto shaded = [&] { return shade_yarn_section(yarn, seen, float3(yarn.color), footprint) * seen.area(); };
            return seen.cover > 0.0F ? stacked(below, shaded(), footprint) : below;
        };
        return metal::all(site > box.xy - reach) && metal::all(site < box.zw + reach) ? followed() : below;
    };
    return fold(Steps<windows>((spans + window - 1U) / window), Cloth_sample{}, drawn);
}

#endif
