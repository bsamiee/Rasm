#pragma once

#include "../../shading/primitives.h"
#include "../aggregates/matrix.h"
#include "../coatings/films.h"
#include "../layouts/joints.h"
#include "../layouts/units.h"
#include "../stage.h"
#include "brick.h"
#ifdef __METAL_VERSION__
#include "../aggregates/packing.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_rosettes = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.15F) material_glaze {
    material_coating melt;
    material_spots spots MEANING("Crystals that gathered where bubbles broke");
    material_spots pinholes MEANING("Bubbles that broke as the melt set");
    STAGE

#ifdef __METAL_VERSION__
    template <typename Body>
    auto over(const Surface_state held, const Body body) const -> Surface_state;
#endif
} material_glaze;

typedef struct material_rosette {
    packed_float3 color COLOR("Color of its petals or ring, linear Rec.709");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ground it hides, 0 for none");
    packed_float2 place PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Center from the middle of a tile toward its nearer side, then along that side, over half a tile and mirrored to every side");
    float radius PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Distance of a petal or ring from that center, over half a tile");
    float length PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Length of a petal or width of a ring, over half a tile");
    float width PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Width of a petal over half a tile");
    float taper PARAMETER(parameter_unit_one, -0.95F, 0.95F, "Widening of a petal away from its center, 0 for an ellipse");
    float turn PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Turn over the distance between petals");
    uint32_t petals PARAMETER(parameter_unit_one, 0, 64, "Petals around the center, 0 for a ring");
} material_rosette;

typedef struct material_motif {
    material_rosette rosettes MEANING("Rings and flowers of the ornament, each painted over the ones before it")[material_rosettes];
    packed_float3 ink COLOR("Color of the outline, linear Rec.709");
    float outline PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of the outline inside each figure, over half a tile") USUAL(0.0F, 0.04F);
    float rise PARAMETER(parameter_unit_meter, -0.005F, 0.005F, "Height of the paint over its ground") USUAL(0.0F, 0.0008F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Standard deviation of a painted edge from its curve") USUAL(0.0F, 0.0006F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between those departures") USUAL(0.005F, 0.05F);
    uint32_t seed MEANING("Draw of the hand that painted it");
#ifdef __METAL_VERSION__
    auto painted(const Surface_state held, const Surface_location within, const float2 half_extent) const -> Surface_state;
#endif
} material_motif;

typedef struct ROLE(substance, 0.6F) material_glazed_tile {
    material_matrix clay;
    material_forming forming;
    material_glaze glaze;
    material_motif motif MEANING("Ornament painted on each tile");
    material_units units;
    material_joint joint;
    material_matrix grout;
    STAGE
} material_glazed_tile;

enum { material_glazed_tile_clay = 0U, material_glazed_tile_glaze = 1U, material_glazed_tile_grout = 2U };

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Body>
inline auto material_glaze::over(const Surface_state held, const Body body) const -> Surface_state {
    return melt.over(held, body) >> spots >> pinholes;
}

inline auto material_glaze::operator()(const Surface_state held) const -> Surface_state { return held >> melt >> spots >> pinholes; }

inline auto material_motif::painted(const Surface_state held, const Surface_location within, const float2 half_extent) const -> Surface_state {
    const Dual<2> beside = abs(plane_axis(within, float2(1.0F, 0.0F))) * (1.0F / half_extent.x);
    const Dual<2> above = abs(plane_axis(within, float2(0.0F, 1.0F))) * (1.0F / half_extent.y);
    const Dual<2> strayed = wander > 0.0F ? ruggedness(held.stock, reach, brownian, seed) * (wander / metal::min(half_extent.x, half_extent.y)) : Dual<2>();
    return fold(Steps<material_rosettes>(), held, [&](const uint index, const Surface_state ground) {
        const material_rosette figure = rosettes[index];
        const auto inked = [&] {
            const Dual<2> x = max(beside, above) - figure.place.x;
            const Dual<2> y = min(beside, above) - figure.place.y;
            const Dual<2> distance = length(x, y);
            const auto petal = [&] {
                const float count = float(figure.petals);
                const Dual<2> around = turn(x, y) * count + figure.turn;
                const Dual<2> bearing_off = (around - metal::rint(around.value)) * (2.0F / count);
                const Dual<2> outward = (distance * cospi(bearing_off) - figure.radius) * (2.0F / figure.length);
                const Dual<2> breadth = 0.5F * figure.width * (1.0F + figure.taper * max(min(outward, 1.0F), -1.0F));
                return (length(outward, distance * cospi(bearing_off - 0.5F) / breadth) - 1.0F) * (0.5F * metal::min(figure.length, figure.width));
            };
            const Dual<2> edge = (figure.petals > 0U ? petal() : abs(distance - figure.radius) - 0.5F * figure.length) + strayed;
            const Dual<2> share = coverage(edge) * figure.opacity;
            const float3 body = outline > 0.0F ? metal::mix(float3(ink), float3(figure.color), coverage(edge + outline).value) : float3(figure.color);
            return ground.with<&Surface_state::surface>(recolored(ground.surface, metal::mix(ground.surface.base.rgb, body, share.value))).raised(share * rise);
        };
        return figure.opacity * figure.length > 0.0F && (figure.petals == 0U || figure.width > 0.0F) ? inked() : ground;
    });
}

inline auto material_glazed_tile::operator()(const Surface_state held) const -> Surface_state {
    const Laid_unit laid = units.laid(held);
    const Surface_state unit = laid.state;
    const Surface_state piece = unit.with<&Surface_state::site, &Surface_state::constituent>(unit.stock, uint(material_glazed_tile_clay));
    const Surface_state fired = glaze.over(piece, [&](const Surface_state at) { return at >> clay >> forming; }).with<&Surface_state::site>(held.site);
    const Surface_state decorated =
        motif.painted(fired, {float3(laid.local, 0.0F), unit.stock.dx, unit.stock.dy}, metal::max(laid.half_extent - 0.5F * metal::max(units.joint.x, units.joint.y), FLT_MIN));
    return pointed(decorated, joint.bedded(unit).with<&Surface_state::constituent>(uint(material_glazed_tile_grout)) >> grout);
}

#endif
