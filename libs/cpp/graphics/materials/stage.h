#pragma once

#include "graphics/shading/parameter.h" // IWYU pragma: export
#include "graphics/shading/primitives.h"
#include "slots.h" // IWYU pragma: export
#ifdef __METAL_VERSION__
#include "graphics/imaging/relief/domain.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/flakes.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"
#include "texel.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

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
struct Surface_state;
#define STAGE \
    static constexpr constant uint surfaces = 1U; \
    auto operator()(const Surface_state held) const->Surface_state;
#define JOIN \
    static constexpr constant uint surfaces = 2U; \
    auto operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const->Surface_state;
#define WEAR \
    static constexpr constant uint surfaces = 1U; \
    auto lost(const Surface_state held) const -> Dual<2>; \
    auto operator()(const Surface_state held, const Dual<2> taken) const->Surface_state;
#define BREAK \
    static constexpr constant uint surfaces = 1U; \
    auto lost(const Surface_state held) const -> Surface_loss; \
    auto operator()(const Surface_state held, const Surface_state found) const->Surface_state;
#else
#define STAGE
#define JOIN
#define WEAR
#define BREAK
#endif

#ifdef __METAL_VERSION__

// --- [STATE]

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
    metal::array<Surface_shape, material_shape_scales> shapes;
    float finest;
    metal::array<Differential, 2> runoff;
    Dual<2> loose;
    Dual<2> water;
    Dual<2> worn MEANING("Depth later events take below the top of the stage that reads it");
    float washed;
    uint region;
    float3 matter MEANING("Dry color of the loose grains, linear Rec.709") = 0.0F;
    float3 facing MEANING("Unit gravity along the raster's right and down, then the outward normal against up") = float3(0.0F, 1.0F, 0.0F);
    float2 flow MEANING("Meters of surface above whose rain passes here to the right and down") = 0.0F;
    float rain MEANING("Share of open rain that arrives, over 1 where a roof edge or the wind brings more") = 1.0F;
    float splash MEANING("Share of the rain thrown back from the ground that arrives") = 0.0F;
    float contact_height MEANING("Meters above the line where the body meets what it stands on, infinite where it meets nothing") = INFINITY;

    auto toward(const float lean, const float heading) const -> float3 {
        const float3 up = facing * float3(-1.0F, -1.0F, 1.0F);
        const float3 across = metal::abs(up.x) < 1.0F ? float3(1.0F, 0.0F, 0.0F) : float3(0.0F, 0.0F, 1.0F);
        const float3 right = safe_normalize(across - up * metal::dot(across, up));
        const float2 turned = bearing(heading);
        const float2 tilted = bearing(lean);
        return up * tilted.x + (right * turned.x + metal::cross(up, right) * turned.y) * tilted.y;
    }

    auto shape(const float reach) const -> Surface_shape {
        const float scale = metal::clamp(metal::log2(safe_div(reach, finest)) / float(material_shape_octaves), 0.0F, float(material_shape_scales - 1));
        const uint below = metal::min(uint(scale), uint(material_shape_scales - 2));
        const auto between = [&](const auto part) { return metal::mix(shapes[below].*part, shapes[below + 1U].*part, scale - float(below)); };
        return {between(&Surface_shape::slope), between(&Surface_shape::convexity)};
    }
};

struct Surface_wall {
    Differential distance MEANING("Meters to it across the face, infinite where none is near") = Dual<2>(INFINITY);
    float lean MEANING("Radians from square to the face, above 0 where its foot lies farther off than its mouth") = 0.0F;
    float roughness MEANING("Perceptual roughness of it, 0 for a clean break") = 0.0F;

    auto nearer(const Surface_wall other) const -> Surface_wall { return other.distance.value < distance.value ? other : *this; }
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
        return {key ^ mixed_word(piece.key), reach, shape.middle, shape.spread, wall.nearer(piece.wall)};
    }
};

struct Surface_pieces {
    Surface_piece through MEANING("Between the cracks and cuts that part the whole body"){};
    Surface_piece within MEANING("Between those that end inside the body"){};
    Surface_wall crack MEANING("Middle of the nearest crack that stands open"){};
    float crack_depth MEANING("Meters that crack reaches below the face") = 0.0F;

    auto finest() const -> Surface_piece { return within.key != 0U ? within : through; }

    auto met(const float crack) const -> Surface_piece {
        const bool stopped = within.key != 0U && crack > 0.0F && 2.0F * within.depth >= crack;
        const Surface_piece shape = stopped && within.shaped() ? within : through;
        return stopped ? Surface_piece{through.key ^ within.key, within.depth, shape.middle, shape.spread, through.wall.nearer(within.wall)} : through;
    }

    auto parted(const Surface_piece piece) const -> Surface_pieces {
        const float reach = within.key != 0U ? metal::min(within.depth, piece.depth) : piece.depth;
        return piece.depth > 0.0F ? with<&Surface_pieces::within>(*this, within.parted(piece, reach)) : with<&Surface_pieces::through>(*this, through.parted(piece, INFINITY));
    }

    auto parted(const uint name, const float depth) const -> Surface_pieces { return parted(Surface_piece{name, depth}); }

    auto cracked(const Surface_wall wall, const float depth) const -> Surface_pieces {
        return wall.distance.value < crack.distance.value ? with<&Surface_pieces::crack, &Surface_pieces::crack_depth>(*this, wall, depth) : *this;
    }

    auto wall() const -> Surface_wall { return through.wall.nearer(within.wall).nearer(crack); }

    auto lowered(const float loss) const -> Surface_pieces {
        const float taken = metal::max(loss, 0.0F);
        const Surface_pieces left = with<&Surface_pieces::within>(*this, loss < within.depth ? with<&Surface_piece::depth>(within, within.depth - taken) : Surface_piece{});
        return loss < crack_depth ? with<&Surface_pieces::crack_depth>(left, crack_depth - taken) : with<&Surface_pieces::crack>(left, Surface_wall{});
    }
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
    float standing MEANING("Place within its batch from 0 to 1, as bottom to top of a kiln") = 0.0F;
};

struct Surface_unit {
    Unit_identity own{};
    Unit_identity neighbor MEANING("Unit across the nearest joint, element 0 where none is in reach"){};
    Surface_location within MEANING("Sample in the unit's own frame: x along its length, y up across its height, z out of its laid face, from the middle of that face"){};
    metal::packed_float3 half_extent MEANING(
        "Finished half length, height and depth, with joint, setback and growth taken off. The depth is infinite until the layout knows it"){INFINITY, INFINITY, INFINITY};
    metal::packed_float3 center MEANING("Middle of the whole unit in wall coordinates, y up, the same in every repeat of a tile"){0.0F, 0.0F, 0.0F};
    metal::packed_float3 along MEANING("Direction of its length in wall coordinates"){1.0F, 0.0F, 0.0F};
    metal::packed_float3 neighbor_center MEANING("Middle of the neighbor in wall coordinates"){0.0F, 0.0F, 0.0F};
    metal::packed_float3 neighbor_half_extent MEANING("Finished half length, height and depth of the neighbor"){0.0F, 0.0F, 0.0F};
    metal::packed_float3 neighbor_along MEANING("Direction of the neighbor's length in wall coordinates"){0.0F, 0.0F, 0.0F};
    metal::packed_float2 period MEANING("Repeat of the layout, 0 where it does not repeat"){0.0F, 0.0F};
    metal::packed_int3 address MEANING("Place along its course, course, and layer into the wall"){0, 0, 0};
    metal::packed_float2 course MEANING("Step on the wall, y up, from its course to the one counted next, the joint included. It ignores the tilt and the turns of the piece"){0.0F, 0.0F};
    float projection MEANING("Meters its kind or figure stands proud of the wall line, before tolerance, tilt and bow") = 0.0F;
    float layers MEANING("Units lying over each other here, 1 where none laps") = 1.0F;
    float mirrored MEANING("-1 where a mirror of the pattern turned the unit over, 1 elsewhere") = 1.0F;
    uint sawn MEANING("1 where the nearest side was cut after the unit was made, 0 where it was molded") = 0U;
    uint face MEANING("Side of the unit in view: 0 the laid face, 1 an end, 2 a bed") = 0U;
    uint joint MEANING("Division that parts it from the unit beside, so a bed, a perpend, a ring and a panel edge can be pointed apart") = 0U;
    metal::packed_float2 adhesion MEANING(
        "Strength of the mortar around the unit and around its neighbor, over that of the units. A crack goes round a unit the weaker it is, and cuts straight through from 1"){1.0F, 1.0F};
    Differential broken MEANING("Share of the texel broken"){};
    Differential break_depth MEANING("Meters the break lies under the finished face"){};
    Dual<2> opening MEANING("Distance to the nearest opening through the layout, below 0 inside it") = INFINITY;

    auto piece(Dual<2> edge) const -> Surface_piece;
};

struct Surface_spread {
    float oxide;
    float deposit;
    float wear;
    float heat;
};

struct Surface_state {
    metal_surface_properties surface;
    Surface_surroundings surroundings;
    Surface_location site;
    Surface_location stock;
    Pattern_period period;
    Dual<2> height;
    Dual<2> coat;
    Dual<2> edge;
    Dual<2> bed;
    Dual<2> gap;
    float gap_depth MEANING("Meters the joint lies below the faces, above 0 where it waits to be cut and below 0 once it was");
    Dual<2> pores;
    Filtered cells MEANING("Share of the body hollow in cells too fine for a filler, a scratch or the eye, which pores counts too"){};
    Filtered moisture MEANING("Share of the pores that holds liquid. The surface keeps its dry color, and the texel takes the wet one from here");
    float moisture_ior MEANING("Refractive index of that liquid") = 1.333F;
    float oxide;
    float deposit;
    float wear;
    float local_visibility = 1.0F;
    shading::Flakes flakes MEANING("Facets of the face that flash on their own, fine and coarse"){};
    uint element;
    uint part;
    uint constituent;
    Dual<2> constituent_edge MEANING("Meters to the border of the grain in view, negative inside, the lowest number where the body has none") = -FLT_MAX;
    float constituent_breadth MEANING("Meters that grain is wide, infinite where the body has none") = INFINITY;
    Dual<2> constituent_cleavage MEANING("Meters to the plane that grain splits along, through its middle, 0 where the body has none"){};
    Dual<2> recess MEANING("Meters the face lies below the ground a groove, a scratch or an engraving was cut into"){};
    float2 recess_extent MEANING("Depth and width in meters of the deepest marks below that ground, 0 where none states them"){};
    Band_spectrum conductor MEANING("Reflectance of the metal in 8 bands, 0 where only its color is known"){};
    float taken MEANING("Meters events took off here so far") = 0.0F;
    Differential leveled MEANING("Meters the line of the face came down under tools that plane it, as a grind, a polish or feet, which a chip or a dent leaves alone"){};
    Differential strain{};
    Surface_corner corner{};
    Dual<2> hardness MEANING("Mohs over 10") = material_texel_unformed().hardness;
    float body_hardness MEANING("Mohs over 10, mean over the face the grain in view lies in, 0 where it is all one matter") = 0.0F;
    Dual<2> pore_depth MEANING("Meters the pores opened() counts reach below the face"){};
    float heat MEANING("Kelvin the piece reached in firing, 0 where it was never fired") = 0.0F;
    Surface_spread spread MEANING("Variance over the texel of the numbers of those names, where a mixture averaged them"){};
    float age MEANING("Years since this face was laid or opened, infinite where it is as old as the body") = INFINITY;
    float contact MEANING("Meters through the air to the nearest other piece, 0 where they touch") = INFINITY;
    float corner_distance MEANING("Meters to the nearest inside corner") = INFINITY;
    float boundary_distance MEANING("Meters to the nearest free boundary") = INFINITY;
    float2 displacement MEANING("Meters the surface moved to the right and down") = 0.0F;
    uint lot MEANING("Name of the lot the piece came from") = 0U;
    Surface_pieces pieces{};
    Surface_unit unit{};
    Surface_object object{};

    template <auto... Member, typename... Values>
    [[gnu::always_inline]] auto with(const Values... values) const -> Surface_state {
        return ::with<Member...>(*this, values...);
    }

    auto shape(float reach) const -> Surface_shape;

    auto opened() const -> Dual<2> {
        const Dual<2> fine = cells.field();
        return cells.value > 0.0F ? saturate((pores - fine) / max(1.0F - fine, FLT_EPSILON)) : pores;
    }

    auto metal_bands() const -> Band_spectrum { return conductor.total() > 0.0F ? conductor : Band_spectrum::reflecting(surface.conductor.rgb); }

    auto bands() const -> Band_spectrum {
        const float conducted = surface.conductor.a * surface.conductor_weight;
        const Band_spectrum body = Band_spectrum::reflecting(surface.base.rgb, surface.metamerism) * ((1.0F - surface.conductor.a) * surface.base.a);
        return conducted > 0.0F ? body + metal_bands() * conducted : body;
    }

    [[gnu::always_inline]] auto dominated_by(const metal_surface_properties other, const float share) const -> bool { return other.opacity * share > surface.opacity * (1.0F - share); }

    [[gnu::always_inline]] auto replaced(const metal_surface_properties other, const Dual<2> share, const uint kind, const Dual<2> open = 0.0F) const -> Surface_state {
        const Dual<2> left = mix(pores, open, share);
        const float kept = safe_div(metal::min(left.value, pores.value), pores.value, 1.0F);
        return with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::pores, &Surface_state::cells>(
            phase_mixed(surface, other, share.value), dominated_by(other, share.value) ? kind : constituent, left, cells.field() * kept);
    }

    [[gnu::always_inline]] auto raised(const Dual<2> rise) const -> Surface_state { return with<&Surface_state::height, &Surface_state::coat>(height + rise, coat + rise); }
};

struct Surface_loss {
    Dual<2> depth MEANING("Meters of matter gone below the face the event met");
    Surface_location site MEANING("Place on the finished wall the matter now in view was formed at");
};

template <typename Recipe, auto... Stage>
struct Formed {
    Recipe recipe;

    [[gnu::always_inline]] auto operator()(const Surface_state held) const -> Surface_state { return (held >> ... >> (recipe.*Stage)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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

static inline auto metric_relief(const Surface_location at, const Dual<2> relief) -> Dual<2> {
    const metal::float3x3 axes = surface_axes(at);
    const float across = safe_div(1.0F, metal::length(at.dx));
    const float down = safe_div(1.0F, metal::dot(at.dy, axes[1]));
    return relief.pulled_back(metal::float2x2(float2(across, 0.0F), float2(-across * down * metal::dot(at.dy, axes[0]), down)));
}

inline auto Surface_state::shape(const float reach) const -> Surface_shape {
    return surroundings.finest > 0.0F ? surroundings.shape(reach) : Surface_shape{metric_relief(site, height).slope, surroundings.shapes[0].convexity};
}

template <typename Stage>
[[gnu::always_inline]] static inline auto operator>>(const Surface_state held, const Stage stage) -> Surface_state {
    return stage(held);
}

[[gnu::always_inline]] static inline auto unformed(const Surface_location at,
    const Surface_surroundings surroundings = {.sky = float3(material_texel_unformed().sky), .visibility = Dual<2>(material_texel_unformed().visibility)},
    const Pattern_period period = {}) -> Surface_state {
    return {
        .surface = dielectric_surface(),
        .surroundings = surroundings,
        .site = at,
        .stock = at,
        .period = period,
        .edge = material_texel_unformed().edge_distance,
        .bed = -INFINITY,
        .unit = {.within = at * float3(1.0F, -1.0F, 1.0F), .period = period.length}
    };
}

[[gnu::always_inline]] static inline auto texel_of(const Surface_state held, const float coverage) -> material_texel {
    const auto& around = held.surroundings;
    const auto coat = metric_relief(held.site, held.coat);
    const auto directional = [](const metal::float2x2 covariance) { return float2(covariance[0].x - covariance[1].y, covariance[0].y + covariance[1].x); };
    const auto surface = held.pores.value * held.moisture.value > 0.0F ? shading::wetted(held.surface, held.pores.value, held.moisture.value, held.moisture_ior) : held.surface;
    const auto base = around.loose.value > 0.0F && surface.coat.a <= 0.0F ? coat : metric_relief(held.site, held.height);
    const bool visible = coverage * surface.opacity > 0.0F;
    const auto named = [&](const uint key) { return visible ? float(key) : 0.0F; };
    const auto halves = [&](const uint key) { return float2(named(key & 0xFFFFU), named(key >> 16U)); };
    const auto near = [](const float distance) { return metal::min(distance, FLT_MAX); };
    const float3 spread(surface.subsurface_radius.rgb);
    const float reach = surface.subsurface.a > 0.0F ? metal::max3(spread.x, spread.y, spread.z) : 0.0F;
    const Surface_piece piece = held.pieces.finest();
    const Surface_wall wall = held.pieces.wall();
    const float2 way = metal::isfinite(wall.distance.value) ? metric_relief(held.site, wall.distance.field()).slope * -wall.distance.value : float2(FLT_MAX);
    return {
        .surface = surface,
        .height = held.height.value,
        .slope = base.slope,
        .slope_variance = base.slope_variance(),
        .coat_height = held.coat.value,
        .coat_slope = coat.slope,
        .coat_slope_variance = coat.slope_variance(),
        .pores = held.pores.value,
        .pore_depth = held.pore_depth.value,
        .moisture = held.moisture.value,
        .hardness = held.hardness.value,
        .oxide = held.oxide,
        .deposit = held.deposit,
        .wear = held.wear,
        .worn = held.taken,
        .edge_distance = held.edge.value,
        .corner_distance = near(held.corner_distance),
        .boundary_distance = near(held.boundary_distance),
        .contact = near(held.contact),
        .contact_height = near(around.contact_height),
        .projection = held.unit.projection,
        .rain = around.rain,
        .washed = around.washed,
        .heat = held.heat,
        .age = near(held.age),
        .loose = around.loose.value,
        .water = around.water.value,
        .matter = around.matter,
        .piece_depth = near(piece.depth),
        .sky = around.sky,
        .visibility = around.visibility.value * held.local_visibility,
        .facing = around.facing,
        .splash = around.splash,
        .convexity = around.shapes[0].convexity,
        .runoff = float2(around.runoff[0].value, around.runoff[1].value),
        .flow = around.flow,
        .displacement = held.displacement,
        .element = halves(held.element),
        .piece = halves(piece.key),
        .object = halves(held.object.object),
        .instance = halves(held.object.instance),
        .face = halves(held.object.face),
        .lot = halves(held.lot),
        .constituent = named(held.constituent),
        .region = float(around.region),
        .part = named(held.part),
        .coverage = coverage,
        .constituent_edge = held.constituent_edge.value,
        .constituent_breadth = near(held.constituent_breadth),
        .joint_width = held.gap.value,
        .joint_depth = metal::abs(held.gap_depth),
        .glint_density = held.flakes.density.x,
        .glint_roughness = held.flakes.roughness.x,
        .spread_slope = reach > 0.0F ? held.shape(reach).slope : base.slope,
        .slope_covariance = directional(base.slope_covariance),
        .coat_slope_covariance = directional(coat.slope_covariance),
        .recess = held.recess.value,
        .recess_extent = held.recess_extent,
        .constituent_cleavage = held.constituent_cleavage.value,
        .leveled = held.leveled.value,
        .coarse_glint_density = held.flakes.density.y,
        .coarse_glint_roughness = held.flakes.roughness.y,
        .coarse_glint_share = held.flakes.coarse,
        .wall = float4(way, wall.lean, wall.roughness),
    };
}

#endif
