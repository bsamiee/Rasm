#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/interlacing.h"
#include "graphics/materials/structure/tool_marks.h"
#include "graphics/shading/fields/guides.h"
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
    float rivet PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius of the rivet head, 0 for none") USUAL(0.0002F, 0.001F);
    float head PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Height of that head over its radius") USUAL(0.4F, 1.0F);
    float peak PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Section of that head: 0 a flat one, 0.5 half a ball, 1 a bowl turned over, 2 a peak that eases into the lap") USUAL(0.5F, 1.5F);
#ifdef __METAL_VERSION__
    auto broad(const float width) const -> float { return 0.5F * width * (1.0F + swell); }

    auto widest(const float width) const -> float { return bias * metal::max(0.5F * length - broad(width), 0.0F); }

    auto spread(const float along, const float width) const -> float;
#endif
} material_link_join;

typedef struct SUBJECT(form) material_link_plate {
    float width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of a scale hung in place of wire, 0 for a link of wire") USUAL(0.01F, 0.05F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of the scale from its upper edge to its tip") USUAL(0.01F, 0.08F);
    float point PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shape of the tip, 0 for half a circle and 1 for a leaf drawn to a point");
    float dish PARAMETER(parameter_unit_one, -0.5F, 0.5F, "Rise of its middle over its edges, over the width") USUAL(-0.1F, 0.1F);
    float keel PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Rise of a ridge raised down its middle, over the width") USUAL(0.0F, 0.1F);
} material_link_plate;

typedef struct SUBJECT(form) material_link {
    material_link_wire wire;
    material_link_join join;
    material_link_plate plate;
    packed_float2 place PARAMETER(parameter_unit_one, -1.0F, 2.0F, "Middle of the link in the cell, over its size");
    float rise PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Height of that middle over the plane of the mail");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of its straight sides, which it leans about");
    float lean PARAMETER(parameter_unit_radian, -1.5708F, 1.5708F, "Lean about that direction, 0 lying flat, a quarter turn standing and above 0 with its lower side proud");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of its round ends at the middle of the wire, 0 for no link") USUAL(0.001F, 0.02F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of the straight sides between those ends, 0 for a ring") USUAL(0.0F, 0.05F);
#ifdef __METAL_VERSION__
    auto plated() const -> bool { return metal::min(plate.width, plate.length) > 0.0F; }

    auto formed() const -> bool { return plated() || radius > 0.0F; }

    auto around() const -> float { return math_tau * radius + 2.0F * length; }

    auto extent() const -> float2 { return plated() ? 0.5F * float2(plate.width, plate.length) : float2(0.5F * length, 0.0F) + radius + 0.5F * wire.width; }

    auto outlined(const float2 at) const -> float3;
    auto topped(const float2 at) const -> float3;
    auto crossing(const float2 at, const struct Link_pose pose, const float side) const -> struct Link_crossing;
    auto separation(const float3 at, const struct Link_pose pose) const -> float;
#endif
} material_link;

ROWS(material_link);

// --- [MAIL]

typedef struct ROLE(substance, 0.1F) SUBJECT(pattern) material_mail {
    material_link_rows links MEANING("Links of one cell, the rows of mail repeating it. A chain is a cell of two links as wide as the pitch of both");
    packed_float2 cell PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Width of that cell along a row and height across the rows") USUAL(0.004F, 0.05F);
    float shift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of each row of cells over the one before, over their width");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the rows run in");
    float tolerance PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of a link from its place") USUAL(0.0F, 0.0004F);
    float slack PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Standard deviation of its lean, and of the direction a ring leans about") USUAL(0.0F, 0.12F);
    float turned PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of links put in the other way round, their join at the other end") USUAL(0.0F, 0.3F);
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Standard deviation of a link closed by hand from a true circle, over its radius") USUAL(0.0F, 0.04F);
    float drift PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of whole rows from their line as the mail hangs") USUAL(0.0F, 0.003F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance over which rows drift") USUAL(0.03F, 0.5F);
    float worn PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the surface links rubbed off each other where they touch");
    float rub PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Distance from a contact over which that rubbing fades") USUAL(0.0001F, 0.001F);
    float coil PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of the wire links are cut from, which gives each its own marks and tone") USUAL(0.0F, 10.0F);
    uint32_t seed SEED("Draw of the links");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1>;
#endif
    STAGE
} material_mail;

static_assert(sizeof(material_link) == 108U && sizeof(material_mail) == 72U && alignof(material_mail) == 8U);

#ifdef __METAL_VERSION__

struct Link_pose {
    float3 center;
    float2 heading;
    float2 lean MEANING("Cosine and sine");
    float2 oval MEANING("Departure from a true circle in meters, turning twice around the link");
    float seat MEANING("Share of the way around at which it was joined");
    float hand MEANING("Side the upper end laps from");
    float tone;
    uint key;

    auto across(const float2 site) const -> float2 {
        const float2 offset = site - center.xy;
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
    float riveted;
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

// --- [SCALES]

inline auto material_link::outlined(const float2 at) const -> float3 {
    const float half_width = 0.5F * plate.width;
    const float bend = half_width * (1.0F + 3.0F * plate.point);
    const float tip = metal::sqrt(half_width * (2.0F * bend - half_width));
    const float2 from(metal::abs(at.x) + (bend - half_width), at.y - (0.5F * plate.length - tip));
    const float side = metal::copysign(1.0F, at.x);
    const float reach = metal::length(from);
    const float3 lower = from.y > 0.0F ? float3(reach - bend, side * from.x / reach, from.y / reach) : float3(metal::abs(at.x) - half_width, side, 0.0F);
    const float upper = -at.y - 0.5F * plate.length;
    return upper > lower.x ? float3(upper, 0.0F, -1.0F) : lower;
}

inline auto material_link::topped(const float2 at) const -> float3 {
    constexpr float softness = 0.03F;
    const float half_width = 0.5F * plate.width;
    const float2 share = at / half_width;
    const float ridge = metal::sqrt(share.x * share.x + softness * softness);
    const float height = 0.5F * wire.thickness + plate.width * (plate.dish * (1.0F - metal::length_squared(share)) + plate.keel * metal::max(1.0F - ridge, 0.0F));
    const float2 slope = -4.0F * plate.dish * share - float2(ridge < 1.0F ? 2.0F * plate.keel * share.x / ridge : 0.0F, 0.0F);
    return float3(height, slope);
}

// --- [RAYS]

inline auto material_link::crossing(const float2 at, const Link_pose pose, const float side) const -> Link_crossing {
    constexpr float grazing = 1.0F / 16.0F;
    constexpr float least = 0x1p-12F;
    constexpr float overrun = 0.25F;
    const float2 lean = pose.lean;

    struct Struck {
        float rise;
        Link_crossing found;
    };

    const auto wired = [&]() -> Link_crossing {
        const float straight = 0.5F * length;
        const float run = metal::clamp(at.x, -straight, straight);
        const float reach = at.x - run;
        const float2 half_wire = wire.half_size();
        const float start = side * metal::sqrt(metal::max(radius * radius - reach * reach, 0.0F));
        const auto struck = [&](const uint, const Struck before) -> Struck {
            const float lower = side * (at.y * lean.x + before.rise * lean.y);
            const float down = side * metal::max(lower, 0.0F);
            const float span = metal::length(float2(reach, down));
            const float2 spoke = span > 0.0F ? float2(reach, down) / span : float2(0.0F, side);
            const float whole = around();
            const float beside = radius * metal::precise::atan2(spoke.y, spoke.x) + side * (straight - run) - pose.seat * whole;
            const float swollen = 1.0F + (join.length > 0.0F ? join.swell * join.spread(pose.hand * (beside - whole * metal::rint(beside / whole)), wire.width) : 0.0F);
            const float half_width = half_wire.x * swollen;

            const float2 place(span - radius - pose.strayed(spoke), before.rise * lean.x - at.y * lean.y);
            const float share = metal::clamp(place.x / half_width, -1.0F, 1.0F);
            const float face = half_wire.y * (1.0F - wire.crown * share * share);
            const float corner = wire.edge(float2(half_width, face)) / swollen;
            const float2 core = float2(half_width, face) - corner;
            const float2 ray(spoke.y * lean.y, lean.x);
            const float pace = metal::max(metal::length(ray), grazing);
            const float2 unit = ray / pace;

            const float to_face = (face - place.y) / metal::max(ray.y, least);
            const float meets = place.x + to_face * ray.x;
            const float ahead = ray.x < 0.0F ? -1.0F : 1.0F;
            const float to_side = (ahead * half_width - place.x) / (ahead * metal::max(metal::abs(ray.x), least));
            const float height = place.y + to_side * ray.y;
            const bool level = metal::abs(meets) <= core.x;
            const bool onward = meets * ahead > 0.0F;
            const bool flank = !level && onward && metal::abs(height) <= core.y;
            const float2 middle(metal::copysign(core.x, meets), onward && height < 0.0F ? -core.y : core.y);
            const float2 toward = middle - place;
            const float past = wedge(unit, toward);
            const float to_corner = (metal::dot(toward, unit) + metal::sqrt(metal::max(corner * corner - past * past, 0.0F))) / pace;
            const float travel = level ? to_face : flank ? to_side : to_corner;
            const float2 rounded = safe_normalize(place + travel * ray - middle);
            const float2 normal = level ? metal::normalize(float2(2.0F * wire.crown * half_wire.y * share / half_width, 1.0F)) : flank ? float2(ahead, 0.0F) : rounded;

            const float aside = place.x * unit.y - place.y * unit.x;
            const float2 turned = metal::copysign(1.0F, aside) * float2(lean.x * spoke.x, spoke.y) / pace;
            return {
                before.rise + travel,
                {.normal = float3(normal.x * spoke.x, normal.x * spoke.y * lean.x - normal.y * lean.y, normal.x * spoke.y * lean.y + normal.y * lean.x),
                    .rise = before.rise + travel,
                    .outside = lower < -overrun * half_wire.y ? INFINITY : metal::abs(aside) - (core.x * metal::abs(unit.y) + core.y * metal::abs(unit.x) + corner),
                    .beside = turned,
                    .facing = metal::abs(normal.y)}
            };
        };
        return fold(Steps<3U>(), Struck{start * lean.y, {}}, struck).found;
    };
    const auto scaled = [&]() -> Link_crossing {
        constexpr float steepest = 0.2F;
        const float upright = metal::max(lean.x, steepest);
        const auto met = [&](const float rise) { return float2(at.x, at.y * lean.x + rise * lean.y); };
        const float rise = fold(Steps<3U>(), at.y * lean.y / upright, [&](const uint, const float held) { return (topped(met(held)).x + at.y * lean.y) / upright; });
        const float2 place = met(rise);
        const float3 top = topped(place);
        const float3 edge = outlined(place);
        return {
            .normal = metal::normalize(float3(-top.y, -top.z * lean.x - lean.y, lean.x - top.z * lean.y)), .rise = rise, .outside = edge.x, .beside = float2(edge.y, edge.z / upright), .facing = 1.0F
        };
    };
    return plated() ? (side > 0.0F ? scaled() : Link_crossing{}) : wired();
}

inline auto material_link::separation(const float3 at, const Link_pose pose) const -> float {
    const float2 local = pose.across(at.xy);
    const float up = at.z - pose.center.z;
    const float2 plane(local.x, local.y * pose.lean.x + up * pose.lean.y);
    const float high = up * pose.lean.x - local.y * pose.lean.y;
    const auto wired = [&] {
        const float2 spoke(plane.x - metal::clamp(plane.x, -0.5F * length, 0.5F * length), plane.y);
        const float corner = wire.edge(wire.half_size());
        return float3(metal::abs(float2(metal::length(spoke) - radius, high)) - (wire.half_size() - corner), corner);
    };
    const float3 beyond = plated() ? float3(outlined(plane).x, metal::abs(high - topped(plane).x + 0.5F * wire.thickness) - 0.5F * wire.thickness, 0.0F) : wired();
    return metal::length(metal::max(beyond.xy, 0.0F)) + metal::min(metal::max(beyond.x, beyond.y), 0.0F) - beyond.z;
}

// --- [MAIL]

inline auto material_mail::spacings() const -> metal::array<Pattern_steps, 1> { return {{{float2(cell[0], 0.0F), float2(shift * cell[0], cell[1]), direction}}}; }

[[gnu::always_inline]] inline auto material_mail::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint seen_links = 4U;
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

    struct Woven {
        Dual<2> height;
        Dual<2> area;
        float largest;
        uint lane;
    };

    struct Beside {
        float contact;
        float shade;
    };

    const auto linked = [&](const Extent extent) -> Surface_state {
        const float2 size(cell);
        const Repeating_lattice lattice = repeating(spacings()[0], held.period);
        const metal::float2x2 axes = metal::transpose(lattice.stated);
        const Strand_guide rows{plane_axis(held.stock, axes[0]), plane_axis(held.stock, axes[1]), false};
        const auto hung = [&](const uint stream) { return drift > 0.0F ? undulating(rows, reach, 1.0F, branch(seed, stream)) * (drift * noise_reach) : Dual<2>(); };
        const Dual<2> along = rows.along + hung(1U);
        const Dual<2> across = rows.across + hung(2U);
        const float2 site(along.value, across.value);
        const float pixel = held.stock.footprint();
        const float seen = frequency_clamp(pixel / extent.finest);

        const float line = metal::floor(site.y / size.y);
        const int2 home(int(metal::floor(site.x / size.x - shift * line)), int(line));
        const int2 half_window = int2(metal::clamp(metal::ceil(extent.reach / size), 1.0F, float(widest)));
        const int2 window = 2 * half_window + 1;
        const uint count = uint(window.x * window.y) * links.count;

        const auto link_of = [&](const uint index) -> material_link { return links.first[index % links.count]; };
        const auto posed = [&](const uint index, const material_link own) -> Link_pose {
            const int place = int(index / links.count);
            const int2 own_cell = home + int2(place % window.x, place / window.x) - half_window;
            const uint4 words = pcg(uint4(as_type<uint2>(lattice.wrapped(own_cell)), seed, index % links.count));
            const float4 stray = metal::clamp(normal_quantile(unit_draws(words)), -farthest, farthest);
            const float4 draw = unit_draws(pcg(words));
            const float4 further = unit_draws(branch(words.x, 1U));
            const float ringed = slack * safe_div(own.radius, own.radius + own.length) * normal_quantile(further.y);
            const float2 middle = float2(float(own_cell.x) + shift * float(own_cell.y), float(own_cell.y)) + float2(own.place);
            return {
                .center = float3(middle * size + tolerance * stray.xy, own.rise),
                .heading = bearing(own.direction + ringed),
                .lean = bearing(metal::clamp(own.lean + slack * stray.z, -M_PI_2_F, M_PI_2_F)),
                .oval = irregularity * own.radius * stray.w * bearing(math_tau * draw.x),
                .seat = metal::fract((further.x < turned ? 0.5F - own.join.place : own.join.place) + own.join.stray * normal_quantile(draw.y)),
                .hand = draw.z < 0.5F ? -1.0F : 1.0F,
                .tone = draw.w,
                .key = words.x
            };
        };
        const auto within = [&](const material_link own, const Link_pose pose, const float2 at, const float margin) {
            const float2 half_extent = own.extent();
            const float2 bounds(half_extent.x, half_extent.y * pose.lean.x + (0.5F * own.wire.thickness + own.plate.width * (metal::abs(own.plate.dish) + own.plate.keel)) * metal::abs(pose.lean.y));
            return metal::all(metal::abs(at) < bounds * (1.0F + farthest * irregularity) + own.join.swell * own.wire.width + margin);
        };

        const auto fragment = [&](const uint place) -> Link_fragment {
            const material_link own = link_of(place >> 1U);
            const Link_pose pose = posed(place >> 1U, own);
            const float side = (place & 1U) != 0U ? -1.0F : 1.0F;
            const Dual<2> right = along - pose.center.x;
            const Dual<2> below = across - pose.center.y;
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
            const Dual<2> offset = length(reached, down) - own.radius;
            const float whole = own.around();
            const Dual<2> round = turn(reached, down) * (math_tau * own.radius) + (straight - passed) * side - pose.seat * whole;
            const Dual<2> beside = (round - whole * metal::rint(safe_div(round.value, whole))) * pose.hand;

            const material_link_join join = own.join;
            const float half_lap = 0.5F * join.length;
            const auto lapped = [&] {
                const float blunt = metal::min(0.9F * join.broad(own.wire.width), half_lap);
                const Dual<2> beyond = max(beside - (half_lap - blunt), 0.0F);
                const Dual<2> tongue = mix(length(beyond, offset), beyond + abs(offset), Dual<2>(join.point)) - blunt;
                return shape_coverage(tongue) * smoothstep(-half_lap, -0.4F * half_lap, beside) * (join.step * own.wire.thickness);
            };
            const auto cut = [&] {
                constexpr float slanted = 0.35F;
                constexpr float deep = 0.7F;
                return outline_coverage(beside + offset * slanted, join.gap) * (-deep * own.wire.thickness);
            };
            const Dual<2> ended = (half_lap * join.step > 0.0F ? lapped() : Dual<2>()) + (join.gap > 0.0F ? cut() : Dual<2>());
            const Dual<2> from = length(beside - join.widest(own.wire.width), offset);
            const auto headed = [&] { return powr(max(1.0F - squared(from) * (1.0F / (join.rivet * join.rivet)), 0x1p-10F), join.peak) * (join.head * join.rivet); };
            const bool wired = !own.plated();
            const Dual<2> pinned = wired && join.rivet > 0.0F ? shape_coverage(from - join.rivet) : Dual<2>();
            const Dual<2> worked = wired ? (pinned.value > 0.0F ? mix(ended, ended + headed(), pinned) : ended) : Dual<2>();
            constexpr float shallowest = 0.35F;
            const Dual<2> height = pose.center.z + rise + worked * (hit.facing * hit.facing / metal::max(hit.normal.z, shallowest));
            const float3 normal(hit.normal.x * pose.heading - hit.normal.y * float2(pose.heading.y, -pose.heading.x), hit.normal.z);
            return {
                .height = height,
                .area = shape_coverage(outside),
                .along = (wired ? beside : down) + coil * pose.tone,
                .offset = wired ? offset : u,
                .point = float3(site, height.value),
                .normal = normal,
                .thickness = own.wire.thickness,
                .riveted = pinned.value,
                .key = pose.key,
                .link = (place >> 1U) % links.count
            };
        };

        const auto resolved = [&]() -> Surface_state {
            const Topmost stack = fold(Steps<visits>(count), Topmost{}, [&](const uint index, const Topmost before) {
                const material_link own = link_of(index);
                const Link_pose pose = posed(index, own);
                const float2 at = pose.across(site);
                const auto met = [&](const Topmost held_links, const uint lower) {
                    const Link_crossing hit = own.crossing(at, pose, lower != 0U ? -1.0F : 1.0F);
                    return hit.outside < 0.5F * pixel ? held_links.with(pose.center.z + hit.rise, 2U * index + lower) : held_links;
                };
                return own.formed() && within(own, pose, at, pixel) ? met(met(before, 0U), 1U) : before;
            });
            const Woven woven = fold(Steps<seen_links>(), Woven{.height = extent.levels.x, .area = Dual<2>(), .largest = 0.0F, .lane = 0U}, [&](const uint step, const Woven before) {
                const uint lane = seen_links - 1U - step;
                const auto laid = [&]() -> Woven {
                    const Link_fragment own = fragment(stack.place[lane]);
                    const float share = own.area.value;
                    const float remaining = before.largest * (1.0F - share);
                    return {
                        .height = share < 1.0F ? mix(before.height, own.height, with<&Dual<2>::variance>(own.area, share * (1.0F - share))) : own.height,
                        .area = before.area + own.area * (1.0F - before.area),
                        .largest = metal::max(remaining, share),
                        .lane = share >= remaining ? lane : before.lane
                    };
                };
                return stack.level[lane] > -INFINITY ? laid() : before;
            });
            const auto uncovered = [&] { return held.raised(woven.height); };
            const auto covered = [&]() -> Surface_state {
                const uint front = stack.place[woven.lane];
                const Link_fragment own = fragment(front);
                const float open = 1.5F * own.thickness;
                const float3 above = own.point + open * own.normal;
                const Beside near = fold(Steps<visits>(count), Beside{INFINITY, 0.0F}, [&](const uint index, const Beside before) {
                    const material_link other = link_of(index);
                    const Link_pose pose = posed(index, other);
                    const auto measured = [&]() -> Beside {
                        const float gap = metal::max(other.separation(own.point, pose), 0.0F);
                        return {metal::min(before.contact, gap), before.shade + metal::saturate(1.0F - other.separation(above, pose) / open)};
                    };
                    return index != front >> 1U && other.formed() && within(other, pose, pose.across(site), 2.0F * open) ? measured() : before;
                });
                const float rubbed = worn * metal::exp(-near.contact * near.contact / (rub * rub));
                const Surface_location wire = Surface_location::of(Dual_vector<3, 2>{{{own.along, own.offset, Dual<2>()}}});
                return held.raised(woven.height)
                    .with<&Surface_state::stock,
                        &Surface_state::element,
                        &Surface_state::part,
                        &Surface_state::constituent,
                        &Surface_state::wear,
                        &Surface_state::contact,
                        &Surface_state::local_visibility>(wire,
                        own.key,
                        own.link,
                        held.constituent + uint(own.riveted > 0.5F),
                        metal::max(held.wear, rubbed * seen),
                        metal::min(held.contact, near.contact),
                        held.local_visibility * metal::mix(1.0F, metal::exp(-shaded * near.shade), seen));
            };
            const Surface_state laid = woven.largest > 0.0F ? covered() : uncovered();
            return laid.with<&Surface_state::surface>(with<&metal_surface_properties::opacity>(held.surface, held.surface.opacity * woven.area.value));
        };

        const float cover = extent.area * metal::rsqrt(1.0F + extent.area * extent.area);
        constexpr float topped_share = 0.4F;
        const Dual<2> mean = metal::mix(extent.levels.x, topped_share * extent.levels.y, cover) + held.stock.hidden(extent.steep);
        const auto distant = [&] { return held.raised(mean).with<&Surface_state::surface>(with<&metal_surface_properties::opacity>(held.surface, held.surface.opacity * cover)); };
        const auto blended = [&]() -> Surface_state {
            const Surface_state close = resolved();
            const float opacity = metal::mix(held.surface.opacity * cover, close.surface.opacity, seen);
            return close.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat>(
                with<&metal_surface_properties::opacity>(close.surface, opacity), mix(held.height + mean, close.height, Dual<2>(seen)), mix(held.coat + mean, close.coat, Dual<2>(seen)));
        };
        return seen <= 0.0F ? distant() : seen < 1.0F ? blended() : resolved();
    };

    const Extent extent = fold(Steps<field_rows_limit>(links.count), Extent{}, [&](const uint index, const Extent before) {
        const material_link own = links.first[index];
        const auto measured = [&]() -> Extent {
            const float2 lean = bearing(own.lean);
            const float2 turned = metal::abs(bearing(own.direction));
            const float2 half_extent = own.extent();
            const float2 flat(half_extent.x, half_extent.y * lean.x + 0.5F * own.wire.thickness * metal::abs(lean.y));
            const float high = half_extent.y * metal::abs(lean.y) + 0.5F * own.wire.thickness * lean.x;
            const float edgewise = 2.0F * M_1_PI_F * own.wire.thickness * metal::abs(lean.y);
            const float shown = (own.plated() ? 0.85F * own.plate.width * own.plate.length * lean.x : own.around() * (own.wire.width * lean.x + edgewise)) / (cell[0] * cell[1]);
            const float leaning = metal::min(safe_div(lean.y * lean.y, lean.x * lean.x, 4.0F), 4.0F);
            const float round = own.plated() ? 0.0F : own.wire.rounding * metal::min(own.wire.thickness / own.wire.width, 1.0F);
            return {
                .reach = metal::max(before.reach, float2(metal::dot(turned, flat), metal::dot(turned.yx, flat)) + farthest * tolerance),
                .levels = float2(metal::min(before.levels.x, own.rise - high), metal::max(before.levels.y, own.rise + high)),
                .area = before.area + shown,
                .steep = before.steep + shown * (leaning + round),
                .finest = metal::min(before.finest, own.plated() ? 0.5F * own.plate.width : metal::min(own.wire.width, own.wire.thickness))
            };
        };
        return own.formed() ? measured() : before;
    });
    return extent.finest < INFINITY ? linked(extent) : held;
}

#endif
