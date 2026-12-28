#pragma once

#include "forming.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "kiln.h"
#include "motif.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/random/distributions.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_perforations {
    uint32_t columns PARAMETER(parameter_unit_one, 0, 64, "Openings across a face, 0 for solid stock");
    uint32_t rows PARAMETER(parameter_unit_one, 0, 64, "Openings up a face, 0 for solid stock");
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Width and height of each opening") USUAL(0.01F, 0.05F);
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the middles of openings") USUAL(0.02F, 0.1F);
    float corner PARAMETER(parameter_unit_meter, 0.0F, 0.25F, "Radius at the corners of each opening, half its width for a round one") USUAL(0.0F, 0.02F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Depth of an opening through the piece, 0 for solid stock") USUAL(0.0F, 0.12F);
    float bevel PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width over which the face turns into the bore") USUAL(0.0F, 0.003F);
#ifdef __METAL_VERSION__
    auto bored(const Surface_state held) const -> Dual<2>;
#endif
} material_perforations;

typedef struct material_inlay {
    uint32_t clay WORD("Clay it was filled with");
    material_motif motif MEANING("Drawing it fills");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth it was pressed or poured into the raw body, worn through where more than that is gone") USUAL(0.001F, 0.01F);
    float gape PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Width of the gap it left at its border as it shrank") USUAL(0.0F, 0.0005F);
} material_inlay;

ROWS(material_inlay);

typedef struct ROLE(substance, 1.0F) material_fired_clay {
    material_units units MEANING("Pieces laid in a pattern, one undivided body where their size is 0");
    material_clay_rows clays MEANING("Clays the pieces are made of. A lot names its own, the first answers for one that names none, and without any the surface beneath is fired as it is");
    material_forming_rows formings MEANING("Ways they are shaped, found by a lot in the same way");
    material_inlay_rows inlays MEANING("Other clays let into them before the fire, each over the ones before it");
    material_kiln kiln;
    material_perforations perforations;
    STAGE
} material_fired_clay;

#ifdef __METAL_VERSION__

struct Inlaid {
    uint clay = 0U;
    Dual<2> share = 0.0F;
    Dual<2> rise = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_perforations::bored(const Surface_state held) const -> Dual<2> {
    const auto bore = [&] {
        const Surface_location frame = held.unit.within;
        const float2 opening(size);
        const float2 repeat = metal::max(float2(pitch), opening);
        const float2 limit = (float2(columns, rows) - 1.0F) * 0.5F;
        const float2 index = metal::clamp(metal::rint(frame.point.xy / repeat + limit) - limit, -limit, limit);
        const Surface_location local{frame.point - float3(index * repeat, 0.0F), frame.dx, frame.dy};
        const float radius = metal::min(corner, 0.5F * metal::min(opening.x, opening.y));
        const auto side = [&](const float2 axis) { return abs(plane_axis(local, axis)) - (0.5F * metal::dot(opening, axis) - radius); };
        const Dual<2> cavity = shape_coverage(corner_distance(side(float2(1.0F, 0.0F)), side(float2(0.0F, 1.0F))) - radius, bevel);
        const float2 span = frame.span().xy / repeat;
        const float seen = frequency_clamp(metal::max(span.x, span.y));
        const auto mean = [&] {
            const float2 extent = (limit + 0.5F) * repeat;
            const auto inside = [&](const float2 axis) { return outline_coverage(plane_axis(frame, axis), 2.0F * metal::dot(extent, axis)); };
            const float open = opening.x * opening.y - (4.0F - M_PI_F) * radius * radius;
            return inside(float2(1.0F, 0.0F)) * inside(float2(0.0F, 1.0F)) * (open / (repeat.x * repeat.y));
        };
        return unit_coverage(held.edge) * (seen < 1.0F ? mix(mean(), cavity, seen) : cavity);
    };
    return columns > 0U && rows > 0U && size[0] > 0.0F && size[1] > 0.0F && depth > 0.0F ? bore() : Dual<2>();
}

[[gnu::always_inline]] inline auto material_fired_clay::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state piece = units.laid(held, [&](const Unit_identity unit, const float3 center, const float2 period) { return kiln.distorted(unit, center, period, clays); });
    const Dual<2> hole = perforations.bored(piece);
    const Surface_state bored = hole.value > 0.0F ? broken_off(piece, Chipped{hole * perforations.depth, hole}) : piece;
    const Kiln_exposure exposure = kiln.exposure(bored.unit.own, float3(bored.unit.center), float2(bored.unit.period));
    const uint clay = exposure.lot.clay;
    const float kelvin = exposure.temperature;
    const material_mix batch = entry_named<material_clay>(clays, clay).body;
    const material_forming forming = entry_named<material_forming>(formings, exposure.lot.forming);
    const Surface_state body = batch.formed(bored, {.pressed = float(!cut_through(bored.unit))});
    const Surface_state shaped = forming.shaped(body, batch.matrix.skin.thickness, clay_answer<&material_clay::cracking>(clays, clay, kelvin, 0.0F).x);
    const Tile_frame frame = Tile_frame::of(shaped.unit);
    const auto shrunk = [&](const uint name) { return clay_answer<&material_clay::shrinkage>(clays, name, kelvin, 0.0F).x; };
    const float lost = inlays.count > 0U ? shrunk(clay) : 0.0F;
    const Inlaid inlaid = fold(Steps<field_rows_limit>(inlays.count), Inlaid{}, [&](const uint index, const Inlaid before) {
        const material_inlay inlay = inlays.first[index];
        const auto filled = [&] {
            const Dual<2> edge = inlay.motif.traced(shaped, frame).edge;
            const Dual<2> left = 1.0F - Opened_body::of(shaped).deeper(0.9F * inlay.depth, inlay.depth);
            const Dual<2> share = shape_coverage(edge) * left;
            const Dual<2> sunk = share * (inlay.depth * (shrunk(inlay.clay) - lost));
            const Dual<2> gap = inlay.gape > 0.0F ? crowned(1.0F)(edge * (2.0F / inlay.gape)) * left * (0.5F * farthest_deviation * inlay.gape) : Dual<2>();
            return Inlaid{share.value > before.share.value ? inlay.clay : before.clay, max(before.share, share), before.rise - sunk - gap};
        };
        return frame.holds(inlay.motif.kind, inlay.motif.lot) && inlay.depth > 0.0F ? filled() : before;
    });
    return pierced(kiln.fired(shaped.raised(inlaid.rise), exposure, clays, inlaid.clay, inlaid.share), 1.0F - hole.value);
}

#endif
