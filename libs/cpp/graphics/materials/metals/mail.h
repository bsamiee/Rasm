#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/fibers/interlacing.h"
#include "graphics/materials/tooling/tool_marks.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LINKS]

typedef struct SUBJECT(form) material_link_wire {
    float width PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Width of the wire across the link, seen on a link lying flat") USUAL(0.0005F, 0.008F);
    float thickness PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Thickness of the wire through the link") USUAL(0.0005F, 0.008F);
    float crown PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of the thickness a hammered face loses from its middle to its edges") USUAL(0.0F, 0.4F);
    float rounding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius of its edges over half its thinner side, 1 for drawn wire and 0 for a link punched from plate");
#ifdef __METAL_VERSION__
    auto half_size() const -> float2 { return 0.5F * float2(width, thickness); }

    auto edge(const float2 half_section) const -> float { return metal::max(rounding, 1.0F / 32.0F) * metal::min(half_section.x, half_section.y); }
#endif
} material_link_wire;

typedef struct SUBJECT(form) material_link_join {
    float place PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Place of the join around the link, from its right end over its lower side");
    float stray PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Standard deviation of that place from link to link") USUAL(0.0F, 0.1F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Length over which the ends lap or were upset at a weld, 0 for a link punched whole or butted") USUAL(0.0F, 0.01F);
    float swell PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Width the hammer added there over the width of the wire, its edges squared as far as it spread") USUAL(0.0F, 1.3F);
    float bias PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shape of that lap: 0 running out into the wire both ways, 1 a teardrop round and blunt past its rivet");
    float point PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shape of the end that lies on top, 0 round and 1 cut to a point");
    float step PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Rise of that end over the lower, over the thickness, 0 for ends welded into one");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Cut left between two butted ends, 0 for none") USUAL(0.0F, 0.0003F);
    field_section head MEANING("Section of the rivet head from its middle out, over its radius");
    float rivet PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius of that head, 0 for none") USUAL(0.0002F, 0.001F);
#ifdef __METAL_VERSION__
    auto broad(const float width) const -> float { return 0.5F * width * (1.0F + swell); }

    auto widest(const float width) const -> float { return bias * metal::max(0.5F * length - broad(width), 0.0F); }

    auto spread(const float along, const float width) const -> float;
#endif
} material_link_join;

typedef struct SUBJECT(form) material_link {
    material_link_wire wire;
    material_link_join join;
    packed_float2 place PARAMETER(parameter_unit_one, -1.0F, 2.0F, "Middle of the link in the cell, over its size");
    float rise PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Height of that middle over the plane of the mail");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of its straight sides, which it leans about");
    float lean PARAMETER(parameter_unit_radian, -1.5708F, 1.5708F, "Lean about that direction, 0 lying flat, a quarter turn standing and above 0 with its lower side proud");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of its round ends at the middle of the wire, 0 for no link") USUAL(0.001F, 0.02F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of the straight sides between those ends, 0 for a ring") USUAL(0.0F, 0.05F);
#ifdef __METAL_VERSION__
    auto around() const -> float { return math_tau * radius + 2.0F * length; }

    auto extent() const -> float2 { return float2(0.5F * length, 0.0F) + radius + 0.5F * wire.width; }

    auto crossing(const float2 at, const struct Link_pose pose, const float side) const -> struct Link_crossing;
    auto separation(const float3 at, const struct Link_pose pose) const -> float;
#endif
} material_link;

ROWS(material_link);

// --- [MAIL]

typedef struct ROLE(finish, 0.1F) SUBJECT(pattern) material_mail {
    material_link_rows links MEANING("Links of one cell, the rows of mail repeating it. A chain is a cell of two links as wide as the pitch of both");
    material_guide fall PARAMETER(
        parameter_unit_meter, -1000.0F, 1000.0F, "Distance below the upper edge, whose lines the rows follow, as round a neck or across a shoulder. Straight down where it follows no field");
    material_guide around PARAMETER(
        parameter_unit_meter, -1000.0F, 1000.0F, "Distance along the rows, as a turn about a neck gives it, so links spread where rows widen. Straight where it follows no field");
    packed_float2 opening PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Distance between rows at the hem and high above it, where the mail below pulls them apart, over that of the cell, 0 for the same")
        USUAL(0.7F, 1.1F) LANES("hem", "above");
    float length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance from that edge down to the hem, 0 for rows as far apart everywhere") USUAL(0.05F, 1.0F);
    float hanging PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Height above the hem over which they come 0.63 of the way from one to the other") USUAL(0.05F, 0.5F);
    float closing PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "How far rows close where links spread along them past what their rings give, 0 for rows that keep their distance and 1 for rings pulled tight");
    float closest PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Least distance they close to, over that of the cell, where links lie on each other") USUAL(0.3F, 0.6F);
    packed_float2 answer PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Step over the cell at which every link comes again, leaning the other way and joined at its other end, as the next row does. 0 for links that stand as listed");
    packed_float2 cell PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Width of that cell along a row and height across the rows") USUAL(0.004F, 0.05F);
    float shift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of each row of cells over the one before, over their width");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the rows run in");
    float tolerance PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of a link from its place") USUAL(0.0F, 0.0004F);
    float slack PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Standard deviation of its lean, and of the direction a ring leans about") USUAL(0.0F, 0.12F);
    float turned PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of links put in the other way round, their join at the other end") USUAL(0.0F, 0.3F);
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Standard deviation of a link closed by hand from a true circle, over its radius") USUAL(0.0F, 0.04F);
    float drift PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of whole rows from their line as the mail hangs") USUAL(0.0F, 0.003F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance over which rows drift") USUAL(0.03F, 0.5F);
    float coil PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of the wire links are cut from, which gives each its own marks and tone") USUAL(0.0F, 10.0F);
    uint32_t seed SEED("Draw of the links");
#ifdef __METAL_VERSION__
    auto kinds() const -> uint { return metal::any(float2(answer) != 0.0F) ? 2U * links.count : links.count; }

    auto link(const uint index) const -> material_link;

    auto spacings() const -> metal::array<shading_pattern_steps, 1>;

    auto rows(const Dual<2> down, const float2 spread) const -> Dual<2>;

private:
    auto taken_in(const Dual<2> down, const float2 spread) const -> Dual<2>;

public:
#endif
    STAGE
} material_mail;

static_assert(sizeof(material_link) == 112U && sizeof(material_mail) == 240U && alignof(material_mail) == 8U);

#ifdef __METAL_VERSION__

struct Link_pose {
    float3 center MEANING("Meters from the place in view, along the rows, across them and out");
    float2 heading;
    float2 lean MEANING("Cosine and sine");
    float2 oval MEANING("Departure from a true circle in meters, turning twice around the link");
    float seat MEANING("Share of the way around at which it was joined");
    float hand MEANING("Side the upper end laps from");
    float tone;
    uint key;

    auto across(const float2 place = 0.0F) const -> float2 {
        const float2 offset = place - center.xy;
        return float2(metal::dot(offset, heading), wedge(heading, offset));
    }

    auto strayed(const float2 spoke) const -> float { return metal::dot(oval, float2(spoke.x * spoke.x - spoke.y * spoke.y, 2.0F * spoke.x * spoke.y)); }
};

struct Link_crossing {
    float3 normal MEANING("Of the surface in view, along the heading, across it and up") = float3(0.0F, 0.0F, 1.0F);
    float rise MEANING("Height over the middle of the link") = -INFINITY;
    float outside MEANING("Meters beyond the outline seen from above") = INFINITY;
    float2 beside MEANING("Change of that distance along the heading and across it") = 0.0F;
    float facing MEANING("Cosine between the surface and the broad face of the wire") = 0.0F;
};

struct Link_fragment {
    Dual<2> height;
    Dual<2> area;
    Dual<2> along;
    Dual<2> offset;
    float3 point;
    float3 normal;
    float thickness;
    bool riveted;
    uint key;
    uint link;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [JOINS]

inline auto material_link_join::spread(const float along, const float width) const -> float {
    const float largest = broad(width);
    const float middle = widest(width);
    const float from = along - middle;
    const float round = metal::sqrt(metal::max(largest * largest - from * from, 0.0F)) - 0.5F * width;
    const float eased = 1.0F - metal::smoothstep(0.0F, 0.5F * length + metal::copysign(middle, -from), metal::abs(from));
    return from > 0.0F ? metal::mix(eased, safe_div(metal::max(round, 0.0F), largest - 0.5F * width), bias) : eased;
}

// --- [RAYS]

inline auto material_link::crossing(const float2 at, const Link_pose pose, const float side) const -> Link_crossing {
    constexpr float grazing = 1.0F / 16.0F;
    constexpr float least = 0x1p-12F;
    constexpr float overrun = 0.25F;
    const float2 leaned = pose.lean;
    const float straight = 0.5F * length;
    const float run = metal::clamp(at.x, -straight, straight);
    const float reach = at.x - run;
    const float2 half_wire = wire.half_size();
    const float start = side * metal::sqrt(metal::max(radius * radius - reach * reach, 0.0F));
    return fold(Steps<3U>(), Link_crossing{.rise = start * leaned.y}, [&](const uint, const Link_crossing before) -> Link_crossing {
        const float lower = side * (at.y * leaned.x + before.rise * leaned.y);
        const float down = side * metal::max(lower, 0.0F);
        const float span = metal::length(float2(reach, down));
        const float2 spoke = span > 0.0F ? float2(reach, down) / span : float2(0.0F, side);
        const float whole = around();
        const float beside = radius * metal::precise::atan2(spoke.y, spoke.x) + side * (straight - run) - pose.seat * whole;
        const float swollen = 1.0F + (join.length > 0.0F ? join.swell * join.spread(pose.hand * (beside - whole * metal::rint(beside / whole)), wire.width) : 0.0F);
        const float half_width = half_wire.x * swollen;

        const float2 spot(span - radius - pose.strayed(spoke), before.rise * leaned.x - at.y * leaned.y);
        const float share = metal::clamp(spot.x / half_width, -1.0F, 1.0F);
        const float face = half_wire.y * (1.0F - wire.crown * share * share);
        const float corner = wire.edge(float2(half_width, face)) / swollen;
        const float2 core = float2(half_width, face) - corner;
        const float2 ray(spoke.y * leaned.y, leaned.x);
        const float pace = metal::max(metal::length(ray), grazing);
        const float2 unit = ray / pace;

        const float to_face = (face - spot.y) / metal::max(ray.y, least);
        const float meets = spot.x + to_face * ray.x;
        const float ahead = ray.x < 0.0F ? -1.0F : 1.0F;
        const float to_side = (ahead * half_width - spot.x) / (ahead * metal::max(metal::abs(ray.x), least));
        const float height = spot.y + to_side * ray.y;
        const bool level = metal::abs(meets) <= core.x;
        const bool onward = meets * ahead > 0.0F;
        const bool flank = !level && onward && metal::abs(height) <= core.y;
        const float2 middle(metal::copysign(core.x, meets), onward && height < 0.0F ? -core.y : core.y);
        const float2 toward = middle - spot;
        const float past = wedge(unit, toward);
        const float to_corner = (metal::dot(toward, unit) + metal::sqrt(metal::max(corner * corner - past * past, 0.0F))) / pace;
        const float travel = level ? to_face : flank ? to_side : to_corner;
        const float2 rounded = safe_normalize(spot + travel * ray - middle);
        const float2 normal = level ? metal::normalize(float2(2.0F * wire.crown * half_wire.y * share / half_width, 1.0F)) : flank ? float2(ahead, 0.0F) : rounded;

        const float aside = spot.x * unit.y - spot.y * unit.x;
        return {
            .normal = float3(normal.x * spoke.x, normal.x * spoke.y * leaned.x - normal.y * leaned.y, normal.x * spoke.y * leaned.y + normal.y * leaned.x),
            .rise = before.rise + travel,
            .outside = lower < -overrun * half_wire.y ? INFINITY : metal::abs(aside) - (core.x * metal::abs(unit.y) + core.y * metal::abs(unit.x) + corner),
            .beside = metal::copysign(1.0F, aside) * float2(leaned.x * spoke.x, spoke.y) / pace,
            .facing = metal::abs(normal.y)
        };
    });
}

inline auto material_link::separation(const float3 at, const Link_pose pose) const -> float {
    const float2 local = pose.across(at.xy);
    const float up = at.z - pose.center.z;
    const float2 plane(local.x, local.y * pose.lean.x + up * pose.lean.y);
    const float2 spoke(plane.x - metal::clamp(plane.x, -0.5F * length, 0.5F * length), plane.y);
    const float corner = wire.edge(wire.half_size());
    const float2 beyond = metal::abs(float2(metal::length(spoke) - radius, up * pose.lean.x - local.y * pose.lean.y)) - (wire.half_size() - corner);
    return metal::length(metal::max(beyond, 0.0F)) + metal::min(metal::max(beyond.x, beyond.y), 0.0F) - corner;
}

// --- [MAIL]

inline auto material_mail::spacings() const -> metal::array<shading_pattern_steps, 1> { return {{{float2(cell[0], 0.0F), float2(shift * cell[0], cell[1]), direction}}}; }

inline auto material_mail::link(const uint index) const -> material_link {
    const uint kind = index % kinds();
    const material_link own = links.first[kind % links.count];
    return kind < links.count ? own
                              : with<&material_link::place, &material_link::lean, &material_link::join>(
                                    own, packed_float2(float2(own.place) + float2(answer)), -own.lean, with<&material_link_join::place>(own.join, 1.0F - own.join.place));
}

MEANING("Fall the rows above the hem would take with links as far apart as listed. Spread is their distance along a row over that, then its change in a meter of fall") inline auto
material_mail::taken_in(const Dual<2> down, const float2 spread) const -> Dual<2> {
    constexpr float outer = 0.7745967F;
    const material_link own = links.first[0];
    const float2 step = metal::any(float2(answer) != 0.0F) ? float2(answer) : links.count > 1U ? float2(links.first[1].place) - float2(own.place) : float2(0.0F);
    const float2 way = step * float2(cell);
    const float taut = 2.0F * own.radius - own.wire.width;
    const float least = metal::max(closest, 1.0F / 64.0F);
    const auto packed = [&](const float from) {
        const float wide = way.x * (spread.x + spread.y * (from - down.value));
        const float apart = metal::sqrt(metal::clamp(safe_div(taut * taut - wide * wide, way.y * way.y, 1.0F), least * least, 1.0F));
        return 1.0F / metal::mix(1.0F, apart, closing);
    };
    const float half_way = 0.5F * (length - down.value);
    const float middle = down.value + half_way;
    const float counted = half_way * (5.0F * (packed(middle - outer * half_way) + packed(middle + outer * half_way)) + 8.0F * packed(middle)) / 9.0F;
    return down.mapped(length - counted, packed(down.value));
}

inline auto material_mail::rows(const Dual<2> fallen, const float2 spread) const -> Dual<2> {
    const Dual<2> down = closing * float(links.count) > 0.0F ? taken_in(fallen, spread) : fallen;
    const float2 ends = metal::select(float2(opening), float2(1.0F), float2(opening) <= 0.0F);
    const float above = length - down.value;
    const float height = metal::max(above, 0.0F);
    const float near = hanging > 0.0F ? metal::exp(-height / hanging) : 0.0F;
    const float apart = metal::mix(ends.y, ends.x, near);
    const float counted = metal::min(above, 0.0F) / ends.x + (height + hanging * metal::log(apart / ends.x)) / ends.y;
    return length > 0.0F ? down.mapped(-counted, 1.0F / apart, safe_div((ends.y - ends.x) * near, hanging * apart * apart)) : down;
}

[[gnu::always_inline]] inline auto material_mail::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint visits = 1024U;
    constexpr int widest = 3;
    constexpr float farthest = 3.0F;
    constexpr float shaded = 0.8F;

    struct Extent {
        float2 reach = 0.0F;
        float2 levels = 0.0F;
        float area = 0.0F;
        float steep = 0.0F;
        float finest = INFINITY;
    };

    struct Beside {
        float contact;
        float shade;
    };

    const bool draped = fall.stated() || length > 0.0F;
    const Repeating_lattice lattice = repeating(spacings()[0], draped || around.stated() ? Pattern_period() : held.period.on(held.stock));
    const metal::float2x2 axes = metal::transpose(lattice.stated);
    const auto guided = [&](const material_guide& guide, const int axis)
                            __attribute__((always_inline)) { return guide.stated() ? guide(held.stock).without_unresolved_variance() : plane_axis(held.stock, axes[axis]); };
    const Dual<2> course = guided(around, 0);
    const Dual<2> drop = guided(fall, 1);
    const auto spreading = [&]() -> float2 {
        const Dual<2> way = metric_relief(held.stock, course);
        const float steep = metal::length(way.slope);
        const float2 heading = safe_normalize(metric_relief(held.stock, drop).slope);
        return {safe_div(1.0F, steep, 1.0F), -safe_div(metal::dot(way.slope, way.curvature * heading), steep * steep * steep)};
    };
    const Strand_guide laid{course, rows(drop, closing > 0.0F ? spreading() : float2(1.0F, 0.0F)), false};
    const auto meters = [&](const Dual<2> way) { return safe_div(1.0F, metal::length(metric_relief(held.stock, way).slope), 1.0F); };
    const float2 scale(meters(laid.along), meters(laid.across));
    const auto leaning = [&](const material_link own) { return metal::copysign(metal::acos(metal::min(metal::cos(own.lean) * (draped ? scale.y : 1.0F), 1.0F)), own.lean); };

    const auto linked = [&](const Extent extent) __attribute__((always_inline)) -> Surface_state {
        const float2 size(cell);
        const auto swayed = [&](const uint stream) { return drift > 0.0F ? undulation(laid.location(), float3(reach), branch(seed, stream)) * drift : Dual<2>(); };
        const Dual<2> along = laid.along + swayed(1U);
        const Dual<2> across = laid.across + swayed(2U);
        const float2 site(along.value, across.value);
        const Dual<2> right_of = (along - site.x) * scale.x;
        const Dual<2> below_of = (across - site.y) * scale.y;
        const metal::float2x2 pixels = inverted(metal::transpose(metal::float2x2(right_of.slope, below_of.slope)));
        const float3 bends = held.stock.normal() * held.stock.curvature;
        const auto proud = [&](const float2 beside) __attribute__((always_inline)) {
            const float2 away = pixels * beside;
            return -0.5F * metal::dot(bends, float3(away.x * away.x, 2.0F * away.x * away.y, away.y * away.y));
        };
        const float pixel = held.stock.footprint();
        const float seen = frequency_clamp(pixel / extent.finest);

        const float line = metal::floor(site.y / size.y);
        const int2 home(int(metal::floor(site.x / size.x - shift * line)), int(line));
        const int2 half_window = int2(metal::clamp(metal::ceil(extent.reach / (size * scale)), 1.0F, float(widest)));
        const int2 window = 2 * half_window + 1;
        const uint count = uint(window.x * window.y) * kinds();

        const auto posed = [&](const uint index, const material_link own) -> Link_pose {
            const int number = int(index / kinds());
            const int2 own_cell = home + int2(number % window.x, number / window.x) - half_window;
            const uint4 words = pcg(uint4(as_type<uint2>(lattice.wrapped(own_cell)), seed, index % kinds()));
            const float4 stray = metal::clamp(normal_quantile(unit_draws(words)), -farthest, farthest);
            const float4 draw = unit_draws(pcg(words));
            const float4 further = unit_draws(branch(words.x, 1U));
            const float ringed = slack * safe_div(own.radius, own.radius + own.length) * normal_quantile(further.y);
            const float2 middle = float2(float(own_cell.x) + shift * float(own_cell.y), float(own_cell.y)) + float2(own.place);
            const float2 place = (middle * size - site) * scale + tolerance * stray.xy;
            return {
                .center = float3(place, own.rise + proud(place)),
                .heading = bearing(own.direction + ringed),
                .lean = bearing(metal::clamp(leaning(own) + slack * stray.z, -M_PI_2_F, M_PI_2_F)),
                .oval = irregularity * own.radius * stray.w * bearing(math_tau * draw.x),
                .seat = metal::fract((further.x < turned ? 0.5F - own.join.place : own.join.place) + own.join.stray * normal_quantile(draw.y)),
                .hand = draw.z < 0.5F ? -1.0F : 1.0F,
                .tone = draw.w,
                .key = words.x
            };
        };
        const auto within = [&](const material_link& own, const Link_pose pose, const float2 at, const float margin) {
            const float2 half_extent = own.extent();
            const float2 bounds(half_extent.x, half_extent.y * pose.lean.x + 0.5F * own.wire.thickness * metal::abs(pose.lean.y));
            return own.radius > 0.0F && metal::all(metal::abs(at) < bounds * (1.0F + farthest * irregularity) + own.join.swell * own.wire.width + margin);
        };

        const auto drawn = [&](const uint place) __attribute__((always_inline)) -> Link_fragment {
            const material_link own = link(place >> 1U);
            const Link_pose pose = posed(place >> 1U, own);
            const float side = (place & 1U) != 0U ? -1.0F : 1.0F;
            const Dual<2> right = right_of - pose.center.x;
            const Dual<2> below = below_of - pose.center.y;
            const Dual<2> u = right * pose.heading.x + below * pose.heading.y;
            const Dual<2> v = below * pose.heading.x - right * pose.heading.y;
            const Link_crossing hit = own.crossing(float2(u.value, v.value), pose, side);
            const float2 half_wire = own.wire.half_size();
            const float flattest = metal::min(metal::sqrt(0.5F * pixel / metal::min(half_wire.x, half_wire.y)), 0.5F);
            const Dual<2> rise(hit.rise, -(hit.normal.x * u.slope + hit.normal.y * v.slope) / metal::max(hit.normal.z, flattest));
            const Dual<2> outside(hit.outside, hit.beside.x * u.slope + hit.beside.y * v.slope);
            const Dual<2> down = v * pose.lean.x + rise * pose.lean.y;

            const float straight = 0.5F * own.length;
            const float run = metal::clamp(u.value, -straight, straight);
            const Dual<2> reached = metal::abs(u.value) < straight ? Dual<2>() : u - run;
            const Dual<2> passed = metal::abs(u.value) < straight ? u : Dual<2>(run);
            const Dual<2> offset = ::length(reached, down) - own.radius;
            const float whole = own.around();
            const Dual<2> round = turn(reached, down) * (math_tau * own.radius) + (straight - passed) * side - pose.seat * whole;
            const Dual<2> beside = (round - whole * metal::rint(safe_div(round.value, whole))) * pose.hand;

            const material_link_join join = own.join;
            const float half_lap = 0.5F * join.length;
            const auto lapped = [&]() __attribute__((always_inline)) {
                const float blunt = metal::min(0.9F * join.broad(own.wire.width), half_lap);
                const Dual<2> beyond = max(beside - (half_lap - blunt), 0.0F);
                const Dual<2> tongue = mix(::length(beyond, offset), beyond + abs(offset), Dual<2>(join.point)) - blunt;
                return shape_coverage(tongue) * smoothstep(-half_lap, -0.4F * half_lap, beside) * (join.step * own.wire.thickness);
            };
            const auto cut = [&] {
                constexpr float slanted = 0.35F;
                constexpr float deep = 0.7F;
                return outline_coverage(beside + offset * slanted, join.gap) * (-deep * own.wire.thickness);
            };
            const Dual<2> ended = (half_lap * join.step > 0.0F ? lapped() : Dual<2>()) + (join.gap > 0.0F ? cut() : Dual<2>());
            const Dual<2> from = join.rivet > 0.0F ? ::length(beside - join.widest(own.wire.width), offset) : Dual<2>(INFINITY);
            const Dual<2> worked = join.rivet > 0.0F ? ended + join.head(from, join.rivet) : ended;
            constexpr float shallowest = 0.35F;
            const Dual<2> height = pose.center.z + rise + worked * (hit.facing * hit.facing / metal::max(hit.normal.z, shallowest));
            const float3 normal(hit.normal.x * pose.heading - hit.normal.y * float2(pose.heading.y, -pose.heading.x), hit.normal.z);
            return {
                .height = height,
                .area = shape_coverage(outside),
                .along = beside + coil * pose.tone,
                .offset = offset,
                .point = float3(0.0F, 0.0F, height.value),
                .normal = normal,
                .thickness = own.wire.thickness,
                .riveted = from.value < join.rivet,
                .key = pose.key,
                .link = (place >> 1U) % kinds()
            };
        };

        const auto resolved = [&]() __attribute__((always_inline)) -> Surface_state {
            const auto ranked = fold(Steps<visits>(count), Ranking<4U>{}, [&](const uint index, const Ranking<4U> before) {
                const material_link own = link(index);
                const Link_pose pose = posed(index, own);
                const float2 at = pose.across();
                const auto met = [&](const Ranking<4U> above, const uint lower) {
                    const Link_crossing hit = own.crossing(at, pose, lower != 0U ? -1.0F : 1.0F);
                    return hit.outside < 0.5F * pixel ? above.met(-pose.center.z - hit.rise, 2U * index + lower) : above;
                };
                return within(own, pose, at, pixel) ? met(met(before, 0U), 1U) : before;
            });
            const Stacked woven = stacked(ranked, extent.levels.x, drawn);
            const auto covered = [&]() __attribute__((always_inline)) -> Surface_state {
                const Link_fragment own = drawn(woven.front);
                const float open = 1.5F * own.thickness;
                const float3 above = own.point + open * own.normal;
                const Beside near = fold(Steps<visits>(count), Beside{INFINITY, 0.0F}, [&](const uint index, const Beside before) {
                    const material_link other = link(index);
                    const Link_pose pose = posed(index, other);
                    const auto measured = [&]() -> Beside {
                        const float gap = metal::max(other.separation(own.point, pose), 0.0F);
                        return {metal::min(before.contact, gap), before.shade + metal::saturate(1.0F - other.separation(above, pose) / open)};
                    };
                    return index != woven.front >> 1U && within(other, pose, pose.across(), 2.0F * open) ? measured() : before;
                });
                const Surface_location wire = Surface_location::of(Dual_vector<3, 2>{{{own.along, own.offset, Dual<2>()}}});
                return held.with<&Surface_state::stock, &Surface_state::element, &Surface_state::part, &Surface_state::constituent, &Surface_state::contact, &Surface_state::local_visibility>(wire,
                    own.key,
                    own.link,
                    held.constituent + uint(own.riveted),
                    metal::min(held.contact, near.contact),
                    held.local_visibility * metal::mix(1.0F, metal::exp(-shaded * near.shade), seen));
            };
            return (woven.largest > 0.0F ? covered() : held)
                .raised(woven.height)
                .with<&Surface_state::surface>(with<&shading_surface_properties::opacity>(held.surface, held.surface.opacity * woven.area.value));
        };

        const float cover = extent.area * metal::rsqrt(1.0F + extent.area * extent.area);
        constexpr float topped_share = 0.4F;
        const Dual<2> mean = metal::mix(extent.levels.x, topped_share * extent.levels.y, cover) + held.stock.unresolved_slopes(extent.steep);
        const auto distant = [&]() __attribute__((always_inline)) {
            return held.raised(mean).with<&Surface_state::surface>(with<&shading_surface_properties::opacity>(held.surface, held.surface.opacity * cover));
        };
        const Surface_state far = seen < 1.0F ? distant() : held;
        const Surface_state close = seen > 0.0F ? resolved() : held;
        return seen <= 0.0F ? far : seen < 1.0F ? blended(far, close, seen) : close;
    };

    const Extent extent = fold(Steps<2U * field_rows_limit>(kinds()), Extent{}, [&](const uint index, const Extent before) {
        const material_link own = link(index);
        const auto measured = [&]() -> Extent {
            const float2 lean = bearing(leaning(own));
            const float2 heading = metal::abs(bearing(own.direction));
            const float2 half_extent = own.extent();
            const float2 flat(half_extent.x, half_extent.y * lean.x + 0.5F * own.wire.thickness * metal::abs(lean.y));
            const float high = half_extent.y * metal::abs(lean.y) + 0.5F * own.wire.thickness * lean.x;
            const float edgewise = 2.0F * M_1_PI_F * own.wire.thickness * metal::abs(lean.y);
            const float shown = own.around() * (own.wire.width * lean.x + edgewise) / (cell[0] * cell[1] * scale.x * scale.y);
            const float tilted = metal::min(safe_div(lean.y * lean.y, lean.x * lean.x, 4.0F), 4.0F);
            const float round = own.wire.rounding * metal::min(own.wire.thickness / own.wire.width, 1.0F);
            return {
                .reach = metal::max(before.reach, float2(metal::dot(heading, flat), metal::dot(heading.yx, flat)) + farthest * tolerance),
                .levels = float2(metal::min(before.levels.x, own.rise - high), metal::max(before.levels.y, own.rise + high)),
                .area = before.area + shown,
                .steep = before.steep + shown * (tilted + round),
                .finest = metal::min3(before.finest, own.wire.width, own.wire.thickness)
            };
        };
        return own.radius > 0.0F ? measured() : before;
    });
    return extent.finest < INFINITY ? linked(extent) : held;
}

#endif
