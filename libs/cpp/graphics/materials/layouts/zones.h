#pragma once

#include "graphics/materials/slots.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/outlines.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_curve_corner {
    packed_float2 place PARAMETER(parameter_unit_one, -100.0F, 100.0F, "Place of the corner in clear spans from the middle of the springing line, y up");
    float bulge PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Bulge of the side that leaves it: tangent of a quarter of its arc, 0 straight, above 0 to the right of the way the curve runs");
} material_curve_corner;

ROWS(material_curve_corner);

typedef struct material_ring {
    float crown PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Thickness at the crown") USUAL(0.1F, 0.5F);
    float springing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Thickness at the springing") USUAL(0.1F, 0.5F);
    float unit PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of a voussoir with its joint halfway through the ring, where no count is given") USUAL(0.05F, 0.3F);
    uint32_t voussoirs PARAMETER(parameter_unit_one, 0, 4095, "Voussoirs in the ring, 0 for the odd count nearest to that width, so that a key stands at the crown");
    uint32_t joint ENTRY("bond.joints", "Joint between its voussoirs");
    uint32_t inside ENTRY("bond.divisions", "Division a voussoir follows through its depth, none for one whole stone");
} material_ring;

ROWS(material_ring);

typedef enum material_sliver : uint32_t {
    material_sliver_kept MEANING("Left as cut"),
    material_sliver_dropped MEANING("Left out, the joint filling its place"),
    material_sliver_merged MEANING("Laid as one with the unit beside it")
} material_sliver;

typedef struct material_zone {
    material_curve_corner_rows curve MEANING("Corners the edge runs through in turn");
    material_ring_rows rings MEANING("Rings on the curve, from the soffit out");
    packed_float2 place PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Middle of its springing line on the wall, y up");
    float span PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Clear span, which the places of the curve count") USUAL(0.6F, 6.0F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the zone on the wall");
    uint32_t closed PARAMETER(parameter_unit_one, 0, 1, "1 where the last corner joins the first");
    packed_float2 anchor PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Point of the pattern inside that stands on the axis of the zone, as shares of its two steps, 0 for its first unit");
    float least PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a unit below which a piece at the edge is a sliver") USUAL(0.0F, 0.4F);
    material_sliver slivers;
#ifdef __METAL_VERSION__
    auto placed(const Surface_location at) const -> struct Curve_place;
#endif
} material_zone;

ROWS(material_zone);

#ifdef __METAL_VERSION__

struct Curve_place {
    Dual<2> along MEANING("Meters along the curve to the nearest point of it");
    Dual<2> outward MEANING("Meters from the curve, above 0 to the left of the way it runs, which is the back of an arch written from left to right");
    float length MEANING("Meters of the whole curve");
    float turned MEANING("Turn of the whole curve in radians, above 0 to the left");
    uint side MEANING("Side it is nearest to, counted from 0");

    auto voussoir(const material_ring ring) const -> struct Ring_place;
};

struct Ring_place {
    float thickness MEANING("Meters from the soffit to the back here");
    int index MEANING("Voussoir counted from the crown, the key at 0, above 0 the way the curve runs");
    int count;
    float2 ends MEANING("Meters along the curve where its two beds meet the soffit");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CURVES]

static inline auto curve_side_turn(const float bulge) -> float { return 4.0F * metal::atan(bulge); }

static inline auto curve_side_length(const float2 chord, const float bulge) -> float {
    const float span = metal::length(chord);
    return bulge != 0.0F ? span * (1.0F + bulge * bulge) * metal::atan(bulge) / bulge : span;
}

static inline auto curve_side_along(const Outline_side side, const float3 from, const float2 to, const Surface_location at) -> Dual<2> {
    const float2 chord = to - from.xy;
    const float bulge = from.z;
    const float2 heading = safe_normalize(chord);
    const auto arced = [&] {
        const float2 middle(heading.y, -heading.x);
        const float radius = metal::length(chord) * (1.0F + bulge * bulge) / (4.0F * bulge);
        const float angle = metal::precise::atan2(wedge(middle, side.normal), metal::dot(middle, side.normal));
        return with<&Dual<2>::value>(side.turning(at) * radius, 0.5F * curve_side_length(chord, bulge) + radius * angle);
    };
    return bulge != 0.0F ? arced() : plane_axis({at.point - float3(from.xy, 0.0F), at.dx, at.dy}, heading);
}

inline auto material_zone::placed(const Surface_location at) const -> Curve_place {
    struct Nearest {
        Curve_place place;
        float reach;
        float3 last;
        float2 away;
        float2 facing;
    };

    const metal::float2x2 frame = metal::transpose(rotation(turn));
    const auto framed = [&](const float2 held) { return float3(frame * held, 0.0F); };
    const Surface_location local{framed(at.point.xy - float2(place)), framed(at.dx.xy), framed(at.dy.xy)};
    const auto corner = [&](const uint index) { return float3(float2(curve.first[index].place) * span, curve.first[index].bulge); };
    const uint sides = curve.count - metal::min(curve.count, closed != 0U ? 0U : 1U);
    const auto traced = [&](const uint index, const Nearest held) {
        const float3 next = corner((index + 1U) % curve.count);
        const float2 chord = next.xy - held.last.xy;
        const float bulge = held.last.z;
        const Outline_side side = outline_side(held.last, next.xy, local.point.xy, index);
        const float run = curve_side_length(chord, bulge);
        const Dual<2> along = curve_side_along(side, held.last, next.xy, local);
        const bool before = along.value < 0.0F && (closed != 0U || index > 0U);
        const bool after = along.value > run && (closed != 0U || index + 1U < sides);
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
    const Nearest start{{.outward = -INFINITY, .length = 0.0F, .turned = 0.0F, .side = 0U}, INFINITY, sides > 0U ? corner(0U) : float3(0.0F), 0.0F, 0.0F};
    const Nearest found = fold(Steps<material_rows_limit>(sides), start, traced);
    const auto rounded = [&] {
        const float sign = metal::dot(found.away, found.facing) > 0.0F ? -1.0F : 1.0F;
        const float bend = safe_div(sign, found.reach);
        return with<&Curve_place::outward>(found.place, Outline_side{found.reach, sign * found.reach, found.away * bend, bend}.measured(local));
    };
    return metal::any(found.facing != 0.0F) ? rounded() : found.place;
}

// --- [RINGS]

inline auto Curve_place::voussoir(const material_ring ring) const -> Ring_place {
    const float share = metal::abs(2.0F * metal::saturate(safe_div(along.value, length)) - 1.0F);
    const float thickness = metal::mix(ring.crown, ring.springing, share);
    const float middle = length - 0.25F * turned * (ring.crown + ring.springing);
    const uint pairs = Steps<2047U>(metal::rint(0.5F * (safe_div(middle, ring.unit) - 1.0F))).count;
    const int count = ring.voussoirs > 0U ? int(ring.voussoirs) : int(2U * pairs + 1U);
    const float step = length / float(count);
    const int place = metal::clamp(int(metal::floor(along.value / step)), 0, count - 1);
    return {thickness, place - count / 2, count, float2(float(place), float(place + 1)) * step};
}

#endif
