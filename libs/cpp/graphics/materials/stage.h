#pragma once

#include "data/parameters/parameter.h" // IWYU pragma: export
#include "graphics/shading/primitives.h"

#include "slots.h" // IWYU pragma: export

#ifdef __METAL_VERSION__
#include "graphics/imaging/relief/domain.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/flakes.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"

#include "texel.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_stated_steps_limit = 8 };

enum { material_varied_constant, material_carried_constant, material_absent_constant, material_losses_constant };

enum { material_shape_scales = 4, material_shape_octaves = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_role : uint32_t {
    material_role_part MEANING("Part of a stage, never run by itself"),
    material_role_substance MEANING("Forms what a surface is made of"),
    material_role_finish MEANING("Shapes, treats or coats a surface as its maker does"),
    material_role_wear MEANING("Changes a surface as use and weather do"),
    material_role_join MEANING("Makes one surface of two"),
    material_role_field MEANING("Gives controls a value to follow")
} material_role;

#define ROLE(role, width) ANNOTATED("role", material_role_##role, width)

#ifdef __METAL_VERSION__
template <typename Stage>
inline constexpr constant bool separate_formation MEANING("Construct the surface by reference in its own call, unless the stage already separates its work") = true;

struct Local_loss;
struct Surface_loss;
struct Surface_state;
#define STAGE \
    static constexpr constant uint surfaces = 1U; \
    auto operator()(const Surface_state held) const->Surface_state;
#define JOIN \
    static constexpr constant uint surfaces = 2U; \
    auto operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const->Surface_state;
#define LOSS(...) \
    static constexpr constant uint surfaces = 1U; \
    auto lost(const Surface_state held) const -> Surface_loss; \
    auto operator()(const Surface_state held, __VA_ARGS__) const->Surface_state;
#define WEAR LOSS(const Dual<2> taken)
#define MARKS LOSS(const Local_loss taken)
#define BREAK LOSS(const Surface_state found, const Local_loss taken)
#else
#define STAGE
#define JOIN
#define WEAR
#define MARKS
#define BREAK
#endif

#ifdef __METAL_VERSION__

#define UNBOUNDED INFINITY
#define NOTHING(...)
#define AROUND_MEMBER(name, lanes, start, weight, type, ...) type name = type start;
#define HELD_MEMBER(name, lanes, start, weight, type, member, ...) type member = type start;

// --- [TYPES] ---------------------------------------------------------------------------

struct Surface_shape {
    float2 slope;
    float2 convexity;
};

struct Differential {
    float value;
    metal::packed_float2 slope;

    Differential(const Dual<2> sample = {})
        : value(sample.value), slope(sample.slope) {}

    auto field() const -> Dual<2> { return {value, float2(slope)}; }
};

struct Filtered {
    float value;
    metal::packed_float2 slope;
    float variance;

    Filtered(const Dual<2> sample = {})
        : value(sample.value), slope(sample.slope), variance(sample.variance) {}

    Filtered(const Differential sample)
        : Filtered(sample.field()) {}

    auto field() const -> Dual<2> { return {value, float2(slope), metal::float2x2(0.0F), variance}; }
};

struct Surface_rind {
    Differential hardness MEANING("Mohs over 10 of it, 0 where the body is one matter"){};
    Differential core MEANING("Mohs over 10 of the body under it"){};
    Differential end MEANING("Depth taken off the surface, over the whole of its history, at which it gives way to that body"){};

    auto stated() const -> bool { return hardness.value > 0.0F; }

    MEANING("Meters of it left once so much was taken") auto left(const Dual<2> taken) const -> Dual<2> { return max(end.field() - taken, 0.0F); }

    MEANING("The same rind of a surface that counts what was taken from another start") auto counted(const Dual<2> further) const -> Surface_rind {
        return {hardness, core, Differential(end.field() + further)};
    }
};

struct Surface_corner {
    struct Offset {
        Differential distance;
        metal::packed_float3 bend;

        Offset(const Dual<2> sample = {})
            : distance(sample), bend(sample.curvature[0][0], sample.curvature[0][1], sample.curvature[1][1]) {}

        auto field() const -> Dual<2> { return {distance.value, float2(distance.slope), metal::float2x2(float2(bend.x, bend.y), float2(bend.y, bend.z))}; }
    };

    Offset across;
    Offset along;
    Offset tangent;
    float draw;
    float limit;
    float radius;
    float visibility;

    auto rounded(const float mean) const -> Surface_corner;
    auto distance() const -> Dual<2>;
};

struct Surface_surroundings {
    float3 sky;
    Differential visibility;
    float narrowed MEANING("What later events left of the span between the shallowest and the deepest place within a texel, 1 where they took as much everywhere") = 1.0F;
    metal::array<Surface_shape, material_shape_scales> shapes;
    float finest MEANING("Radius of the first of those shapes where their slopes were measured on the relief, 0 where they were not");
    float narrowest MEANING("Radius their convexity is held at from the first, each after it 4 times as wide") = 0.0F;
    metal::array<Differential, 2> runoff;
    Dual<2> worn MEANING("Depth later events take below the top of the stage that reads it. A texel is formed apart for its marks and for the face between them, so this is what went at one place");
    Differential level MEANING("Height of the surface a stage lies on with its relief evened out, valid only while a film that flows over it runs"){};
    float spanned MEANING("Meters of relief that height evens out, 0 where nobody asked") = 0.0F;
    uint region;
    float rightward MEANING("1 where right on the raster is the right of someone who looks at the face from outside, -1 on a mirrored chart") = 1.0F;
    MATERIAL_PROPERTIES(NOTHING, AROUND_MEMBER, NOTHING)

    MEANING("Share of the matter of a layer that later events take") auto bared(const float thickness) const -> float { return metal::saturate(safe_div(worn.value, thickness)); }

    MEANING("Share of the area where they go through a layer") auto pierced(const Dual<2> thickness, const float blend = 0.0F) const -> Dual<2> { return shape_coverage(thickness - worn, blend); }

    MEANING("A way right and down for someone who faces the surface upright, along the right and the down of the raster, shorter the flatter it lies") auto along_gravity(const float2 way) const
        -> float2 {
        return float2(facing.y, -facing.x) * (rightward * way.x) + facing.xy * way.y;
    }

    [[gnu::always_inline]] auto settled(const Dual<2> depth, const float3 grains) const -> Surface_surroundings {
        const Dual<2> whole = loose + depth;
        return with<&Surface_surroundings::loose, &Surface_surroundings::matter>(*this, whole, metal::mix(matter, grains, metal::saturate(safe_div(depth.value, whole.value))));
    }

    auto shape(const float reach) const -> Surface_shape {
        const float scale = metal::clamp(metal::log2(safe_div(reach, narrowest)) / float(material_shape_octaves), 0.0F, float(material_shape_scales - 1));
        const uint below = metal::min(uint(scale), uint(material_shape_scales - 2));
        const auto between = [&](const auto part) { return metal::mix(shapes[below].*part, shapes[below + 1U].*part, scale - float(below)); };
        return {between(&Surface_shape::slope), between(&Surface_shape::convexity)};
    }
};

struct Surface_wall {
    Differential distance MEANING("Meters to it across the face, infinite where none is near") = Dual<2>(INFINITY);
    float lean MEANING("Radians from square to the face, above 0 where its foot lies farther off than its mouth") = 0.0F;
    float roughness MEANING("Perceptual roughness of it, 0 for a clean break") = 0.0F;
    float depth MEANING("Meters it reaches below the face, infinite where it goes through the body") = INFINITY;
    float share MEANING("Part of it that stands open and mirrors, 1 for a free face and less where a crack closed again") = 1.0F;
    float from MEANING("Meters below the face it begins at, as a crack in the second ply of a laminate") = 0.0F;

    MEANING("Meters to it, and farther where a view from 45 degrees passes above or below the depths it stands at") auto away() const -> float {
        constexpr float aside = 0.5F;
        constexpr float hiding = 8.0F;
        return share > 0.0F ? distance.value + hiding * metal::max3(aside * from - distance.value, distance.value - aside * metal::min(depth, FLT_MAX), 0.0F) : INFINITY;
    }

    auto nearer(const Surface_wall other) const -> Surface_wall { return other.away() < away() ? other : *this; }

    auto following(const Surface_wall candidate, const Surface_wall first) const -> Surface_wall {
        const bool same = metal::all(float4(candidate.from, candidate.depth, candidate.distance.value, candidate.lean) == float4(first.from, first.depth, first.distance.value, first.lean))
                          && metal::all(float2(candidate.distance.slope) == float2(first.distance.slope));
        const bool apart = candidate.depth <= first.from || candidate.from >= first.depth;
        const bool separate = depth <= first.from || from >= first.depth;
        const bool preferred = apart == separate ? candidate.away() < away() : apart || !metal::isfinite(away());
        return !same && preferred && metal::isfinite(candidate.away()) ? candidate : *this;
    }

    MEANING("The same wall once the face stands that much higher, as under a pane laid in front, or lower below 0. Its plane meets the new face at another place where it leans") auto raised(
        const float rise) const -> Surface_wall {
        const float met = distance.value - rise * metal::tan(lean);
        const float side = met < 0.0F ? -1.0F : 1.0F;
        const auto moved = [&] {
            return with<&Surface_wall::distance, &Surface_wall::lean, &Surface_wall::depth, &Surface_wall::from>(
                *this, Differential(Dual<2>(side * met, side * float2(distance.slope))), side * lean, depth + rise, metal::max(from + rise, 0.0F));
        };
        return depth + rise > 0.0F ? moved() : Surface_wall{};
    }
};

struct Surface_piece {
    uint key MEANING("0 where nothing parts it") = 0U;
    float depth MEANING("Meters the walls around it reach below the face") = 0.0F;
    metal::packed_float2 middle MEANING("Steps of the raster to its middle, right and down"){0.0F, 0.0F};
    metal::packed_float3 spread MEANING("Variance of its breadth in square steps, right, down and between the two, 0 where its shape is not known"){0.0F, 0.0F, 0.0F};
    Surface_wall wall MEANING("Nearest wall around it"){};

    auto shaped() const -> bool { return spread[0] * spread[1] > 0.0F; }

    auto parted(const Surface_piece piece, const float reach) const -> Surface_piece {
        const Surface_piece shape = piece.shaped() ? piece : *this;
        return {key ^ shading_mixed_word(piece.key), reach, shape.middle, shape.spread, wall.nearer(with<&Surface_wall::depth>(piece.wall, piece.depth > 0.0F ? piece.depth : INFINITY))};
    }

    auto raised(const float rise) const -> Surface_piece {
        return metal::min(depth, depth + rise) > 0.0F ? with<&Surface_piece::depth, &Surface_piece::wall>(*this, depth + rise, wall.raised(rise)) : Surface_piece{};
    }
};

struct Surface_pieces {
    Surface_piece through MEANING("Between the cracks and cuts that part the whole body"){};
    Surface_piece within MEANING("Between those that end inside the body"){};
    Surface_wall crack MEANING("Middle of the nearest crack that stands open"){};
    Surface_wall next MEANING("Second open wall, including a break in a different ply"){};

    auto finest() const -> Surface_piece { return within.key != 0U ? within : through; }

    auto met(const float reach) const -> Surface_piece {
        const bool stopped = within.key != 0U && reach > 0.0F && 2.0F * within.depth >= reach;
        const Surface_piece shape = stopped && within.shaped() ? within : through;
        return stopped ? Surface_piece{through.key ^ within.key, within.depth, shape.middle, shape.spread, through.wall.nearer(within.wall)} : through;
    }

    [[gnu::always_inline]] auto parted(const Surface_piece piece) const -> Surface_pieces {
        const float reach = within.key != 0U ? metal::min(within.depth, piece.depth) : piece.depth;
        return piece.depth > 0.0F ? with<&Surface_pieces::within>(*this, within.parted(piece, reach)) : with<&Surface_pieces::through>(*this, through.parted(piece, INFINITY));
    }

    [[gnu::always_inline]] auto parted(const uint name, const float depth) const -> Surface_pieces { return parted(Surface_piece{name, depth}); }

    [[gnu::always_inline]] auto cracked(const Surface_wall another) const -> Surface_pieces {
        const Surface_wall first = crack.nearer(next).nearer(another);
        const Surface_wall second = Surface_wall{}.following(crack, first).following(next, first).following(another, first);
        return with<&Surface_pieces::crack, &Surface_pieces::next>(*this, first, second);
    }

    auto wall() const -> Surface_wall { return through.wall.nearer(within.wall).nearer(crack).nearer(next); }

    auto other_wall(const Surface_wall first) const -> Surface_wall {
        return Surface_wall{}.following(through.wall, first).following(within.wall, first).following(crack, first).following(next, first);
    }

    MEANING("The same pieces once the face stands that much higher, or lower below 0") [[gnu::always_inline]] auto raised(const float rise) const -> Surface_pieces {
        return {with<&Surface_piece::wall>(through, through.wall.raised(rise)), within.raised(rise), crack.raised(rise), next.raised(rise)};
    }
};

struct Surface_fold {
    Differential away MEANING("Meters to the nearest fold or crushed ridge across the face, below 0 to its left, infinite where none is near") = Dual<2>(INFINITY);
    float tilt MEANING("Radians each side leans from level beside it, above 0 for a ridge and below 0 for a valley") = 0.0F;
    float reach MEANING("Meters over which the sheet turns back to level") = 0.0F;

    auto stated() const -> bool { return metal::isfinite(away.value); }

    MEANING("Meters what stands so high over the sheet leans out from a ridge, or in over a valley where below 0") auto leaned(const float height) const -> Dual<2> {
        constexpr float steepest = 1.2F;
        return reach > 0.0F && stated() ? exp(squared(away.field() * (1.0F / reach)) * -0.5F) * (height * metal::tan(metal::clamp(tilt, -steepest, steepest))) : Dual<2>();
    }

    auto nearer(const Surface_fold other) const -> Surface_fold { return metal::abs(other.away.value) < metal::abs(away.value) ? other : *this; }
};

struct Surface_object {
    uint object;
    uint instance;
    uint face;
};

struct Unit_identity {
    uint element MEANING("The piece itself. Every draw of clay, firing, tone and damage starts from it") = 0U;
    uint place MEANING("Its address in the layout, which a replacement inherits") = 0U;
    uint kind MEANING("Name of its kind, as stretcher, header, glazed or plug") = 0U;
    uint lot MEANING("Name of its lot, which reordering a list leaves alone") = 0U;
    float standing MEANING("Place within its batch from 0 to 1, as bottom to top of a kiln, in its middle where no layout says") = 0.5F;
};

struct Surface_unit {
    Unit_identity own{};
    Unit_identity neighbor MEANING("Unit across the nearest joint, element 0 where none is in reach"){};
    Surface_location within MEANING("Sample in the unit's own frame: x along its length, y up across its height, z out of its laid face, from the middle of that face"){};
    metal::packed_float3 half_extent
        MEANING("Finished half length, height and depth, with joint, setback and growth taken off. The depth is infinite until the layout knows it"){INFINITY, INFINITY, INFINITY};
    metal::packed_float3 center MEANING("Middle of the whole unit in wall coordinates, y up, the same in every repeat of a tile"){0.0F, 0.0F, 0.0F};
    metal::packed_float3 along MEANING("Direction of its length in wall coordinates"){1.0F, 0.0F, 0.0F};
    metal::packed_float3 neighbor_center MEANING("Middle of the neighbor in wall coordinates"){0.0F, 0.0F, 0.0F};
    metal::packed_float3 neighbor_half_extent MEANING("Finished half length, height and depth of the neighbor"){0.0F, 0.0F, 0.0F};
    metal::packed_float3 neighbor_along MEANING("Direction of the neighbor's length in wall coordinates"){0.0F, 0.0F, 0.0F};
    metal::packed_int3 address MEANING("Place along its course, course, and layer into the wall"){0, 0, 0};
    metal::packed_float2 course MEANING("Step on the wall, y up, from its course to the one counted next, the joint included. It ignores the tilt and the turns of the piece"){0.0F, 0.0F};
    Differential set_out MEANING("Meters past the nearest line its place was set out between, halfway through each joint as drawn and before any course or piece strayed, below 0 inside, infinite "
                                 "where its sides are not square to its courses") = Dual<2>(INFINITY);
    float projection MEANING("Meters its kind or figure stands proud of the wall line, before tolerance, tilt and bow") = 0.0F;
    float layers MEANING("Units lying over each other here, 1 where none laps") = 1.0F;
    float mirrored MEANING("-1 where a mirror of the pattern turned the unit over, 1 elsewhere") = 1.0F;
    uint sawn MEANING("1 where the nearest side was cut after the unit was made, 0 where it was molded") = 0U;
    uint face MEANING("Side of the unit in view, as it was made and whichever way it lies: 0 its long face, 1 an end, 2 a bed") = 0U;
    uint joint MEANING("Division that parts it from the unit beside, so a bed, a perpend, a ring and a panel edge can be pointed apart") = 0U;
    metal::packed_uint4 joints MEANING("Divisions that part it from the units along its length and from those at its ends, then the same of its neighbor, 0 where none is named"){0U, 0U, 0U, 0U};
    metal::packed_float4 adhesion MEANING("Strength of the mortar along the unit and at its ends, then the same of its neighbor, over that of the units. A crack goes round a unit the weaker it is, "
                                          "and cuts straight through from 1"){1.0F, 1.0F, 1.0F, 1.0F};
    Differential broken MEANING("Share of the texel broken or cut open. Where sawn is 1 too, a saw left it flat"){};
    Differential break_depth MEANING("Meters from there to the nearest side the unit was made with"){};
    Dual<2> opening MEANING("Distance to the nearest opening through the layout, below 0 inside it") = INFINITY;

    auto piece(Dual<2> edge) const -> Surface_piece;

    MEANING("Strength of the mortar in the nearest joint") auto mortar() const -> float { return joint == joints[1] && joint != joints[0] ? adhesion[1] : adhesion[0]; }

    MEANING("Whether a crack goes round it, so whoever pointed it has parted it from the units beside it") auto parts() const -> bool { return metal::min(adhesion[0], adhesion[1]) < 1.0F; }
};

struct Surface_sheet {
    float4 face = 0.0F;
    float4 back = 0.0F;
    float2 height = 0.0F;
    float2 roughness = 0.0F;
    float cover = 0.0F;
    float ior = 1.0F;

    auto mixed(const Surface_sheet& other, const float share) const -> Surface_sheet {
        const Mixture visible = Mixture::of(share, {cover, other.cover});
        return {
            visible.mean(face, other.face),
            visible.mean(back, other.back),
            visible.mean(height, other.height),
            visible.mean(roughness, other.roughness),
            metal::mix(cover, other.cover, share),
            visible.mean(ior, other.ior)
        };
    }
};

struct Surface_state {
    shading_surface_properties surface;
    Surface_surroundings surroundings;
    Surface_location site;
    Surface_location stock;
    Pattern_period period MEANING("Repeat of the wall, which no layout changes. A pattern closes on what of it its own place lies on, by on(at)");
    Dual<2> bed MEANING("Height of the ground under the last layer, the lowest where none lies") = -INFINITY;
    Differential ice
        MEANING("Share of the matter lying loose on that ground that is ice, as it lay before feet pressed it, 0 for dust, sand and bare ground, and below 0 where a later thaw left none of it"){};
    Differential overburden MEANING("Meters laid over ice, or over or into loose matter, since it came to lie, as grit on a frozen puddle and leaves on snow or between two falls of it"){};
    MATERIAL_PROPERTIES(HELD_MEMBER, NOTHING, NOTHING)
    float4 spread MEANING("Variance over the texel of oxide, deposit, wear and heat, where a mixture averaged them") = 0.0F;
    float gap_depth MEANING("Meters the joint lies below the faces, above 0 where it waits to be cut and below 0 once it was");
    Filtered cells MEANING("Share of the body hollow in cells too fine for a filler, a scratch or the eye, which pores counts too"){};
    Dual<2> pore_light MEANING("Meters light fills of its open pores from inside the body, where it wanders farther than their walls stand apart, its hidden part what that takes off the relief. It "
                               "shows in no stage, only in the relief a texel gives") = 0.0F;
    float moisture_ior MEANING("Refractive index of that liquid") = 1.333F;
    float lying MEANING("Share of a texel the layer over its bed lies on, below 1 where a thaw bared the rest") = 1.0F;
    graphics::shading::Soaked_face soaked MEANING("What the face shows once that liquid fills its pores"){};
    float local_visibility = 1.0F;
    uint formed_by = 0U;
    graphics::shading::Flakes flakes MEANING("Facets of the face that flash on their own, fine and coarse"){};
    uint element;
    uint part;
    uint constituent;
    float color_ior MEANING("Refractive index of the face its color was worked out through, as that of a film of paint, 1 where the color is that of the body itself") = 1.0F;
    Band_spectrum conductor MEANING("Reflectance of the metal in 8 bands, 0 where only its color is known"){};
    Differential strain{};
    Surface_fold fold MEANING("Nearest fold of the sheet, which pile, hairs and broken threads part along"){};
    Surface_corner corner{};
    float body_hardness MEANING("Mohs over 10, mean over the face the grain in view lies in, 0 where it is all one matter") = 0.0F;
    uint lot MEANING("Name of the lot the piece came from") = 0U;
    Surface_rind rind MEANING("Matter of another hardness that lies over the body, as charcoal over sound wood"){};
    Surface_pieces pieces{};
    float cavity MEANING("Width of the gas between clear panes") = 0.0F;
    float front_glass MEANING("Thickness of the pane before the gas") = 0.0F;
    metal::packed_float2 drop_slope MEANING("Slope of liquid on the face behind the gas"){0.0F, 0.0F};
    float drop_index MEANING("Refractive index of that liquid") = 1.0F;
    Surface_unit unit{};
    Surface_object object{};
    Surface_sheet sheet{};

    template <auto... Member, typename... Values>
    [[gnu::always_inline]] auto with(const Values... values) const -> Surface_state {
        return ::with<Member...>(*this, values...);
    }

    [[gnu::always_inline]] auto supporting(const shading_surface_properties& face, const shading_surface_properties& back, const float underside, const float thickness, const float cover) const
        -> Surface_state {
        const auto color = [](const shading_surface_properties& side) { return float4(metal::mix(side.base.rgb, side.conductor.rgb, side.conductor.a), side.conductor.a); };
        const Surface_sheet raised{color(face), color(back), float2(underside + thickness, underside), float2(face.roughness, back.roughness), 1.0F, face.ior};
        return with<&Surface_state::sheet>(sheet.mixed(raised, metal::saturate(cover) * float(thickness > 0.0F)));
    }

    auto shape(float reach) const -> Surface_shape;

    MEANING("The level way to the right, up, and the level way ahead, along the right, the down and the out of the raster. Right is that of someone who faces a drawn wall upright, that of the "
            "picture "
            "on a drawn floor, and the x of an object, alike from every chart of it") auto
    upright() const -> metal::float3x3 {
        const float side = surroundings.rightward;
        const float3 down = surroundings.facing;
        const float3 up = down * float3(-1.0F, -1.0F, 1.0F);
        const bool stands = metal::length_squared(down.xy) > 0.5F;
        const auto held = [&] {
            const metal::float3x3 axes = surface_axes(site);
            const float3 x = float3(1.0F, 0.0F, 0.0F) * axes;
            return metal::abs(metal::dot(x, up)) < 0.9F ? x : float3(0.0F, 0.0F, 1.0F) * axes;
        };
        const float3 along = side * site.outward < 0.0F ? held() : stands ? float3(down.y, -down.x, 0.0F) : float3(1.0F, 0.0F, 0.0F);
        const float3 right = safe_normalize(along - up * metal::dot(along, up));
        return {right, up, metal::cross(up, right) * side};
    }

    MEANING("A way that leans from up, and heads from the right round by ahead, clockwise as seen from above") auto toward(const float lean, const float heading) const -> float3 {
        const float2 tilted = bearing(lean);
        const float2 turned = bearing(heading);
        return upright() * float3(tilted.y * turned.x, tilted.x, tilted.y * turned.y);
    }

    auto spreading() const -> float4 { return {oxide, deposit, wear, heat}; }

    static auto spread_lanes(const uint property) -> bool4 { return uint4(material_property_oxide, material_property_deposit, material_property_wear, material_property_heat) == property; }

    auto sky_visibility() const -> Dual<2> { return surroundings.visibility.field() * local_visibility; }

    auto gravity() const -> float3 { return surface_axes(site) * (surroundings.facing * float3(1.0F, 1.0F, -1.0F)); }

    MEANING("Share of the face its open pores take, past the cells too fine for a filler. What a texel hides of that share stands in the depth of those pores") auto opened() const -> Dual<2> {
        const Dual<2> fine = cells.field();
        return cells.value > 0.0F ? saturate((pores - fine) / max(1.0F - fine, FLT_EPSILON)).without_unresolved_variance() : pores;
    }

    auto metal_bands() const -> Band_spectrum { return conductor.total() > 0.0F ? conductor : Band_spectrum::reflecting(surface.conductor.rgb); }

    auto bands() const -> Band_spectrum {
        const float conducted = surface.conductor.a * surface.conductor_weight;
        const Band_spectrum body = Band_spectrum::reflecting(surface.base.rgb, surface.metamerism) * ((1.0F - surface.conductor.a) * surface.base.a);
        return conducted > 0.0F ? body + metal_bands() * conducted : body;
    }

    MEANING("Share of its face a film laid on it takes away: all of one its color was worked out through, and of any other body as much as its pores leave closed") auto closed_face() const -> float {
        return (color_ior > 1.0F ? 1.0F : 1.0F - graphics::shading::drinking_share(pores.value)) * (1.0F - surface.conductor.a) * (1.0F - surface.transmission.a);
    }

    MEANING("Light its matter sends into a film of that index laid on it, for a color it shows bare, where the film melts into that share of its face") auto entered(
        const Band_spectrum shown, const float film, const float fused = 0.0F) const -> Band_spectrum {
        const float closed = (1.0F - fused) * closed_face();
        const auto within = [&](const float4 band) { return saunderson_internal(band, color_ior > 1.0F ? color_ior : film); };
        return closed > 0.0F ? mix(shown, shown.mapped(within), closed) : shown;
    }

    MEANING("Index of the face a texel counts where it shows this color and another over that share. A body beside a film counts by as much of its face as its pores leave closed") auto
    color_ior_beside(const float other, const float open, const float share) const -> float {
        const float most = metal::max(color_ior, other);
        const auto counted = [&](const float index, const float hollow) { return index > 1.0F ? index : metal::mix(most, 1.0F, graphics::shading::drinking_share(hollow)); };
        return share <= 0.0F ? color_ior : share >= 1.0F || most <= 1.0F ? other : metal::mix(counted(color_ior, pores.value), counted(other, open), share);
    }

    MEANING("What this surface shows soaked under a porous film, by the light the ground sends into it dry. Pores of the film and of the surface leave that share of the face open") auto soaked_under(
        const Band_spectrum ground, const Pigment film, const float index, const float porosity, const float face_index, const float open) const -> graphics::shading::Soaked_face {
        const auto strength = [](const float3 color) { return metal::dot(color, float3(1.0F / 3.0F)); };
        const auto left = [&](const float matter, const float filled) { return graphics::shading::imbibed_scattering(matter, filled, moisture_ior); };
        const auto cleared = [](const Pigment body, const float scattered) { return Pigment{body.absorption, body.scattering * scattered}; };
        const Pigment wet = cleared(film, left(index, graphics::shading::drinking_share(porosity)));
        const auto body = [&]() -> graphics::shading::Soaked_face {
            const auto wetted = [&](const Band_spectrum dry, const float matter, const float hollow) {
                return cleared(Pigment::from(dry), left(matter, graphics::shading::drinking_share(hollow))).opaque().color();
            };
            const bool across = surface.transmission.a > 0.0F;
            const auto passed = [&](const Pigment layer) __attribute__((always_inline)) {
                const float straight = metal::exp((across ? -1.0F : -2.0F) * layer.scattering.longer.x);
                return across ? metal::mix(strength(graphics::shading::layer_light(layer).transmitted), 1.0F, straight) : straight;
            };
            const Band_spectrum beneath = Band_spectrum::reflecting(metal::saturate(wetted(ground, surface.ior, pores.value) * soaked.tint));
            const float shown = passed(wet);
            const Band_spectrum crossed = wet.absorption.mapped([](const float4 depth) { return metal::exp(-2.0F * depth); });
            return {
                safe_div(wet.over(beneath).color(), wetted(film.over(ground), face_index, open), float3(1.0F)),
                soaked.view * shown + metal::max(surface.conductor.a, surface.transmission.a) * metal::max(shown - passed(film), 0.0F),
                soaked.view > 0.0F ? soaked.roughness : surface.roughness,
                half3(float3(soaked.bend) * shown),
                soaked.view > 0.0F           ? soaked.mirror * metal::max(crossed.color(), 0x1p-20F)
                : surface.conductor.a > 0.0F ? metal::max((metal_bands() * crossed).color(), 0x1p-20F)
                                             : float3(0.0F)
            };
        };
        const auto wall = [&]() -> graphics::shading::Soaked_face {
            const auto wetted = [&](const graphics::shading::Sheet dry, const float matter, const float hollow) __attribute__((always_inline)) {
                return graphics::shading::layer_light(cleared(graphics::shading::layer_of(dry, surface.metamerism), left(matter, float(hollow > 0.0F))));
            };
            const graphics::shading::Sheet bare = graphics::shading::sheet_light(surface.base, surface.subsurface, surface.thin_wall, surface.subsurface_radius.a);
            const graphics::shading::Sheet under = wetted(bare, surface.ior, pores.value);
            const graphics::shading::Sheet seen =
                laid_over(graphics::shading::layer_light(wet), graphics::shading::Sheet{under.reflected * soaked.tint, metal::max(under.transmitted + soaked.view, 0.0F)});
            const graphics::shading::Sheet alike = wetted(laid_over(graphics::shading::layer_light(film), bare), face_index, open);
            return {safe_div(seen.reflected, alike.reflected, float3(1.0F)), strength(seen.transmitted - alike.transmitted), surface.roughness};
        };
        return surface.thin_wall > 0.0F ? wall() : body();
    }

    struct Pore_water {
        float open;
        float moisture;
        float index;
        float cells = 0.0F;

        auto filled(const float amount) const -> float { return graphics::shading::filled_pores(amount, metal::saturate(safe_div(cells, open))); }
    };

    auto water() const -> Pore_water { return {pores.value, moisture.value, moisture_ior, cells.value}; }

    MEANING("Mean of what each face shows at its own moisture, over what the mixture shows wetted as one body. Dry faces carry both the damp and the saturated mean") auto soaked_beside(
        const shading_surface_properties& other, const graphics::shading::Soaked_face wet, const Pore_water across, const float share, const Surface_state& together) const
        -> graphics::shading::Soaked_face {
        const auto matte = [](const auto& at) { return (1.0F - at.conductor.a) * (1.0F - at.transmission.a) * at.base.a * at.opacity; };
        const Mixture sides = Mixture::of(share, {matte(surface), matte(other)});
        const bool dry = together.moisture.value <= 0x1p-10F;
        const auto amounts = [&](const Pore_water liquid) { return dry ? 1.0F : liquid.filled(liquid.moisture); };
        const float filled = amounts(together.water());
        const auto drunk = [](const shading_surface_properties& face, const Pore_water liquid, const float amount) __attribute__((noinline)) {
            const float clearing = graphics::shading::drinking_share(liquid.open) * (1.0F - face.thin_wall) * amount;
            const float3 scattered(graphics::shading::imbibed_scattering(face.ior, clearing, liquid.index));
            return kubelka_munk_reflectance(kubelka_munk_ratio(face.base.rgb), scattered);
        };
        const auto ratio = [&](const float own, const float beside, const float alike) __attribute__((noinline)) {
            const float3 first = drunk(surface, water(), own) * soaked.at(own);
            const float3 second = drunk(other, across, beside) * wet.at(beside);
            return safe_div(sides.mean(first, second), drunk(together.surface, together.water(), alike), float3(1.0F));
        };
        const float2 shares(amounts(water()), amounts(across));
        const float3 tint = metal::max(1.0F + (ratio(shares.x, shares.y, filled) - 1.0F) / filled, 0.0F);
        const auto damp = [&] {
            const float middle = together.water().filled(0.5F);
            const float3 seen = ratio(water().filled(0.5F), across.filled(0.5F), middle);
            return half3((seen - metal::mix(float3(1.0F), tint, middle)) / (middle * (1.0F - middle)));
        };
        const float2 view = Mixture::of(share, {surface.opacity, other.opacity}).weights * float2(soaked.view, wet.view) * shares / filled;
        const auto shown = metal::abs(view.y) > metal::abs(view.x) ? wet : soaked;
        return {tint, view.x + view.y, shown.roughness, dry && together.pores.value > 0.0F ? damp() : half3(0.0H), shown.mirror};
    }

    auto dominated_by(const shading_surface_properties& other, const float share) const -> bool { return other.opacity * share > surface.opacity * (1.0F - share); }

    MEANING("Another matter in view over that share, open to liquids by its own pores, whose color was worked out through a face of that index. One that is this matter changed passes both on")
    [[gnu::always_inline]] auto
    replaced(const shading_surface_properties other, const Dual<2> share, const uint kind, const Dual<2> open = 0.0F, const float index = 1.0F, const graphics::shading::Soaked_face wet = {}) const
        -> Surface_state {
        return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
            const Dual<2> left = mix(pores, open, share);
            const float kept = safe_div(metal::min(left.value, pores.value), pores.value, 1.0F);
            const bool covered = dominated_by(other, share.value);
            const auto together =
                with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::rind, &Surface_state::color_ior, &Surface_state::pores, &Surface_state::cells, &Surface_state::pore_light>(
                    phase_mixed(surface, other, share.value),
                    covered ? kind : constituent,
                    covered ? Surface_rind{} : rind,
                    color_ior_beside(index, open.value, share.value),
                    left,
                    cells.field() * kept,
                    pore_light * (1.0F - share));
            const Pore_water across{open.value, moisture.value, moisture_ior, cells.value * safe_div(metal::min(open.value, pores.value), pores.value)};
            return together.with<&Surface_state::soaked>(soaked_beside(other, wet, across, share.value, together));
        });
    }

    [[gnu::always_inline]] auto raised(const Dual<2> rise) const -> Surface_state { return with<&Surface_state::height, &Surface_state::coat>(height + rise, coat + rise); }

    MEANING("Dry grains lying loose on it, which hide a share of it and leave a share of their own layer open") [[gnu::always_inline]] auto strewn(
        const Dual<2> depth, const shading_surface_properties grains, const Dual<2> hidden = 0.0F, const Dual<2> open = 0.0F) const -> Surface_state {
        return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
            const graphics::shading::Sheet light = graphics::shading::grain_light(grains.base.rgb, graphics::shading::grains_behind(hidden.value));
            return replaced(graphics::shading::lying_on(surface, grains, light), hidden, constituent, open)
                .with<&Surface_state::surroundings, &Surface_state::coat, &Surface_state::deposit>(
                    surroundings.settled(depth.without_unresolved_variance(), grains.base.rgb), coat + depth, deposit + (1.0F - deposit) * hidden.value);
        });
    }
};

struct Surface_loss {
    Dual<2> depth MEANING("Meters of matter gone below the face the event met, as the mean over a texel");
    float coverage MEANING("Share of the texel the event touched, 1 where it works the whole face, however deep it goes from place to place");
    Surface_location site MEANING("Place on the finished wall the matter now in view was formed at, where the event moved it");
    float narrowed MEANING("Span from the shallowest place left within a texel to the deepest, over the one the event met, 1 where it took as much everywhere");

    [[gnu::always_inline]] Surface_loss(const Dual<2> gone, const float share = 1.0F, const Surface_location place = {}, const float left = 1.0F)
        : depth(gone), coverage(share), site(place), narrowed(left) {}
};

MEANING("What an event took, and how much its marks cover of what is being formed, as a texel is formed by itself for the face between marks and for the marks") struct Local_loss {
    Dual<2> depth MEANING("Meters taken in the mean over the texel, by which every height goes on");
    float coverage MEANING("Share of the texel its marks cover, 1 where it works the whole face") = 1.0F;
    float local_coverage MEANING("Share they cover of what is being formed, 0 for the face between them") = 1.0F;

    operator Dual<2>() const { return depth; }

    auto whole_texel() const -> bool { return local_coverage == coverage; }

    MEANING("How much more or less of what lies on its marks alone is here than in the whole texel") auto on() const -> float { return local_coverage / coverage; }

    MEANING("The same for what keeps off its marks") auto off() const -> float { return safe_div(1.0F - local_coverage, 1.0F - coverage, 1.0F); }

    MEANING("Share here of a finish that covers so much of the texel, its marks first and past them the face between") auto over(const float area) const -> float {
        return whole_texel() ? area : area <= coverage ? area / coverage * local_coverage : local_coverage + (area - coverage) * off();
    }

    auto over(const Dual<2> area) const -> Dual<2> { return whole_texel() ? area : area.mapped(over(area.value), area.value <= coverage ? on() : off()); }

    MEANING("Meters taken in the mean over what is being formed") auto here() const -> Dual<2> {
        const auto parted = [&]() -> Dual<2> {
            const Dual<2> mean = depth * on();
            const float power = on() * (depth.variance + depth.value * depth.value);
            return with<&Dual<2>::variance, &Dual<2>::slope_covariance>(mean, metal::fdim(power, mean.value * mean.value), depth.slope_covariance * on());
        };
        return whole_texel() ? depth : parted();
    }
};

template <typename Recipe, auto... Stage>
struct Formed {
    Recipe recipe;

    [[gnu::always_inline]] auto operator()(const Surface_state held) const -> Surface_state { return (held >> ... >> (recipe.*Stage)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("An area either covered or bare at any one point, retaining its variation across the pixel") static inline auto binary_coverage(const Dual<2> area) -> Dual<2> {
    return with<&Dual<2>::variance>(area, area.value * (1.0F - area.value));
}

static inline auto reciprocal_steps(const Surface_location at) -> metal::float2x3 {
    const float3 area = metal::cross(at.dx, at.dy);
    const float inverse = safe_div(1.0F, metal::length_squared(area));
    return {metal::cross(at.dy, area) * inverse, metal::cross(area, at.dx) * inverse};
}

inline auto Surface_unit::piece(const Dual<2> edge) const -> Surface_piece {
    const auto shaped = [&] {
        const auto reciprocal = reciprocal_steps(within);
        const metal::float2x2 sides(reciprocal[0].xy * float3(half_extent).xy, reciprocal[1].xy * float3(half_extent).xy);
        const auto spread = metal::transpose(sides) * sides * (1.0F / 3.0F);
        return Surface_piece{
            .key = own.element, .middle = metal::packed_float2(-within.point * reciprocal), .spread = metal::packed_float3(float3(spread[0].x, spread[1].y, spread[0].y)), .wall = {max(-edge, 0.0F)}
        };
    };
    return present(float3(half_extent).xy) ? shaped() : Surface_piece{.key = own.element};
}

static inline auto metric_relief(const Surface_location& at, const Dual<2> relief) -> Dual<2> {
    const metal::float3x3 axes = surface_axes(at);
    const float across = safe_div(1.0F, metal::length(at.dx));
    const float down = safe_div(1.0F, metal::dot(at.dy, axes[1]));
    return relief.pulled_back(metal::float2x2(float2(across, 0.0F), float2(-across * down * metal::dot(at.dy, axes[0]), down)));
}

inline auto Surface_state::shape(const float reach) const -> Surface_shape {
    const Surface_shape held = surroundings.shape(reach);
    return {surroundings.finest > 0.0F ? held.slope : metric_relief(site, height).slope, held.convexity};
}

template <typename Stage>
[[gnu::always_inline]] static inline auto operator>>(const Surface_state held, const Stage stage) -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state { return stage(held); });
}

[[gnu::always_inline]] static inline auto unformed(const Surface_location at,
    const Surface_surroundings surroundings = {.sky = float3(material_texel_unformed().sky), .visibility = Dual<2>(material_texel_unformed().visibility)},
    const Pattern_period period = {}) -> Surface_state {
    return {.surface = dielectric_surface(), .surroundings = surroundings, .site = at, .stock = at, .period = period, .unit = {.within = at * float3(1.0F, -1.0F, 1.0F)}};
}

// --- [PIECES]

MEANING("Share of the outline of its piece a texel still shows, none of one smaller than it") static inline auto outline_seen(const Surface_state& held) -> float {
    const float2 extent = float3(held.unit.half_extent).xy;
    return present(extent) ? frequency_clamp(0.5F * held.site.footprint() / metal::min(extent.x, extent.y)) : 1.0F;
}

MEANING("How near a place that far inside a piece lies to its border: 1 there and 1/e at the reach. A layout answers a way in that grows with the texel once the piece is smaller than one, so this "
        "turns into the mean over the piece, and over the joint around it where that is asked for") static inline auto
bordering(const Surface_state& held, const Dual<2> inward, const float reach, const float joint = 0.0F) -> Dual<2> {
    const float closeness = safe_div(1.0F, reach);
    const float near = reach > 0.0F ? metal::exp(-inward.value * closeness) : 0.0F;
    const auto over_the_piece = [&] {
        const float2 extent = float3(held.unit.half_extent).xy;
        const float narrow = metal::min(extent.x, extent.y);
        const float part = reach / narrow;
        const float slender = narrow / metal::max(extent.x, extent.y);
        const float gone = -expm1(-1.0F / part);
        const float2 around = extent + 0.5F * joint;
        const float mean = part * (gone * (1.0F + slender) - 2.0F * slender * (part * gone - 1.0F + gone));
        return 1.0F - extent.x * extent.y / (around.x * around.y) * (1.0F - mean);
    };
    const float seen = reach > 0.0F ? outline_seen(held) : 1.0F;
    const Dual<2> resolved = inward.mapped(near, -near * closeness, near * closeness * closeness);
    return seen < 1.0F ? mix(Dual<2>(over_the_piece()), resolved, seen) : resolved;
}

// --- [TEXELS]

template <typename T>
static inline auto number_of(const T held) {
    return held.value;
}

template <int N>
static inline auto number_of(const metal::vec<float, N> held) -> metal::vec<float, N> {
    return held;
}

static inline auto number_of(const float held) -> float {
#pragma METAL fp math_mode(safe)
    return held > FLT_MAX ? FLT_MAX : held;
}

MEANING("What remains of the slope variance in each principal direction after filling the relief") static inline auto remaining_slopes(const metal::float2x2 difference) -> metal::float2x2 {
    const float mean = 0.5F * (difference[0].x + difference[1].y);
    const float2 split = 0.5F * float2(difference[0].x - difference[1].y, difference[0].y + difference[1].x);
    const float radius = metal::length(split);
    const auto greater = [&] {
        const float2 axis = split / radius;
        return metal::float2x2(1.0F + axis.x, axis.y, axis.y, 1.0F - axis.x) * (0.5F * (mean + radius));
    };
    return mean >= radius ? difference : mean <= -radius ? metal::float2x2(0.0F) : greater();
}

MEANING("Relief once its openings rise by that much, removing the hidden variation of the rise from the height and the slopes independently") static inline auto filled_up(
    const Dual<2> relief, const Dual<2> rise, const float times) -> Dual<2> {
    return {
        relief.value + rise.value,
        relief.slope + rise.slope,
        relief.curvature + rise.curvature,
        metal::fdim(relief.variance, rise.variance * times),
        remaining_slopes(relief.slope_covariance - rise.slope_covariance * times)
    };
}

#define HELD_TEXEL(name, lanes, start, weight, type, member, ...) .name = number_of(held.member),
#define AROUND_TEXEL(name, ...) .name = number_of(around.name),
#define SEEN_TEXEL(name, lanes, start, weight, source, ...) .name = number_of(source),

[[gnu::always_inline]] static inline auto texel_of(const Surface_state held, const float coverage) -> material_texel {
    return by_reference([&]() __attribute__((always_inline)) -> material_texel {
        const auto& around = held.surroundings;
        const Dual<2> lit = held.pore_light;
        const auto shown = [&](const Dual<2> relief, const float faced) -> Dual<2> {
            return filled_up(relief, {lit.value * (1.0F - held.surface.coat.a), lit.slope * faced, lit.curvature * faced, lit.variance, lit.slope_covariance}, faced);
        };
        const Dual<2> body = shown(held.height, 1.0F);
        const Dual<2> outermost = shown(held.coat, 1.0F - held.surface.coat.a);
        const auto coat = metric_relief(held.site, outermost);
        const auto directional = [](const metal::float2x2 covariance) { return float2(covariance[0].x - covariance[1].y, covariance[0].y + covariance[1].x); };
        const auto surface =
            held.pores.value * held.moisture.value > 0.0F
                ? graphics::shading::wetted(held.surface, held.pores.value, held.moisture.value, held.moisture_ior, held.soaked, metal::saturate(safe_div(held.cells.value, held.pores.value)))
                : held.surface;
        const auto base = around.loose.value > 0.0F && surface.coat.a <= 0.0F ? coat : metric_relief(held.site, body);
        const bool visible = coverage * surface.opacity > 0.0F;
        const auto named = [&](const uint key) { return visible ? float(key) : 0.0F; };
        const auto halves = [&](const uint key) { return float2(named(key & 0xFFFFU), named(key >> 16U)); };
        const float3 spread(surface.subsurface_radius.rgb);
        const float reach = surface.subsurface.a > 0.0F ? metal::max3(spread.x, spread.y, spread.z) : 0.0F;
        const Surface_piece piece = held.pieces.finest();
        const auto& flakes = held.flakes;
        const Surface_wall wall = held.pieces.wall();
        const bool walled = metal::isfinite(wall.distance.value);
        const float2 way = walled ? metric_relief(held.site, wall.distance.field()).slope * -wall.distance.value : float2(FLT_MAX);
        const Surface_wall second = held.pieces.other_wall(wall);
        const bool paired = metal::isfinite(second.distance.value);
        const float2 other = paired ? metric_relief(held.site, second.distance.field()).slope * -second.distance.value : float2(0.0F);
        const material_texel texel = {.surface = surface, MATERIAL_PROPERTIES(HELD_TEXEL, AROUND_TEXEL, SEEN_TEXEL)};
        return with<&material_texel::height, &material_texel::coat_height>(texel, body.value, outermost.value);
    });
}

#endif
