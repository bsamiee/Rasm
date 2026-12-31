#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_leaf_voussoir = -1, material_leaf_line = -2, material_zone_copies = 8192, material_zone_stride = 2U * field_rows_limit };

#ifdef __METAL_VERSION__
constexpr constant float3 wall_axes(1.0F, -1.0F, 1.0F);
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_lot {
    uint32_t name WORD("Name a kiln, a dye or a quarry finds the lot by");
    uint32_t kind WORD("Name of the kind of unit it serves, as header, and every kind no row of its list names where none is stated");
    float share SHARE("Units that come from it");
    float gathered PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far it follows the packs, 0 where it was blended into every pack alike and 1 where it was sold pack by pack");
} material_lot;

ROWS(material_lot);

typedef struct SUBJECT(pattern) material_curve_corner {
    packed_float2 place PARAMETER(parameter_unit_one, -100.0F, 100.0F, "Place of the corner in clear spans from the middle of the springing line, y up");
    float bulge PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Bulge of the side that leaves it: tangent of a quarter of its arc, 0 straight, above 0 to the right of the way the curve runs");
} material_curve_corner;

ROWS(material_curve_corner);

typedef struct SUBJECT(pattern) material_ring {
    float crown PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Thickness at the crown, 0 for its courses, or for one length of a unit with its joint") USUAL(0.1F, 0.5F);
    float springing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Thickness at the springing, 0 for that at the crown") USUAL(0.1F, 0.5F);
    float unit PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of a voussoir with its joint halfway through the ring, where no count is given, 0 for one height of a unit") USUAL(0.05F, 0.3F);
    uint32_t voussoirs PARAMETER(parameter_unit_one, 0, 4095, "Voussoirs in the ring, 0 for the odd count nearest to that width, so that a key stands at the crown");
    uint32_t headers PARAMETER(parameter_unit_one,
        0,
        64,
        "Headers deep a bonded ring is, 0 or 1 for one brick through. From the left foot, a voussoir with a brick two headers long at its soffit takes turns with one that has a header there")
        USUAL(0, 6);
    uint32_t courses PARAMETER(parameter_unit_one, 0, 64, "Courses of the wall it is deep where no thickness is given, the back of a flat arch lying level on a bed joint. 0 for one length of a unit")
        USUAL(0, 8);
    uint32_t kind WORD("Name of the kind its voussoirs are");
    uint32_t key WORD("Name of the kind its key is, however many bricks it takes, where an odd count leaves one, that of the others where none is stated");
    uint32_t springers WORD("Name of the kind its first and last voussoir are, that of the others where none is stated");
    uint32_t alternate WORD("Name of the kind every second voussoir is, counted from its left foot, that of the others where none is stated");
    uint32_t joint ENTRY("bond.joints", "Joint between its voussoirs, that of the wall where none is stated");
    uint32_t mortar PARAMETER(parameter_unit_one, 0, 1, "1 for the mortar of the wall over the back of a rough ring");
    float corbel PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "How far each voussoir stands past the previous one, as the rise of a tread");
    float level PARAMETER(parameter_unit_one, 0.0F, 0.4F, "Share of the soffit from each springing with level beds");
    uint32_t gores PARAMETER(parameter_unit_one, 0, 32, "Sectors of the dome this course keeps, 0 for a plain ring");
    uint32_t band WORD("Kind of the first unit in each gore");
} material_ring;

ROWS(material_ring);

typedef struct SUBJECT(pattern) material_zone_limit {
    packed_float2 point PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Point on the cut from the middle of the springing line, in wall axes");
    packed_float2 normal PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Outward normal of the cut on the wall");
} material_zone_limit;

ROWS(material_zone_limit);

typedef struct SUBJECT(pattern) material_zone {
    uint32_t name WORD("Name its units are drawn and chosen by, whatever joins the list before it. Its place in the list where none is stated. Two of one name count as one") OWN_NAME;
    float vault PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Radius to unroll under the panel, along its courses above zero and across below zero. Zero leaves the face flat");
    material_lot_rows lots MEANING("Replacement lots for units whose middles lie inside this zone, without a cut");
    material_curve_corner_rows curve MEANING("Corners the soffit runs through in turn, from the left springing to the right, clockwise where it closes");
    material_ring_rows rings MEANING("Rings on the curve, from the soffit out. The units around are cut to the back of the last");
    material_zone_limit_rows limits MEANING("Lines that end the zone, as over the pier between two arches");
    packed_float2 place PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Middle of its springing line on the wall, y up");
    packed_float2 step PARAMETER(
        parameter_unit_meter, -1000.0F, 1000.0F, "Distance from one of its copies to the next beside it and to the next above, as from window to window and from storey to storey") USUAL(0.0F, 10.0F);
    uint32_t columns PARAMETER(parameter_unit_one, 0, 1024, "Copies beside each other, 0 for one");
    uint32_t rows PARAMETER(parameter_unit_one, 0, 1024, "Rows of them above each other, 0 for one");
    float span PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Clear span, which the places of the curve count, 0 for no zone at all") USUAL(0.6F, 6.0F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the zone on the wall");
    float jamb PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Height of the opening below the springing line, 0 for an arch inlaid in its wall. Any height opens a curve that closes");
    uint32_t closed PARAMETER(parameter_unit_one, 0, 1, "1 where the last corner joins the first");
    uint32_t panel PARAMETER(parameter_unit_one, 0, 1, "1 to lay the courses of the wall afresh inside a curve that closes, turned with it, from its first corner on, as brick tumbled in to a rake");
    float haunch PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Radius of the arcs at its feet over the span, where no curve is stated. Arcs struck from plumb below the far feet run on from them to the crown. 0 for none")
        USUAL(0.15F, 0.6F);
    float far_center PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Distance of those far centers below the springing line over the span, more for a flatter arch") USUAL(0.3F, 1.6F);
    float aim_along PARAMETER(parameter_unit_one, -100.0F, 100.0F, "Distance of the target along the chord from midspan toward its end, in clear spans");
    float aim PARAMETER(
        parameter_unit_one, 0.0F, 100.0F, "Depth below its springing line all its beds aim at, over the span, as in a flat arch: 0.866 for skewbacks of 60 degrees. 0 for beds square to the soffit")
        USUAL(0.0F, 3.0F);
#ifdef __METAL_VERSION__
    auto struck() const -> bool { return curve.count == 0U && haunch > 0.0F; }

    static auto sides_of(const material_zone& area) -> uint {
        const uint count = area.curve.count;
        return area.span <= 0.0F ? 0U : count == 0U && area.haunch > 0.0F ? 4U : count - uint(count != 0U && area.closed == 0U);
    }

    auto corner(const uint index) const -> float3 {
        const auto stated = [&] { return float3(float2(curve.first[index % curve.count].place), curve.first[index % curve.count].bulge); };
        const auto centered = [&] {
            const float2 way(1.0F - haunch, far_center);
            const float reach = metal::length(way);
            const float radius = reach + haunch;
            const float crown = metal::sqrt(metal::max(radius * radius - 0.25F, 0.0F)) - far_center;
            const float low = metal::precise::atan2(way.y, way.x);
            const float turned = index % 3U == 0U ? low : metal::max(metal::precise::atan2(crown + far_center, 0.5F) - low, 0.0F);
            const float2 found = index % 4U == 0U ? float2(0.5F, 0.0F) : index == 2U ? float2(0.0F, crown) : float2(0.5F - haunch, 0.0F) + way * (haunch / reach);
            return float3(metal::sign(float(index) - 2.0F) * found.x, found.y, -metal::tan(0.25F * turned));
        };
        return (struck() ? centered() : stated()) * float3(span, span, 1.0F);
    }

    auto side_length(const uint side) const -> float { return curve_side_length(corner(side + 1U).xy - corner(side).xy, corner(side).z); }

    auto framed(const Surface_location& wall) const -> Surface_location;

    auto placed(const Surface_location& at) const -> struct Curve_place;

    auto along_side(const uint side, const float share) const -> struct Curve_station;

    auto station(const float along) const -> struct Curve_station;

    MEANING("The same place with the way its bed rises, as long as one step out from the curve") auto bedded(const struct Curve_station at) const -> struct Curve_station;

    auto copies() const -> uint2 { return metal::max(uint2(columns, rows), 1U); }

    MEANING("One of its copies, counted along the wall and up it") [[gnu::always_inline]] auto copy(const uint2 number) const -> material_zone {
        return with<&material_zone::place>(*this, metal::packed_float2(float2(place) + float2(step) * float2(number)));
    }

    MEANING("The copy nearest to a place, where the tile holds them all") auto homed(const float2 near, const float2 period, const float2 pitch) const -> struct Placed_zone;

    auto limit(const Surface_location& wall) const -> Dual<2> {
        return fold(Steps<field_rows_limit>(limits.count), Dual<2>(-INFINITY), [&](const uint index, const Dual<2> held) {
            const material_zone_limit edge = limits.first[index];
            const float2 normal = safe_normalize(float2(edge.normal));
            return max(held, plane_axis(wall, normal) - metal::dot(float2(place) + float2(edge.point), normal));
        });
    }

    auto cut(const Surface_location& wall, const float2 pitch) const -> struct Zone_cut;
#endif
} material_zone;

ROWS(material_zone);

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Placed_zone {
    material_zone first MEANING("The first of its copies");
    uint2 number MEANING("The copy it is, along the wall and up it");

    [[gnu::always_inline]] auto zone() const -> material_zone { return first.copy(number); }

    auto key() const -> uint { return number.x + first.copies().x * number.y; }

    MEANING("Number its units carry, from the copy it is and its name, or its place among the zones, counted from 0, where it has none") auto numbered(const uint index) const -> uint {
        return first.name != 0U ? 0x80000000U | (first.name + 0x9E3779B1U * key()) : index + 1U + uint(material_zone_stride) * key();
    }
};

struct Curve_place {
    Dual<2> along MEANING("Meters along the curve to the nearest point of it");
    Dual<2> outward MEANING("Meters from the curve, above 0 to the left of the way it runs, which is the back of an arch written from left to right");
    float length MEANING("Meters of the whole curve");
    float turned MEANING("Turn of the whole curve in radians, above 0 to the left");
    uint side MEANING("Side it is nearest to, counted from 0");
};

struct Curve_station {
    float2 place MEANING("On the wall");
    float2 outward;
};

struct Unit_wedge {
    float2 middle;
    float2 half_box;
    float2 axis MEANING("Direction of its longer side, out from the curve or along it");
    float2 half_extent MEANING("Half its length and height, its joints among them");
    metal::array<float3, 4> corners;
    uint count;

    MEANING("Piece between two places on a curve, from one height over it to another at each") static auto between(
        const Curve_station from, const Curve_station to, const float2 inner, const float2 outer, const float turned, const metal::float2x2 stated) -> Unit_wedge {
        const auto raised = [&](const Curve_station at, const float height) { return stated * (at.place + at.outward * height); };
        const float2 low[2] = {raised(from, inner.x), raised(to, inner.y)};
        const float2 high[2] = {raised(from, outer.x), raised(to, outer.y)};
        const float bulge = metal::tan(0.25F * turned);
        const float2 radial = safe_normalize(stated * (from.outward + to.outward));
        const float2 chords(metal::distance(low[0], low[1]), metal::distance(high[0], high[1]));
        const float2 foot = 0.5F * (low[0] + low[1] - radial * (metal::max(bulge, 0.0F) * chords.x));
        const float2 head = 0.5F * (high[0] + high[1] + radial * (metal::max(-bulge, 0.0F) * chords.y));
        const float2 extent = 0.5F * float2(metal::dot(head - foot, radial), metal::max(metal::abs(wedge(radial, low[1] - low[0])), metal::abs(wedge(radial, high[1] - high[0]))));
        const bool upright = extent.x >= extent.y;
        const bool pointed = chords.x <= 0.0F;
        return {
            0.5F * (foot + head),
            metal::abs(radial) * extent.x + metal::abs(radial.yx) * extent.y + metal::abs(metal::dot(high[1] - high[0], radial)),
            upright ? radial : float2(-radial.y, radial.x),
            upright ? extent : extent.yx,
            {{float3(high[1], -bulge), float3(high[0], 0.0F), float3(low[0], pointed ? 0.0F : bulge), float3(low[1], 0.0F)}},
            pointed ? 3U : 4U
        };
    }
};

struct Zone_rings {
    material_zone zone;
    float2 pitch MEANING("Length of a unit of the wall and height of its courses, each with its joint");
    float length MEANING("Meters of the soffit");

    MEANING("Thickness of a ring as deep as its courses, at a share of the soffit. Where its beds aim at one point its back lies level over a soffit that rises") auto coursed(
        const uint ring, const float share) const -> float {
        const float height = float(zone.rings.first[ring].courses) * pitch.y;
        const auto leveled = [&] {
            const Curve_station place = zone.bedded(zone.station(share * length));
            const float2 up = rotation(zone.turn)[1];
            return (height - float(ring == 0U) * metal::dot(place.place - float2(zone.place), up)) / metal::dot(place.outward, up);
        };
        return zone.aim > 0.0F ? leveled() : height;
    }

    auto depth(const uint index) const -> float2 {
        const material_ring own = zone.rings.first[index];
        const bool counted = own.crown <= 0.0F && own.courses > 0U;
        const float crown = counted ? coursed(index, 0.5F) : own.crown > 0.0F ? own.crown : pitch.x;
        return float2(crown, own.springing > 0.0F ? own.springing : counted ? coursed(index, 0.0F) : crown);
    }

    auto ends(const uint rings) const -> float2 {
        return fold(Steps<field_rows_limit>(rings), float2(0.0F), [&](const uint index, const float2 held) { return held + depth(index); });
    }

    MEANING("Thickness between crown and springing at a place along the soffit") template <typename Along>
    auto at(const float2 span, const Along along) const -> Along {
        using metal::abs, metal::max, metal::min;
        return abs(min(max(along * safe_div(2.0F, length), 0.0F), 2.0F) - 1.0F) * (span.y - span.x) + span.x;
    }

    auto heights(const uint ring) const -> metal::float2x2 {
        const float2 lower = ends(ring);
        return {lower, lower + depth(ring)};
    }

    auto voussoirs(const uint index, const float turned, const metal::float2x2 span) const -> uint {
        const material_ring own = zone.rings.first[index];
        const float halfway = 0.5F * (at(span[0], 0.5F * length) + at(span[1], 0.5F * length));
        const float middle = zone.aim > 0.0F ? length * (1.0F + halfway / (zone.aim * zone.span)) : length - turned * halfway;
        const float width = own.unit > 0.0F ? own.unit : pitch.y;
        const uint count = own.voussoirs > 0U ? own.voussoirs : 2U * Steps<2047U>(metal::rint(0.5F * (middle / width - 1.0F))).count + 1U;
        const auto divided = [&] {
            const uint per = uint(metal::rint(float(count) / float(own.gores)));
            return own.gores * metal::clamp(per, 1U, 4095U / own.gores);
        };
        return zone.closed != 0U && own.gores > 0U ? divided() : count;
    }

    MEANING("Name of the kind a voussoir is. A ring that closes has no key and no springers") auto kind(const uint ring, const uint voussoir, const uint count) const -> uint {
        const material_ring own = zone.rings.first[ring];
        const uint apart = zone.closed != 0U ? 0U : 2U * voussoir + 1U == count ? own.key : voussoir == 0U || voussoir + 1U == count ? own.springers : 0U;
        const bool rib = zone.closed != 0U && own.gores > 0U && own.band != 0U && voussoir % (count / own.gores) == 0U;
        return rib ? own.band : apart != 0U ? apart : voussoir % 2U == 1U && own.alternate != 0U ? own.alternate : own.kind;
    }

    auto headers(const uint ring) const -> uint { return metal::max(zone.rings.first[ring].headers, 1U); }

    MEANING("Bricks a voussoir takes through the ring") auto bricks(const uint ring, const uint voussoir) const -> uint { return (headers(ring) + 1U + voussoir % 2U) / 2U; }

    MEANING("Headers one of them lies between") auto spanned(const uint ring, const uint voussoir, const uint brick) const -> uint2 {
        const uint odd = voussoir % 2U;
        return uint2(2U * brick - metal::min(2U * brick, odd), metal::min(2U * brick + 2U - odd, headers(ring)));
    }

    MEANING("The two bricks of a voussoir nearest a share of the thickness of its ring") auto nearest(const uint ring, const uint voussoir, const float share) const -> uint2 {
        const float level = metal::clamp(share, 0.0F, 1.0F) * float(headers(ring));
        const uint last = bricks(ring, voussoir) - 1U;
        const uint own = metal::min((uint(level) + voussoir % 2U) / 2U, last);
        const uint2 ends = spanned(ring, voussoir, own);
        const bool below = own == last || (own > 0U && 2.0F * level < float(ends.x) + float(ends.y));
        return uint2(own, below ? own - metal::min(own, 1U) : own + 1U);
    }

    MEANING("Place from the crown of the curve, then its ring and the header it starts at. The number of its zone tells it from the voussoirs of another") auto address(
        const uint ring, const uint voussoir, const uint count, const uint brick) const -> int3 {
        return int3(2 * int(voussoir) + 1 - int(count), int(ring + field_rows_limit * spanned(ring, voussoir, brick).x), material_leaf_voussoir);
    }

    auto brick(const uint ring, const uint index, const uint count, const uint number, const metal::float2x2 span, const metal::float2x2 stated) const -> Unit_wedge {
        const float2 along = length * float2(float(index), float(index + 1U)) / float(count);
        const float2 through = float2(spanned(ring, index, number)) / float(headers(ring));
        const float2 lower = at(span[0], along);
        const float2 upper = at(span[1], along);
        const Curve_station from = zone.station(along.x);
        const Curve_station to = zone.station(along.y);
        const float turned = metal::precise::atan2(wedge(from.outward, to.outward), metal::dot(from.outward, to.outward));
        const float2 across = bearing(zone.turn);
        const float level = zone.rings.first[ring].level;
        const auto bed = [&](const Curve_station place, const float run) {
            const float slope = metal::dot(across, place.outward);
            const bool flat = zone.closed == 0U && level > 0.0F && metal::min(run, length - run) <= level * length && metal::abs(slope) > 0x1p-12F;
            return flat ? Curve_station{place.place, across / slope} : zone.bedded(place);
        };
        return Unit_wedge::between(bed(from, along.x), bed(to, along.y), metal::mix(lower, upper, through.x), metal::mix(lower, upper, through.y), turned, stated);
    }
};

struct Zone_cut {
    Curve_place at;
    Zone_rings rings;
    Dual<2> band MEANING("Distance to the rings, below 0 within them");
    Dual<2> aperture MEANING("Distance to the opening under them, below 0 inside it") = INFINITY;
    Dual<2> stop = -INFINITY;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FRAMES]

MEANING("A place in a frame turned about the face of its wall, as a piece has one, which ends at its edges and closes on no tile") static inline auto turned_by(
    const metal::float2x2 frame, const Surface_location& at) -> Surface_location {
    return with<&Surface_location::sides>(frame * at, metal::array<metal::packed_float3, 2>{});
}

inline auto material_zone::framed(const Surface_location& wall) const -> Surface_location { return turned_by(metal::transpose(rotation(turn)), wall.shifted(float3(-float2(place), 0.0F))); }

// --- [CURVES]

inline auto material_zone::placed(const Surface_location& at) const -> Curve_place {
    struct Nearest {
        Curve_place place;
        float reach;
        float3 last;
        float2 away;
        float2 facing;
    };

    const Surface_location local = framed(at);
    const uint count = sides_of(*this);
    const auto traced = [&](const uint index, const Nearest held) __attribute__((always_inline)) {
        const float3 next = corner(index + 1U);
        const float2 chord = next.xy - held.last.xy;
        const float bulge = held.last.z;
        const Outline_side side = outline_side(held.last, next.xy, local.point.xy, index);
        const float run = curve_side_length(chord, bulge);
        const Dual<2> along = curve_side_along(side, held.last, next.xy, local);
        const bool before = along.value < 0.0F && (closed != 0U || index > 0U);
        const bool after = along.value > run && (closed != 0U || index + 1U < count);
        const bool past = before || after;
        const float2 swing(1.0F - bulge * bulge, before ? -2.0F * bulge : 2.0F * bulge);
        const float2 facing = safe_normalize(float2(metal::dot(swing.yx, chord), -metal::dot(swing, chord * float2(1.0F, -1.0F))));

        const Curve_place nearer{(past ? Dual<2>(metal::clamp(along.value, 0.0F, run)) : along) + held.place.length, -side.measured(local), 0.0F, 0.0F, index};
        const float2 away = past ? local.point.xy - (before ? held.last.xy : next.xy) : side.nearest;
        const float reach = metal::length(away);
        const bool closest = reach < held.reach;
        const bool shared = past && reach == held.reach;
        const float2 out = float(past) * facing;
        return Nearest{
            with<&Curve_place::length, &Curve_place::turned>(closest ? nearer : held.place, held.place.length + run, held.place.turned + curve_side_turn(bulge)),
            metal::min(reach, held.reach),
            next,
            closest ? away : held.away,
            closest ? out : held.facing + float(shared) * out,
        };
    };
    const Nearest start{{.outward = -INFINITY, .length = 0.0F, .turned = 0.0F, .side = 0U}, INFINITY, count > 0U ? corner(0U) : float3(0.0F), 0.0F, 0.0F};
    const Nearest found = fold(Steps<field_rows_limit>(count), start, traced);
    const auto rounded = [&] {
        const float sign = metal::dot(found.away, found.facing) > 0.0F ? -1.0F : 1.0F;
        const float bend = safe_div(sign, found.reach);
        return with<&Curve_place::outward>(found.place, Outline_side{found.reach, sign * found.reach, found.away * bend, bend}.measured(local));
    };
    return metal::any(found.facing != 0.0F) ? rounded() : found.place;
}

inline auto material_zone::along_side(const uint side, const float share) const -> Curve_station {
    const float3 from = corner(side);
    const float2 chord = corner(side + 1U).xy - from.xy;
    const float turned = curve_side_turn(from.z);
    const float2 heading = safe_normalize(chord);
    const float half_way = 0.5F * turned * share;
    const float reach = curve_side_length(chord, from.z) * share * sinc(half_way * M_1_PI_F);
    const float2 way = rotation(turn + half_way - 0.5F * turned) * heading;
    const float2 onward = rotation(turn + 2.0F * half_way - 0.5F * turned) * heading;
    return {float2(place) + rotation(turn) * from.xy + reach * way, float2(-onward.y, onward.x)};
}

inline auto material_zone::station(const float along) const -> Curve_station {
    struct Walk {
        uint side;
        float left;
        float run;
    };

    const auto passed = [&](const uint, const Walk held) { return Walk{held.side + 1U, held.left - held.run, side_length(held.side + 1U)}; };
    const Walk found = fold(Steps<field_rows_limit>(metal::max(sides_of(*this), 1U) - 1U), Walk{0U, along, side_length(0U)}, passed, [](const Walk held) { return held.left > held.run; });
    return along_side(found.side, safe_div(found.left, found.run));
}

inline auto material_zone::bedded(const Curve_station at) const -> Curve_station {
    const float2 ray = at.place - float2(place) + rotation(turn) * float2(-aim_along, aim) * span;
    return {at.place, aim > 0.0F ? safe_div(ray, float2(metal::dot(ray, at.outward)), at.outward) : at.outward};
}

[[gnu::always_inline]] inline auto material_zone::homed(const float2 near, const float2 period, const float2 pitch) const -> Placed_zone {
    const uint2 count = copies();
    const uint segments = sides_of(*this);
    const auto wider = [&](const uint index, const float4 held) {
        const float2 at = along_side(index / 2U, 0.5F * float(index % 2U)).place;
        return float4(metal::min(held.xy, at), metal::max(held.zw, at));
    };
    const auto moved = [&]() __attribute__((always_inline)) -> Placed_zone {
        const float2 last = along_side(segments - 1U, 1.0F).place;
        const float4 soffit = fold(Steps<2U * field_rows_limit>(2U * segments), float4(last, last), wider);
        const float2 down = -jamb * rotation(turn)[1];
        const float2 thick = Zone_rings{*this, pitch, 1.0F}.ends(rings.count);
        const float reach = metal::max(thick.x, thick.y);
        const float4 box(soffit.xy + metal::min(down, 0.0F) - reach, soffit.zw + metal::max(down, 0.0F) + reach);
        const float2 beyond = float2(step) * float2(count - 1U);
        const float4 all(box.xy + metal::min(beyond, 0.0F), box.zw + metal::max(beyond, 0.0F));
        const float2 taken = metal::select(float2(0.0F), period, period >= all.zw - all.xy);
        const float2 shift = taken * metal::rint(safe_div(near - 0.5F * (all.xy + all.zw), taken));
        const float2 number = metal::rint(safe_div(near - shift - 0.5F * (box.xy + box.zw), float2(step)));
        return {with<&material_zone::place>(*this, metal::packed_float2(float2(place) + shift)), uint2(metal::clamp(number, float2(0.0F), float2(count - 1U)))};
    };
    return segments > 0U && (metal::any(period > 0.0F) || metal::any(count > 1U)) ? moved() : Placed_zone{*this, uint2(0U)};
}

[[gnu::always_inline]] inline auto material_zone::cut(const Surface_location& wall, const float2 pitch) const -> Zone_cut {
    return by_reference([&]() __attribute__((always_inline)) -> Zone_cut {
        const Surface_location local = framed(wall);
        const Dual<2> above = plane_axis(local, float2(0.0F, 1.0F));
        const Dual<2> across = plane_axis(local, float2(1.0F, 0.0F));
        const float depth = aim * span;
        const float target = aim_along * span;
        const auto aimed = [&] {
            const Dual<2> foot = target + (across - target) * depth / max(above + depth, 0.5F * depth);
            const float2 way = bearing(turn);
            const Dual_vector<3, 2> springing{{{foot * way.x + place[0], foot * way.y + place[1], Dual<2>()}}};
            return with<&Curve_place::along>(placed(wall), placed(Surface_location::of(springing, wall.outward)).along);
        };
        const Curve_place at = depth > 0.0F ? aimed() : placed(wall);
        const Zone_rings laid{*this, pitch, at.length};
        const Dual<2> under = closed != 0U || above.value >= 0.0F ? at.outward : abs(across) - 0.5F * span;
        const auto beyond = [&](const float side) {
            const float2 lean = safe_normalize(float2(depth, 0.5F * span - side * target));
            return side * (across - target) * lean.x - (above + depth) * lean.y;
        };
        const Dual<2> past = closed != 0U ? Dual<2>(-INFINITY) : aim > 0.0F ? max(beyond(-1.0F), beyond(1.0F)) : max(-at.along, at.along - at.length);
        const Dual<2> band = max(max(at.outward - laid.at(laid.ends(rings.count), at.along), -at.outward), past);
        const Dual<2> stop = limit(wall);
        const Dual<2> aperture = jamb <= 0.0F || sides_of(*this) == 0U ? Dual<2>(INFINITY) : closed != 0U ? under : max(under, -above - jamb);
        return {at, laid, max(band, stop), max(aperture, stop), stop};
    });
}

#endif
