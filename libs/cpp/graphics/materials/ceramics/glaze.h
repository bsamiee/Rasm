#pragma once

#include "brick.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/coatings/films.h"
#include "graphics/materials/layouts/joints.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/aggregates/packing.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_rosettes = 8, material_motif_strokes = 16 };

enum { material_glazed_tile_clay = 0U, material_glazed_tile_glaze = 1U, material_glazed_tile_grout = 2U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_decoration_layer : uint32_t { material_decoration_layer_overglaze, material_decoration_layer_underglaze } material_decoration_layer;

typedef enum material_decoration_symmetry : uint32_t { material_decoration_symmetry_octants, material_decoration_symmetry_quadrants, material_decoration_symmetry_single } material_decoration_symmetry;

typedef struct ROLE(finish, 0.15F) material_glaze {
    material_coating melt;
    material_spots spots MEANING("Crystals that gathered where bubbles broke");
    material_spots pinholes MEANING("Bubbles that broke as the melt set");
    float heat PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Heat of the glaze firing relative to the body firing");
    float flux PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Doublings of melt flow per step of kiln heat");
    STAGE

#ifdef __METAL_VERSION__
    template <typename Apply>
    auto over(const Surface_state bare, const float temperature, const float bare_share, const Apply apply) const -> Surface_state;
    auto finished(const Surface_state bare, const Surface_state fired, const float fluidity) const -> Surface_state;
#endif
} material_glaze;

typedef struct material_rosette {
    packed_float3 color COLOR("Color of its petals or ring, linear Rec.709");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ground it hides, 0 for none");
    packed_float2 place PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Center in the chosen symmetry frame, in half-tile units");
    float radius PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Distance of a petal or ring from that center, over half a tile");
    float length PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Length of a petal or width of a ring, over half a tile");
    float width PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Width of a petal over half a tile");
    float taper PARAMETER(parameter_unit_one, -0.95F, 0.95F, "Widening of a petal away from its center, 0 for an ellipse");
    float turn PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Turn over the distance between petals");
    uint32_t petals PARAMETER(parameter_unit_one, 0, 64, "Petals around the center, 0 for a ring");
    material_decoration_symmetry symmetry;
    material_decoration_layer layer;
} material_rosette;

typedef struct material_motif_stroke {
    packed_float3 color COLOR("Color of a painted line, linear Rec.709");
    packed_float2 start PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Start of the line in half-tile units");
    packed_float2 end PARAMETER(parameter_unit_one, -2.0F, 2.0F, "End of the line in half-tile units");
    float width PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Width of the line in half-tile units");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Pigment opacity");
    material_decoration_layer layer;
} material_motif_stroke;

typedef struct material_motif {
    material_rosette rosettes MEANING("Rings and flowers of the ornament, each painted over the ones before it")[material_rosettes];
    material_motif_stroke strokes MEANING("Lines of the ornament, each painted over the ones before it")[material_motif_strokes];
    packed_float3 ink COLOR("Color of the outline, linear Rec.709");
    float outline PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of the outline inside each figure, over half a tile") USUAL(0.0F, 0.04F);
    float rise PARAMETER(parameter_unit_meter, -0.005F, 0.005F, "Height of the paint over its ground") USUAL(0.0F, 0.0008F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Standard deviation of a painted edge from its curve") USUAL(0.0F, 0.0006F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between those departures") USUAL(0.005F, 0.05F);
    uint32_t seed MEANING("Draw of the hand that painted it");
#ifdef __METAL_VERSION__
    auto painted(const Surface_state held, const Dual<2> wear, const Surface_location within, const float2 half_extent, const material_decoration_layer layer) const -> Surface_state;
#endif
} material_motif;

typedef struct ROLE(substance, 0.6F) material_glazed_tile {
    material_units units;
    material_glaze glaze;
    material_matrix clay;
    material_forming forming;
    material_kiln firing;
    material_motif motif MEANING("Ornament painted on each tile");
    material_joint joint;
    material_matrix grout;
    packed_float4 unglazed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of each kind of piece left without glaze");
    STAGE
} material_glazed_tile;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GLAZE_APPLICATION]

template <typename Apply>
inline auto material_glaze::over(const Surface_state bare, const float temperature, const float bare_share, const Apply apply) const -> Surface_state {
    const auto glazed = [&] {
        const float fluidity = metal::exp2(flux * metal::clamp(temperature + heat, -1.0F, 1.0F));
        const float spread = metal::sqrt(fluidity);
        const material_film film = with<&material_film::leveling, &material_film::drainage, &material_film::roughness>(
            melt.film, melt.film.leveling * fluidity, melt.film.drainage * spread, metal::saturate(melt.film.roughness / spread));
        const Surface_state fired = finished(bare, apply(with<&material_coating::film>(melt, film)), fluidity);
        return bare_share > 0.0F ? covered(fired, bare, bare_share) : fired;
    };
    return melt.film.thickness > 0.0F && bare_share < 1.0F ? glazed() : bare;
}

inline auto material_glaze::finished(const Surface_state bare, const Surface_state fired, const float fluidity) const -> Surface_state {
    const Dual<2> thickness = max(fired.coat - bare.coat, 0.0F);
    const auto settled = [&](const material_spots feature, const Surface_state ground, const bool bubble) {
        const Dual<2> survives = feature.depth > 0.0F ? smoothstep(0.5F * feature.depth, feature.depth, thickness) : Dual<2>(1.0F);
        const auto formed = [&] {
            const Dual<2> amplitude = bubble && feature.relief < 0.0F ? min(1.0F, thickness * (-2.0F / (feature.size * feature.relief))) : Dual<2>(1.0F);
            const float retained = bubble ? metal::min(1.0F, 1.0F / fluidity) : metal::min(1.0F, fluidity);
            return with<&material_spots::depth>(feature, 0.0F).settled(ground, survives * retained, amplitude);
        };
        return feature.share > 0.0F && feature.size > 0.0F && thickness.value > 0.0F && survives.value > 0.0F ? formed() : ground;
    };
    return settled(pinholes, settled(spots, fired, false), true);
}

inline auto material_glaze::operator()(const Surface_state held) const -> Surface_state {
    return over(held, 0.0F, 0.0F, [&](const material_coating& coating) { return held >> coating; });
}

// --- [MOTIF]

inline auto material_motif::painted(const Surface_state held, const Dual<2> wear, const Surface_location within, const float2 half_extent, const material_decoration_layer layer) const
    -> Surface_state {
    const Dual<2> across = plane_axis(within, float2(1.0F, 0.0F)) * (1.0F / half_extent.x);
    const Dual<2> up = plane_axis(within, float2(0.0F, 1.0F)) * (1.0F / half_extent.y);
    const Dual<2> strayed = wander > 0.0F ? ruggedness(held.stock, reach, metal::exp2(-brownian), seed) * (wander / metal::min(half_extent.x, half_extent.y)) : Dual<2>();
    const auto reflected = [&](const material_decoration_symmetry symmetry) -> Dual_vector<2, 2> {
        const Dual<2> beside = abs(across);
        const Dual<2> above = abs(up);
        switch (symmetry) {
        case material_decoration_symmetry_octants:
            return {{{max(beside, above), min(beside, above)}}};
        case material_decoration_symmetry_quadrants:
            return {{{beside, above}}};
        case material_decoration_symmetry_single:
            return {{{across, up}}};
        }
    };
    const auto colored = [&](const Surface_state ground, const Dual<2> edge, const float3 color, const float opacity) {
        const Dual<2> margin = edge + strayed;
        const Dual<2> share = coverage(margin) * opacity * (1.0F - wear);
        const float3 body = outline > 0.0F ? metal::mix(float3(ink), color, coverage(margin + outline).value) : color;
        return ground.with<&Surface_state::surface>(recolored(ground.surface, metal::mix(ground.surface.base.rgb, body, share.value))).raised(share * rise);
    };
    const Surface_state flowers = fold(Steps<material_rosettes>(), held, [&](const uint index, const Surface_state ground) {
        const material_rosette figure = rosettes[index];
        const auto inked = [&] {
            const Dual_vector<2, 2> local = reflected(figure.symmetry);
            const Dual<2> x = local[0] - figure.place.x;
            const Dual<2> y = local[1] - figure.place.y;
            const Dual<2> distance = length(x, y);
            const auto petal = [&] {
                const float count = float(figure.petals);
                const Dual<2> around = turn(x, y) * count + figure.turn;
                const Dual<2> bearing_off = (around - metal::rint(around.value)) * (2.0F / count);
                const Dual<2> outward = (distance * cospi(bearing_off) - figure.radius) * (2.0F / figure.length);
                const Dual<2> breadth = 0.5F * figure.width * (1.0F + figure.taper * max(min(outward, 1.0F), -1.0F));
                return (length(outward, distance * cospi(bearing_off - 0.5F) / breadth) - 1.0F) * (0.5F * metal::min(figure.length, figure.width));
            };
            const Dual<2> edge = figure.petals > 0U ? petal() : abs(distance - figure.radius) - 0.5F * figure.length;
            return colored(ground, edge, float3(figure.color), figure.opacity);
        };
        return figure.layer == layer && figure.opacity * figure.length > 0.0F && (figure.petals == 0U || figure.width > 0.0F) ? inked() : ground;
    });
    return fold(Steps<material_motif_strokes>(), flowers, [&](const uint index, const Surface_state ground) {
        const material_motif_stroke stroke = strokes[index];
        const auto drawn = [&] {
            const Dual<2> edge = sqrt(segment_distance_squared(across, up, float2(stroke.start), float2(stroke.end))) - 0.5F * stroke.width;
            return colored(ground, edge, float3(stroke.color), stroke.opacity);
        };
        return stroke.layer == layer && stroke.opacity * stroke.width > 0.0F ? drawn() : ground;
    });
}

// --- [GLAZED_TILE]

inline auto material_glazed_tile::operator()(const Surface_state held) const -> Surface_state {
    const Laid_unit laid = units.laid(held, [&](const auto key, const auto center, const float2 period) { return firing.distorted(key, center, period); });
    const Surface_state unit = laid.state;
    const Surface_state piece = unit.with<&Surface_state::site, &Surface_state::constituent>(unit.stock, uint(material_glazed_tile_clay));
    const Kiln_exposure kiln = firing.exposure(unit.element, laid.center, laid.period);
    const float2 extent = metal::max(laid.half_extent - 0.5F * units.joint, finest_relief);
    const auto fired = [&](const Surface_state at, const Dual<2> wear) {
        const Surface_location within{laid.within.point, at.stock.dx, at.stock.dy};
        const Formed_clay pressed = forming.shaped(clay.formed(at, wear), wear);
        const Surface_state painted = motif.painted(firing.fired(pressed.state, kiln), pressed.wear, within, extent, material_decoration_layer_underglaze);
        return Formed_clay{painted, pressed.wear};
    };
    const Formed_clay bare = fired(piece, laid.wear);
    const auto coated = [&](const material_coating& coating) {
        const auto ground = [&](const Surface_state at) {
            const float scale = safe_div(at.stock.footprint(), piece.stock.footprint(), 1.0F);
            return fired(at, laid.wear.pulled_back(metal::float2x2(scale))).state;
        };
        const Leveled_substrate under = leveled(piece, coating.film.leveling, bare.state, ground);
        return coating.over(bare.state, under.smoothed_height, bare.wear);
    };
    const Surface_state body = glaze.over(bare.state, kiln.heat, float4(unglazed)[metal::min(unit.part, 3U)], coated).with<&Surface_state::site>(held.site);
    const Surface_state decorated = motif.painted(body, bare.wear, laid.within, extent, material_decoration_layer_overglaze);
    return laid.clipped(pointed(decorated, joint.bedded(unit).with<&Surface_state::constituent>(uint(material_glazed_tile_grout)) >> grout));
}

#endif
