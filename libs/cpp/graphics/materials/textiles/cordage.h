#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "yarn.h"
#include "yarn_order.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_cord_strands = 96 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_cord_lay : uint32_t {
    material_cord_lay_twisted MEANING("Strands wind round each other, as in rope, twine and wire rope"),
    material_cord_lay_braided MEANING("Half the strands wind one way round the cord and half the other, as in a sheath"),
    material_cord_lay_plaited MEANING("Each strand travels across a flat band and back")
} material_cord_lay;

typedef struct material_cord_core {
    float diameter PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Diameter the strands close around, 0 where they fill the cord themselves");
    packed_float3 color COLOR("Color where it shows between strands, linear Rec.709");
    material_fiber fiber MEANING("Fibers it is spun from. A core of solid strands is of the substance they are");
} material_cord_core;

typedef struct material_strand_break {
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its thickness a strand loses before it parts, 0 for one that never does") USUAL(0.4F, 0.9F);
    float recoil PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance each parted end draws back") USUAL(0.0F, 0.005F);
    float fray PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of a parted end that comes loose, torn uneven") USUAL(0.0F, 0.02F);
    float spring PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height a parted end stands off its place") USUAL(0.0F, 0.003F);
} material_strand_break;

typedef struct material_strand_wear {
    material_guide depth PARAMETER(
        parameter_unit_meter, 0.0F, 0.1F, "Depth rubbed off the highest places, by the value of a field, as a rail or a pulley does. One value everywhere where it follows no field");
    material_guide breaks PARAMETER(parameter_unit_per_meter, 0.0F, 1000.0F, "Breaks in a meter of strand beside those of rubbing, by the value of a field");
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the natural logarithm of that depth between one strand and the next") USUAL(0.0F, 0.5F);
#ifdef __METAL_VERSION__
    auto rubbed(Surface_state held, float2 crown) const -> struct Rubbed_crowns;
    auto state(struct Rubbed_crowns rubbed, material_strand_break breaking, struct Strand_place place, struct Strand_ends cut) const -> struct Strand_state;
    auto missing(struct Rubbed_crowns rubbed, material_strand_break breaking, float thickness, float spacing) const -> float;
#endif
} material_strand_wear;

typedef struct material_strand_stretch {
    packed_float2 at PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of the stretch. The strand lying there is the one it belongs to");
    float length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length cut out or laid anew, 0 for the strand from end to end") USUAL(0.002F, 0.5F);
    uint32_t cord ENTRY("cords", "Cord laid in its place, none leaving it open");
    uint32_t strands PARAMETER(parameter_unit_one, 0, material_cord_strands, "Strands of the cord cut there from the one in view on, 0 for the whole cord");
} material_strand_stretch;

ROWS(material_strand_stretch);

typedef struct material_cord {
    material_yarn strand MEANING("Yarn, wire, rod or peel of one strand, solid wire of the substance before this stage. A cord of one strand is that yarn");
    material_yarn_dye_rows dyes MEANING("Colors the order names");
    material_yarn_order order MEANING("Colors of the strands in their order round the cord or across the band");
    material_cord_lay lay MEANING("Way the strands cross");
    uint32_t strands PARAMETER(parameter_unit_one, 0, material_cord_strands, "Strands in the cord, below 2 for a single one");
    uint32_t over PARAMETER(parameter_unit_one, 0, 16, "Strands one passes over before it passes under as many, in a braid or a plait");
    float turn PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Length of cord in which a strand comes back to its place, Z above 0") USUAL(0.005F, 0.2F);
    material_cord_core core;
    float clasp PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Thickness twisted strands part around at every crossing, as a pair of weavers around a stake");
    float compression PARAMETER(parameter_unit_one, 0.0F, 0.99F, "Thickness a strand loses to its width where others bear on it") USUAL(0.0F, 0.6F);
    material_strand_break breaking MEANING("How a strand gives way");
#ifdef __METAL_VERSION__
    auto formed() const -> struct Cord_form;
    auto dyed(float2 range) const -> float3;
    auto whole(struct Cord_form form) const -> material_yarn;
    auto strand_at(struct Cord_form form, float2 place) const -> float;
    template <typename State>
    auto sampled(struct Cord_form form, struct Cord_path path, metal::float2x2 footprint, State state_of) const -> Cloth_sample;
    auto sampled(struct Cord_form form, struct Cord_path path, metal::float2x2 footprint) const -> Cloth_sample;
    auto averaged(struct Cord_form form, float2 heading, float rubbed = 0.0F) const -> Cloth_sample;

private:
    auto laid() const -> bool { return strands > 1U && turn != 0.0F; }

    auto circuit() const -> float { return lay == material_cord_lay_braided ? 0.5F * float(strands) : float(strands); }

    auto level(float crossing, float number, float side) const -> float;
    auto phase(struct Cord_form form, float across) const -> float;
#endif
} material_cord;

ROWS(material_cord);

typedef struct material_course_point {
    packed_float3 at PARAMETER(parameter_unit_one, -64.0F, 64.0F, "Place along, across and up");
} material_course_point;

ROWS(material_course_point);

typedef struct material_course {
    material_course_point_rows points MEANING("Points that draw the thread, at least 4. It keeps inside them and turns sharply where one repeats");
#ifdef __METAL_VERSION__
    auto stride(float3 scale) const -> float;
    auto sampled(material_yarn yarn, struct Course_path path, metal::float2x2 footprint) const -> Cloth_sample;
#endif
} material_course;

ROWS(material_course);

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

struct Strand_crown {
    float place MEANING("Meters along the cord to the nearest place it stands highest") = 0.0F;
    float top MEANING("Height it reaches there") = 0.0F;
    float spacing MEANING("Meters from one such place to the next, 0 where none is near") = 0.0F;
    uint key = 0U;
};

struct Strand_place {
    uint key;
    float strand MEANING("Number of the strand in its cord, below 0 for the core");
    Dual<2> along MEANING("Meters along the cord");
    float across MEANING("Place across the strand from -1 to 1");
    float thickness;
    Strand_crown crown;
};

struct Strand_ends {
    Dual<2> apart MEANING("Meters along the cord beyond the nearest cut end, below 0 inside the cut") = 0x1p20F;
    float2 point MEANING("Place sampled");
    float2 heading MEANING("Direction of the cord there");
    float pixel;
    float torn MEANING("Share of its fray a cut end shows, 0 where another cord goes on from it") = 1.0F;
};

struct Strand_state {
    Dual<2> shown = 1.0F;
    Dual<2> loose MEANING("How far it came apart, 1 at a torn end") = 0.0F;
    Dual<2> sprung MEANING("Meters it stands off its place") = 0.0F;
    Dual<2> limit MEANING("Height it was rubbed down to") = 0x1p20F;
};

struct Rubbed_crowns {
    Surface_location at;
    Dual<2> depth MEANING("Meters rubbed off at the texel, its slope along the axes of the cloth");
    float crown MEANING("Height of the highest strand");
    float margin MEANING("Meters an uneven one stands above it");
    bool any = false;

    auto limit(const float2 point, const float share) const -> Dual<2> {
        const Dual<2> lost = max(0.0F, Dual<2>(depth.value + metal::dot(depth.slope, point - at.point.xy), depth.slope)) * share;
        return crown - lost + max(0.0F, margin - lost);
    }

    auto marked(const Surface_state laid, const Cloth_sample sample, const float softness) const -> Surface_state {
        const float level = sample.resolved().height;
        const float touched = any ? metal::saturate(depth.value / softness) * metal::smoothstep(-softness, 0.0F, level - limit(at.point.xy, 1.0F).value) * metal::saturate(sample.cover) : 0.0F;
        return laid.with<&Surface_state::wear>(metal::max(laid.wear, touched));
    }
};

struct Cut_stretch {
    Dual<2> apart MEANING("Meters along the cord beyond the ends of the stretch, below 0 inside it") = 0x1p20F;
    uint cord = 0U;
    uint strands = 0U;
    float length = 0.0F;
    float2 place MEANING("Middle of the stretch along and across the cord") = 0.0F;
};

struct Cord_path {
    Dual<2> along;
    Dual<2> across;
    float2 heading;
    Dual<2> lift = 0.0F;
    uint key;
    float pitch = 0.0F;
    Strand_crown crown = {};
    float round MEANING("Meters after which the cord comes back to its start on a tile, 0 for never") = 0.0F;
};

struct Laid_row {
    float number MEANING("Its number in the tile, the same in every repeat");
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
    float cycle MEANING("Rows after which their order comes back");
    float round MEANING("Meters after which a row comes back to its start on the tile, 0 for never");

    static auto fitted(const float direction, const float step, const float pitch, const Pattern_period period, const float slide = 0.0F, const float cycle = 1.0F) -> Laid_rows {
        const Repeating_lattice repeat = repeating(metal::float2x2(float2(step, 0.0F), float2(slide, pitch) * cycle), period, direction);
        const float length = metal::length(repeat.cell[0]);
        const float2 along = repeat.cell[0] / length;
        const int2 across = repeat.steps[0];
        const int2 down = repeat.steps[1];
        const int rows = repeat.rows();
        const float turns = float(rows > 0 ? metal::abs(across.x * down.y - across.y * down.x) / rows : metal::max(metal::abs(across.x), metal::abs(down.x)));
        return {repeat, rotation(along), length, metal::determinant(repeat.cell) / (length * cycle), metal::dot(repeat.cell[1], along) / cycle, cycle, turns * length};
    }

    auto below(const float2 point, const float offset) const -> float { return metal::floor(metal::dot(point, axes[1]) / pitch - offset); }

    auto row(const float2 point, const float number, const float offset, const uint seed) const -> Laid_row {
        const float before = metal::floor(number / cycle);
        const int2 site = repeat.wrapped(int2(0, int(before)));
        const float2 local = point * axes;
        const float own = float(site.y) * cycle + number - before * cycle;
        return {own, {local.x - number * slide + float(site.x) * step, axes[0]}, {local.y - (number + offset) * pitch, axes[1]}, pcg(uint4(as_type<uint>(int(own)), seed, 0U, 9U))};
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

// --- [WEAR]

static inline auto plane_field(const Surface_location at, const Dual<2> field) -> Dual<2> {
    const metal::float3x3 axes = surface_axes(at);
    return {field.value, metal::float2x2(axes[0].xy, axes[1].xy) * metric_relief(at, field).slope};
}

inline auto material_strand_wear::rubbed(const Surface_state held, const float2 crown) const -> Rubbed_crowns {
    const auto guided = [](const material_guide& guide) { return guide.field != 0U || guide.response.knots.count > 0U; };
    const auto read = [&]() -> Rubbed_crowns { return {held.stock, plane_field(held.stock, depth(held.stock)), crown.x, crown.y, true}; };
    return guided(depth) || guided(breaks) ? read() : Rubbed_crowns{};
}

[[gnu::always_inline]] inline auto material_strand_wear::state(const Rubbed_crowns rubbed, const material_strand_break breaking, const Strand_place place, const Strand_ends cut) const
    -> Strand_state {
    constexpr float splinters = 4.0F;
    const auto told = [&]() -> Strand_state {
        const float share = lognormal(spread, normal_quantile(unit_draws(pcg(uint3(place.key, 0U, 12U))).x));
        const float4 draw = unit_draws(pcg(uint4(place.key, place.crown.key, 1U, 12U)));
        const auto parted = [&]() -> Dual<2> {
            const float2 crest = cut.point + cut.heading * (place.crown.place - place.along.value);
            const auto there = with<&Surface_location::point>(rubbed.at, float3(crest, rubbed.at.point.z));
            const float lost = depth(there).value * share - (rubbed.crown - place.crown.top);
            const bool through = breaking.strength > 0.0F && lost > breaking.strength * place.thickness;
            const bool snapped = draw.x < 1.0F - metal::exp(-breaks(there).value * place.crown.spacing);
            return through || snapped ? abs(place.along - place.crown.place) - breaking.recoil * (0.5F + draw.y) : Dual<2>(0x1p20F);
        };
        const Dual<2> apart = min(cut.apart, rubbed.any && place.crown.spacing > 0.0F ? parted() : Dual<2>(0x1p20F));
        const Dual<2> limit = rubbed.any ? rubbed.limit(cut.point, share) : Dual<2>(0x1p20F);
        const float fray = breaking.fray * (cut.apart.value > apart.value ? 1.0F : cut.torn);
        const auto ended = [&]() -> Strand_state {
            const uint splinter = as_type<uint>(int(metal::floor(splinters * place.across)));
            const float torn = 0.5F * fray * unit_draws(pcg(uint4(place.key, splinter, uint(place.along.value > place.crown.place), 13U))).x;
            const Dual<2> loose = fray > 0.0F ? 1.0F - smoothstep(0.0F, fray, apart) : Dual<2>();
            return {smoothstep(-0.5F * cut.pixel, 0.5F * cut.pixel, apart - torn), loose, breaking.spring * squared(loose), limit};
        };
        return apart.value < fray + cut.pixel ? ended() : Strand_state{.limit = limit};
    };
    return rubbed.any || cut.apart.value < breaking.fray + cut.pixel ? told() : Strand_state{};
}

inline auto material_strand_wear::missing(const Rubbed_crowns rubbed, const material_strand_break breaking, const float thickness, const float spacing) const -> float {
    const float reserve = metal::log(breaking.strength * thickness / rubbed.depth.value);
    const float through = breaking.strength * rubbed.depth.value > 0.0F ? (spread > 0.0F ? normal_survival(reserve / spread + 0.5F * spread) : float(reserve < 0.0F)) : 0.0F;
    const auto gone = [&] { return (1.0F - (1.0F - through) * metal::exp(-breaks(rubbed.at).value * spacing)) * metal::saturate(2.0F * breaking.recoil / spacing); };
    return rubbed.any && spacing > 0.0F ? gone() : 0.0F;
}

// --- [CORDS]

static inline auto wrapped(const float value, const float period) -> float { return value - period * metal::floor(value / period); }

inline auto material_cord::formed() const -> Cord_form {
    const float squash = metal::sqrt(1.0F - compression);
    const float thickness = strand.diameter * squash;
    const float width = strand.diameter / squash;
    const float length = metal::abs(turn);
    const auto twisted = [&]() -> Cord_form {
        const float step = math_tau / circuit();
        const float drawn = math_tau * thickness / length;
        const float tight = metal::min(drawn * drawn, 0.9F * step * step);
        const float opposed = metal::sqrt(1.5F * metal::fdim(tight, 4.0F));
        const float start = strands > 2U ? metal::min(0.5F * tight / metal::tan(0.5F * step), metal::sqrt(tight)) : opposed;
        const float gap = fold(Steps<3U>(start > 0.0F ? 3U : 0U), start, [&](const uint, const float held) {
            const float lean = metal::tan(0.5F * (step - held));
            return metal::clamp(held - (held * (held + 2.0F * lean) - tight) / (2.0F * (held + lean) - held * (1.0F + lean * lean)), 0.0F, step);
        });
        const float leaning = length / math_tau * metal::sqrt(tight - gap * gap) / (2.0F * metal::sin(0.5F * (step - gap)));
        const float radius = metal::max(leaning, 0.5F * (core.diameter + thickness));
        const float depth = metal::max(radius, 0.5F * (clasp + thickness));
        return {radius, depth, radius + 0.5F * strand.diameter, depth + 0.5F * strand.diameter, metal::length(float2(1.0F, math_tau * radius / length))};
    };
    const auto crossed = [&](const float filled) { return filled * length / metal::sqrt(metal::max(length * length - filled * filled, 0.01F * length * length)); };
    const auto braided = [&]() -> Cord_form {
        const float radius = metal::max(crossed(circuit() * width) / math_tau, core.diameter > 0.0F ? 0.5F * core.diameter + thickness : 0.0F);
        return {radius, radius, radius + thickness, radius + thickness, metal::length(float2(1.0F, math_tau * radius / length))};
    };
    const auto plaited = [&]() -> Cord_form {
        const float path = crossed(circuit() * width);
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
    return laid() ? crossing() : Cord_form{0.0F, 0.0F, 0.5F * width, 0.5F * thickness, 1.0F};
}

inline auto material_cord::dyed(const float2 range) const -> float3 { return order_color(order, float3(strand.color), dyes, range); }

inline auto material_cord::whole(const Cord_form form) const -> material_yarn {
    const float whole_diameter = 2.0F * form.rise;
    return laid() ? with<&material_yarn::color, &material_yarn::diameter, &material_yarn::plies, &material_yarn::ply_twist>(
                        strand, packed_float3(dyed(float2(0.0F, float(strands)))), whole_diameter, metal::min(strands, uint(material_yarn_plies)), 1.0F / turn)
                  : strand;
}

inline auto material_cord::level(const float crossing, const float number, const float side) const -> float {
    const float run = float(metal::max(over, 1U));
    const auto banded = [&] {
        const float whole = circuit();
        const float place = wrapped(crossing, 2.0F * whole);
        const bool forward = place < whole;
        const float rank = (forward ? place : 2.0F * whole - place) - 1.0F;
        return place == 0.0F || place == whole ? 0.0F : (wrapped(rank, 2.0F * run) < run) == forward ? 1.0F : -1.0F;
    };
    switch (lay) {
    case material_cord_lay_twisted:
        return 0.0F;
    case material_cord_lay_braided:
        return (wrapped(2.0F * number - crossing, 2.0F * run) < run) == (side > 0.0F) ? 1.0F : -1.0F;
    case material_cord_lay_plaited:
        return banded();
    }
}

inline auto material_cord::phase(const Cord_form form, const float across) const -> float {
    const float lateral = metal::clamp(across / form.radius, -1.0F, 1.0F);
    const float sharpness = 1.0F - 1.0F / float(strands);
    const auto banded = [&] { return metal::acos(metal::clamp(-metal::sin(lateral * metal::asin(sharpness)) / sharpness, -1.0F, 1.0F)); };
    return (lay == material_cord_lay_plaited ? banded() : metal::asin(lateral)) / math_tau;
}

inline auto material_cord::strand_at(const Cord_form form, const float2 place) const -> float {
    const float whole = circuit();
    const auto found = [&](const float side) {
        const float number = metal::rint((side * phase(form, place.y) - place.x / turn) * whole);
        const float raised = level(metal::rint(2.0F * (place.x / turn * whole + number)), number, side);
        return float2(wrapped(number, whole) + (lay == material_cord_lay_braided && side < 0.0F ? whole : 0.0F), raised);
    };
    const auto higher = [&] {
        const float2 first = found(1.0F);
        const float2 second = found(-1.0F);
        return second.y > first.y ? second.x : first.x;
    };
    return !laid() ? 0.0F : lay == material_cord_lay_twisted ? found(1.0F).x : higher();
}

template <typename State>
[[gnu::always_inline]] inline auto material_cord::sampled(const Cord_form form, const Cord_path path, const metal::float2x2 footprint, const State state_of) const -> Cloth_sample {
    constexpr uint beside = 3U;
    constexpr float splay = 0.6F;
    constexpr float thinnest = 0.1F;
    const float flatness = 1.0F - compression;
    const float half_width = 0.5F * strand.diameter * metal::rsqrt(flatness);
    const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));

    const auto worn = [&](const material_yarn yarn, const Yarn_path found, const Strand_place place) -> Yarn_section {
        const Strand_state state = state_of(place);
        const Dual<2> left = state.limit - found.lift + 0.5F * place.thickness;
        const Dual<2> shown = state.shown * smoothstep(0.0F, metal::max(thinnest * place.thickness, FLT_EPSILON), left);
        const float looseness = yarn.fiber.diameter > 0.0F ? metal::mix(yarn.looseness, 1.0F, state.loose.value) : yarn.looseness;
        const auto cut = [&] {
            return yarn_section(with<&material_yarn::looseness>(yarn, looseness),
                with<&Yarn_path::radius, &Yarn_path::lift, &Yarn_path::limit>(found, found.radius * (1.0F + splay * state.loose), found.lift + state.sprung, state.limit),
                footprint)
                .covered(shown);
        };
        return shown.value > 0.0F ? cut() : Yarn_section{};
    };
    const auto alone = [&](const material_yarn yarn, const float3 color, const float squash, const float number, const Strand_crown crown) {
        const float radius = 0.5F * yarn.diameter;
        const Yarn_section section = worn(yarn,
            {.along = path.along, .across = path.across, .heading = path.heading, .lift = path.lift, .flatness = squash, .radius = radius, .key = path.key, .pitch = path.pitch, .round = path.round},
            {path.key, number, path.along, path.across.value * metal::sqrt(squash) / radius, 2.0F * radius * metal::sqrt(squash), crown});
        return section.cover > 0.0F ? shade_yarn_section(yarn, section, color, footprint) * section.area() : Cloth_sample{};
    };

    const auto crossed = [&] {
        const bool flat = lay == material_cord_lay_plaited;
        const bool both = lay != material_cord_lay_twisted;
        const float whole_circuit = circuit();
        const float squash = both ? flatness : 1.0F;
        const float thickness = strand.diameter * metal::sqrt(squash);
        const float bearing_height = both ? 0.5F * thickness : 0.0F;
        const float sharpness = 1.0F - 1.0F / float(strands);
        const float sharpest = metal::asin(sharpness);
        const float rate = math_tau / turn;

        const auto course = [&](const Dual<2> t, const float number, const float side) -> Yarn_crest {
            const Dual<2> phase = t * (1.0F / turn) + number / whole_circuit;
            const Dual<2> place = phase * (2.0F * whole_circuit);
            const float whole = metal::floor(place.value);
            const Dual<2> part = place - whole;
            const float2 levels(level(whole, number, side), level(whole + 1.0F, number, side));
            const float change = bearing_height * (levels.y - levels.x);
            const Dual<2> raised = bearing_height * levels.x + change * (0.5F - 0.5F * cospi(part));
            const Dual<2> climb = (change * M_PI_F * whole_circuit / turn) * cospi(part - 0.5F);
            const float spin = flat ? math_tau : side * math_tau;
            const float2 swing = bearing(spin * phase.value);
            const Dual<2> cosine = phase.mapped(swing.x, -spin * swing.y, -spin * spin * swing.x);
            const Dual<2> sine = phase.mapped(swing.y, spin * swing.x, -spin * spin * swing.y);
            const auto banded = [&]() -> Yarn_crest {
                const Dual<2> bend = sharpness * cosine;
                const float reach = form.radius / sharpest;
                return {t, -reach * asin(bend), raised, 0.5F * strand.diameter, 1.0F, (reach * sharpness * rate) * sine / sqrt(1.0F - squared(bend)), climb};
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
        const auto crown_of = [&](const float number, const float side) -> Strand_crown {
            const float turns = path.along.value / turn + number / whole_circuit;
            const auto raised = [&]() -> float2 {
                const float place = turns * 2.0F * whole_circuit;
                const float below = metal::floor(place);
                const bool2 high(level(below, number, side) > 0.0F, level(below + 1.0F, number, side) > 0.0F);
                const float nearest = metal::all(high) ? metal::rint(place) : high.x ? below : below + 1.0F;
                return float2(0.5F * nearest / whole_circuit, metal::any(high) ? float(metal::max(over, 1U)) / whole_circuit : 0.0F);
            };
            const float2 stand = flat ? raised() : float2(metal::rint(turns), 1.0F);
            return {(stand.x - number / whole_circuit) * turn, path.lift.value + form.rise, stand.y * metal::abs(turn), as_type<uint>(int(metal::rint(2.0F * whole_circuit * stand.x)))};
        };

        const float facing = phase(form, path.across.value);
        const float reach = half_width * (1.0F + strand.looseness) + pixel;
        const auto side_of = [](const uint index) { return index < beside ? 1.0F : -1.0F; };
        const auto number_of = [&](const uint index) { return metal::rint((side_of(index) * facing - path.along.value / turn) * whole_circuit) + float(index % beside) - 1.0F; };
        const auto strand_of = [&](const uint index) { return wrapped(number_of(index), whole_circuit) + (lay == material_cord_lay_braided && index >= beside ? whole_circuit : 0.0F); };
        const auto traced = [&](const uint index) {
            const float side = side_of(index);
            const float number = number_of(index);
            const auto followed = [&] {
                const float own = strand_of(index);
                const Yarn_path found = sample_yarn_crest<6U>([&](const Dual<2> t) { return course(t, number, side); },
                    path.along,
                    path.across,
                    path.along.value - reach,
                    2.0F * reach,
                    form.slant,
                    squash,
                    footprint,
                    pcg(uint3(path.key, uint(own), 8U)).x);
                return worn(strand,
                    with<&Yarn_path::heading, &Yarn_path::lift, &Yarn_path::round>(found, rotation(path.heading) * found.heading, found.lift + path.lift, path.round * form.slant),
                    {found.key, own, found.along / form.slant, found.across.value * metal::sqrt(squash) / found.radius.value, thickness, crown_of(number, side)});
            };
            const bool seen = (index < beside || both) && metal::abs(course(path.along.value, number, side).y.value - path.across.value) < 1.25F * reach * form.slant;
            return seen ? followed() : Yarn_section{};
        };
        const auto sections = collected<2U * beside>(traced);
        const float crown = path.lift.value + form.rise;
        const Cloth_sample outer = composite_yarn_sections(
            sections,
            [&](const uint index) {
                const float place = strand_of(index);
                const Cloth_sample seen = shade_yarn_section(strand, sections[index], dyed(float2(place, place + 1.0F)), footprint);
                return with<&Cloth_sample::open>(seen, 1.0F - fiber_horizon(metal::max(crown - sections[index].height.value, 0.0F), 2.0F * half_width));
            },
            footprint);
        const auto filled = [&] {
            const auto inner = with<&material_yarn::color, &material_yarn::fiber, &material_yarn::diameter, &material_yarn::reach, &material_yarn::drift>(
                material_yarn{}, core.color, core.fiber, core.diameter, 1.0F, 1.0F);
            return outer + alone(inner, float3(core.color), 1.0F, -1.0F, {}) * (1.0F - outer.area());
        };
        return core.diameter > 0.0F && outer.cover < 1.0F ? filled() : outer;
    };
    const bool reached = metal::abs(path.across.value)
                         < form.breadth * (1.0F + strand.looseness + 4.0F * strand.unevenness) + strand.wander * strand.diameter * 4.0F + splay * half_width * float(breaking.fray > 0.0F) + pixel;
    return !laid() ? alone(strand, float3(strand.color), flatness, 0.0F, path.crown) : reached ? crossed() : Cloth_sample{};
}

[[gnu::always_inline]] inline auto material_cord::sampled(const Cord_form form, const Cord_path path, const metal::float2x2 footprint) const -> Cloth_sample {
    return sampled(form, path, footprint, [](const Strand_place) { return Strand_state{}; });
}

inline auto material_cord::averaged(const Cord_form form, const float2 heading, const float rubbed) const -> Cloth_sample {
    constexpr float flank = 0.95F;
    const bool laid_round = laid() && lay != material_cord_lay_plaited;
    const bool both = laid() && lay != material_cord_lay_twisted;
    const auto worn = with<&material_yarn::abrasion>(strand, strand.abrasion + rubbed);
    const float3 color = laid() ? dyed(float2(0.0F, float(strands))) : float3(strand.color);
    const float steepness = metal::copysign(metal::sqrt(form.slant * form.slant - 1.0F), turn) * (laid_round ? M_2_PI_F : 1.0F);
    const auto one = [&](const float side) { return average_yarn_appearance(worn, color, rotation(heading) * metal::normalize(float2(1.0F, side * steepness)), 0.0F, compression); };
    const Cloth_sample mean = both ? one(1.0F) * 0.5F + one(-1.0F) * 0.5F : one(1.0F);
    const float2 aside(-heading.y, heading.x);
    const float rounded = laid_round ? metal::atanh(flank) / flank - 1.0F : 0.0F;
    const float lost = metal::min((2.0F / 3.0F) * worn.abrasion, 0.25F * strand.diameter);
    const float grooved = laid() ? 0.5F * fiber_horizon(0.5F * strand.diameter, strand.diameter) : 0.0F;
    return with<&Cloth_sample::power, &Cloth_sample::height, &Cloth_sample::open>(
        mean, mean.power + rounded * float3(aside * aside, aside.x * aside.y), 0.25F * M_PI_F * form.rise - lost, mean.open * (1.0F - grooved));
}

// --- [STRETCHES]

template <typename Frame>
static inline auto cut_stretch(const material_strand_stretch_rows stretches, const float2 point, const float2 period, const Dual<2> along, const float beside, const Frame frame) -> Cut_stretch {
    return fold(Steps<field_rows_limit>(stretches.count), Cut_stretch{}, [&](const uint index, const Cut_stretch held) {
        const material_strand_stretch stretch = stretches.first[index];
        const float2 at(stretch.at);
        const float2 place = frame(at + period * metal::rint(safe_div(point - at, period)));
        const Dual<2> apart = stretch.length > 0.0F ? abs(along - place.x) - 0.5F * stretch.length : Dual<2>(-0x1p20F);
        return metal::abs(place.y) < beside && apart.value < held.apart.value ? Cut_stretch{apart, stretch.cord, stretch.strands, stretch.length, place} : held;
    });
}

[[gnu::always_inline]] static inline auto strung(const material_cord_rows cords,
    const uint named,
    const Cut_stretch cut,
    const material_strand_wear wear,
    const Rubbed_crowns rubbed,
    const Cord_path path,
    const Strand_ends ends,
    const metal::float2x2 footprint) -> Cloth_sample {
    const bool mended = cut.cord > 0U && cut.apart.value < 0.0F;
    const auto laid = [&](const uint entry) {
        const device material_cord& cord = cords.first[entry];
        const Cord_form form = cord.formed();
        const float first = cut.strands > 0U ? cord.strand_at(form, cut.place) : 0.0F;
        const auto state_of = [&](const Strand_place place) {
            const bool whole = mended || cut.strands == 0U;
            const bool taken = whole || (place.strand >= 0.0F && wrapped(place.strand - first, float(cord.strands)) < float(cut.strands));
            const Dual<2> apart = mended ? -cut.apart : whole || cut.length <= 0.0F ? cut.apart : abs(place.along - cut.place.x) - 0.5F * cut.length;
            return wear.state(mended ? Rubbed_crowns{} : rubbed, cord.breaking, place, taken ? with<&Strand_ends::apart, &Strand_ends::torn>(ends, apart, float(cut.cord == 0U)) : ends);
        };
        return cord.sampled(form, path, footprint, state_of);
    };
    const uint entry = mended ? cut.cord : named;
    return entry > 0U && entry <= cords.count ? laid(entry - 1U) : Cloth_sample{};
}

// --- [COURSES]

inline auto material_course::stride(const float3 scale) const -> float {
    const Steps<field_rows_limit> steps(metal::subsat(points.count, 3U));
    const auto place = [&](const uint index) { return scale * float3(points.first[index].at); };
    const auto measured = [&](const uint index, const float held) { return held + metal::distance(place(index + 1U), place(index + 2U)); };
    return fold(steps, 0.0F, measured) / float(metal::max(steps.count, 1U));
}

[[gnu::always_inline]] inline auto material_course::sampled(const material_yarn yarn, const Course_path path, const metal::float2x2 footprint) const -> Cloth_sample {
    constexpr uint window = 4U;
    const uint spans = metal::subsat(points.count, 3U);
    const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));
    const float reach = 0.5F * yarn.diameter * (1.0F + yarn.looseness) * metal::rsqrt(path.flatness) + pixel;
    const float2 site(path.along.value, path.across.value);

    const auto curve = [&](const Dual<2> t) -> Yarn_crest {
        const uint first = metal::min(uint(metal::max(t.value, 0.0F)), spans - 1U);
        const float f = t.value - float(first);
        const float g = 1.0F - f;
        const auto corner = [&](const uint index) { return float3(points.first[first + index].at); };
        const metal::float4x3 near(corner(0U), corner(1U), corner(2U), corner(3U));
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
            const float2 at = path.scale.xy * float3(points.first[start + point].at).xy;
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
    return fold(Steps<field_rows_limit / window>((spans + window - 1U) / window), Cloth_sample{}, drawn);
}

#endif
