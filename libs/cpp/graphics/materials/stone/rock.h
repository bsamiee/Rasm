#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/breakage/fractures.h"
#include "graphics/materials/layouts/matching.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/crystals.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/flakes.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_rock_minerals = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_slabs {
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width and height of a slab, 0 for one that covers the wall") USUAL(0.3F, 3.2F);
    material_match match;
    uint32_t leaves PARAMETER(parameter_unit_one, 0U, 1000000U, "Rows of slabs from one block before the next block, 0 for all of them");
    float strike PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the saw enters the block in");
    float dip PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Lean of the saw from the face of the block");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the slab in its own plane");
    float feed PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth from one slab to the next in the block, the saw's kerf included") USUAL(0.01F, 0.05F);
    float kerf PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width of stone the saw turned to dust. The two faces of one cut lie this far apart") USUAL(0.004F, 0.012F);
    packed_float3 place PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Place of the first slab in its quarry");
    STAGE
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<shading_pattern_steps, 1> { return {{grid_steps(Matched_piece::period(match).yx * float2(extent))}}; }
#endif
} material_slabs;

typedef struct SUBJECT(pattern) material_vein {
    material_fractures fractures MEANING("Its fractures and what fills them, drawn at any size where a length, a spacing or a width of its own brings them to it");
    material_grain grain MEANING("Crystals of its filling, long ones standing across the set, of size 0 where they are too fine to tell apart");
    float length PARAMETER(
        parameter_unit_meter, 0.0F, 100.0F, "Length of the oldest ones. Their depth, walls, segments, spacing and width keep their proportion to it. 0 for the size they are drawn at")
        USUAL(0.02F, 10.0F);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between them across the set, their zones keeping their proportion to it, 0 for one that follows their length")
        USUAL(0.01F, 2.0F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Mean width they opened to, 0 for one that follows their length") USUAL(0.0001F, 0.03F);
    uint32_t after PARAMETER(parameter_unit_one, 0, 65536, "Motions of the rock that were over when it opened, the later ones carrying it along. No more than when a younger generation opened")
        USUAL(0, 3);
#ifdef __METAL_VERSION__
    MEANING("Its fractures at the size it states") [[gnu::always_inline]] auto sized() const -> material_fractures {
        return by_reference([&]() __attribute__((always_inline)) -> material_fractures {
            const material_fracture_network drawn = fractures.network;
            const float longer = length > 0.0F ? safe_div(length, drawn.length, 1.0F) : 1.0F;
            const float apart = spacing > 0.0F ? safe_div(spacing, drawn.spacing, 1.0F) : longer;
            const auto network = with<&material_fracture_network::spacing, &material_fracture_network::zone, &material_fracture_network::aperture>(
                drawn.spaced(longer), apart * drawn.spacing, apart * drawn.zone, width > 0.0F ? width : longer * drawn.aperture);
            return with<&material_fractures::network>(fractures, network);
        });
    }
#endif
} material_vein;

ROWS(material_vein);

typedef struct SUBJECT(color) material_rock_mineral {
    material_constituent body MEANING("Substance it is. Its free path says how deep into the stone the eye reaches through it");
    float rise PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Height it stands above the others on a worn face, below 0 where it goes first") USUAL(-0.0002F, 0.0002F);
    float gathering PARAMETER(
        parameter_unit_one, -1.0F, 1.0F, "Share of the clouds, veils, strain and variety it follows, minerals of one sign gathering together and those of the other keeping apart");
    material_variation beds MEANING("Change of its content from bed to bed");
    material_variation laminae MEANING("Change of its content from lamina to lamina");
    float flake PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Width of its flakes that mirror light one at a time, 0 for a mineral without them") USUAL(0.0F, 0.003F);
} material_rock_mineral;

typedef struct SUBJECT(relief) material_porosity {
    float gathering PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of the clouds, veils, strain and variety the pores follow");
    material_variation beds MEANING("Change of the pores from bed to bed");
    material_variation laminae MEANING("Change of the pores from lamina to lamina");
} material_porosity;

typedef struct SUBJECT(pattern) material_stratum {
    uint32_t name WORD("Name of the kind, as crust, shrub or mud. Its beds stay where they are when the list is reordered");
    float share SHARE("Part of the rock its beds take against the other kinds");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Usual thickness of its beds, which it takes from the rhythm of the rock, 0 for beds of any thickness") USUAL(0.002F, 0.3F);
    packed_float3 content PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Volume shares of the second, third and fourth mineral, the first taking what they leave");
    float lamination PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Contrast of its laminae over the one its minerals state, 0 for a bed without them");
    material_accretion growth MEANING("Crusts, bushes or domes that grew up from its base");
    material_grain grain MEANING("Crystals or grains that make it up");
    float purity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those crystals holding one mineral, the rest being too fine to tell apart");
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it in pores too fine to see, which take no polish and drink water") USUAL(0.0F, 0.25F);
} material_stratum;

ROWS(material_stratum);

typedef struct SUBJECT(pattern) material_parting {
    material_seam seam;
    float openness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it left empty, a slit along the bed at 1 and a solid deposit at 0");
    uint32_t mineral ENTRY("minerals", "Mineral that fills it");
} material_parting;

ROWS(material_parting);

typedef struct SUBJECT(pattern) material_inclusion_host {
    uint32_t stratum ENTRY("strata", "Kind of bed that holds them");
    float content PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Number of them there over the one their packing states");
} material_inclusion_host;

ROWS(material_inclusion_host);

typedef struct SUBJECT(pattern) material_inclusion {
    material_packing bodies MEANING("Their sizes, shape, crowding and volume, their thin axes turning toward the pole of the layers. Layers drape over them as far as its film reaches");
    float stretch PARAMETER(parameter_unit_one, 0.0F, 50.0F, "Length of a body across the layers over that of the packing, as stems and burrows stand upright, as packed up to 1") USUAL(1.0F, 20.0F);
    material_inclusion_host_rows hosts MEANING("Kinds of bed they lie in, all kinds alike where none is named");
    uint32_t mineral ENTRY("minerals", "Mineral that lines a pore or makes a clast, the first where none is named");
    float concentration PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the body that mineral takes, the layers showing through the rest");
    float openness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth left empty, 1 being a pore and 0 a solid clast");
    float lining PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Crust the mineral left on the wall of a pore, taken from its opening") USUAL(0.0F, 0.002F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a wall no abrasive reaches");
    float draping PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Layers cut off by the body at 0, laid and pressed around it at 1");
#ifdef __METAL_VERSION__
    auto content(const uint kind) const -> float {
        const auto listed = [&](const uint index, const float held) { return hosts.first[index].stratum == kind + 1U ? hosts.first[index].content : held; };
        return hosts.count > 0U ? fold(Steps<field_rows_limit>(hosts.count), 0.0F, listed) : 1.0F;
    }

    auto richest() const -> float {
        const auto higher = [&](const uint index, const float held) { return metal::max(held, hosts.first[index].content); };
        return hosts.count > 0U ? fold(Steps<field_rows_limit>(hosts.count), 0.0F, higher) : 1.0F;
    }

    auto lying(const Strata_point& at) const -> Surface_location {
        const metal::float3x3 upright(float3(1.0F, 0.0F, 0.0F), float3(0.0F, 0.0F, 1.0F), float3(0.0F, -1.0F, 0.0F));
        return (upright * at.location()) * float3(1.0F, 1.0F, 1.0F / metal::max(stretch, 1.0F));
    }

    MEANING("Place in the layers of the middle of a body met from there") [[gnu::always_inline]] auto middle(const Strata_point& at, const float3 center) const -> Strata_point {
        return with<&Strata_point::along, &Strata_point::depth, &Strata_point::strike>(at, at.along + center.x, at.depth + metal::max(stretch, 1.0F) * center.z, at.strike - center.y);
    }

    [[gnu::always_inline]] auto met(const Surface_location at, const float volume, const uint field) const -> Packed {
        const material_packing held = with<&material_packing::volume, &material_packing::seed>(bodies, volume, branch(field, bodies.seed));
        return held.met(at, {.settings = {.cut = bodies.grading.coarsest(), .hold = float(openness > 0.0F)}});
    }

    template <typename Hosted>
    MEANING("Layers pressed around a body, where the bed its middle lies in holds it") [[gnu::always_inline]] auto parted(
        const Strata_point& at, const Surface_location block, const uint field, const Hosted hosted) const -> Strata_point {
        return by_reference([&]() __attribute__((always_inline)) -> Strata_point {
            const Aggregate_sample found = met(lying(at), bodies.volume, field).front;
            const auto pressed = [&]() __attribute__((always_inline)) {
                const Dual<2> near = saturate(1.0F - max(found.edge, 0.0F) / bodies.film) * -draping;
                const float height = -metal::max(stretch, 1.0F) * found.center.z;
                return with<&Strata_point::depth>(at, at.depth + Dual<3>(near.value * height, near.value * at.depth.slope + height * (reciprocal_steps(block) * near.slope)));
            };
            return found.edge.value < bodies.film && unit_draws(found.element, field).x < hosted(middle(at, found.center)) ? pressed() : at;
        });
    }
#endif
} material_inclusion;

ROWS(material_inclusion);

typedef struct SUBJECT(age) material_ring_stain {
    material_rings rings;
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance the water soaked in from its joint, 0 for a rock it never stained") USUAL(0.0F, 0.5F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the rock the mineral takes at the rim of a ring");
    uint32_t vein ENTRY("veins", "Generation of veins whose joints let the water in");
    uint32_t mineral ENTRY("minerals", "Mineral that settled out of it");
} material_ring_stain;

typedef struct ROLE(substance, 1.5F) SUBJECT(pattern) material_rock {
    material_slabs slabs MEANING("How the saw met the block, and how neighboring slabs are matched");
    material_flow_rows motions MEANING("Motions of the rock after its layers formed, oldest first");
    material_vein_rows veins MEANING("Generations of cracks and veins, oldest first, each crossing and shifting what is older. The arrest of a network says how many of its veins end on older ones, "
                                     "of generations with sheets on the eight youngest before it");
    material_layering layering MEANING("Beds and laminae, and the folds they lie in");
    material_accretion growth MEANING("Crusts that grew outward from a rough floor, with the beds and laminae following them");
    material_rock_mineral minerals MEANING("Minerals of the rock, the first taking what the others leave")[material_rock_minerals];
    material_cloud mottle MEANING("Clouds in which the minerals and the pores gather within a layer");
    material_cloud veils MEANING("Fine veils within those clouds");
    float straining PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Gathering minerals drawn to a place at unit strain, over those of the resting rock");
    float variety PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of the gathering minerals between the pieces of a breccia, or between blocks");
    material_porosity porosity;
    material_stratum_rows strata MEANING("Kinds of bed, one of them drawn for each bed, or for each piece of a breccia without beds");
    material_parting_rows partings MEANING("Seams on the contacts between layers: clay, stylolites, lenses of a stiffer layer, open slits");
    material_inclusion_rows inclusions MEANING("Pores, clasts, shells, grains and flecks older than the layers around them");
    material_ring_stain stain MEANING("Rings a mineral settled in as water soaked the rock from its joints, across the layers");
    material_splitting splitting MEANING("Break where the block is split along its layers, none where it is sawn");
    float recession PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth weather hollows the softest bed out between its neighbors, 0 for a fresh face") USUAL(0.0F, 0.05F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Thickness of a slab light can pass, 0 for opaque stock") USUAL(0.0F, 0.03F);
    STAGE
#ifdef __METAL_VERSION__

private:
    auto beneath(const struct Rock_place& at, const Surface_state& sawn) const -> Surface_state;
#endif
} material_rock;

#ifdef __METAL_VERSION__

struct Rock_place {
    Surface_location stock MEANING("Place in the rock before anything younger moved it");
    Dual<2> strain;
    uint element MEANING("Fragment, or the slab or stone it was cut into");
    uint moved MEANING("Motions still to be undone, the oldest ones");
    Constituent_stack above MEANING("What the younger veins already show");
    Surface_location soaked MEANING("Place when the joints opened that let water in, before anything younger moved it");

    MEANING("The same place when only so many motions were over") [[gnu::always_inline]] auto restored(const material_flow_rows motions, const uint after) const -> Rock_place {
        return by_reference([&]() __attribute__((always_inline)) -> Rock_place {
            return fold(Steps<field_rows_limit>(metal::subsat(moved, after)), *this, [&](const uint, const Rock_place& later) __attribute__((always_inline)) {
                const uint motion = later.moved - 1U;
                const Rock_place same = with<&Rock_place::moved>(later, motion);
                const auto unmoved = [&]() __attribute__((always_inline)) {
                    const Flowed before = motions.first[motion].restored(later.stock);
                    return with<&Rock_place::stock, &Rock_place::strain>(same, before.stock, later.strain + before.strain);
                };
                return motions.first[motion].active() ? unmoved() : same;
            });
        });
    }
};

struct Rock_body {
    Dual<2> area MEANING("Share of the pixel inside its outline, the wall alone of a hollow one");
    Dual<2> opened MEANING("Share within its lining");
    Dual<2> sunk MEANING("Mean meters it leaves empty below the face");
    float fines MEANING("Share of bodies too fine for the pixel");
    Dual<2> edge MEANING("Meters to the outline of the one in view, negative inside") = FLT_MAX;
    float breadth MEANING("Its width in meters") = INFINITY;

    template <typename Hosted>
    [[gnu::always_inline]] static auto of(const material_inclusion& kind, const Strata_point& at, const float crowding, const uint field, const Hosted hosted) -> Rock_body {
        constexpr float fullest = 0.85F;
        const float volume = metal::min(kind.bodies.volume * crowding, fullest * kind.bodies.shape.solidity());
        const Packed packed = kind.met(kind.lying(at), volume, field);
        const Aggregate_sample found = packed.front;
        const bool seen = found.breadth < INFINITY;
        const float left = metal::saturate(safe_div(hosted(kind.middle(at, seen ? found.center : float3(0.0F))) * kind.bodies.volume, volume));
        const float kept = seen ? float(unit_draws(found.element, field).x < left) : left;
        const Dual<2> covered = (found.share + found.vacancy) * kept;
        const Dual<2> hollow = kind.lining > 0.0F ? max(covered - found.lining(-kind.lining) * kept, 0.0F) : covered;
        const Dual<2> fine = packed.fines * left * (1.0F - covered);
        return {covered + fine, hollow + fine, found.relief * -kept, fine.value, found.edge, found.breadth};
    }
};

struct Mineral_fraction {
    Dual<2> share;
    float segregation;

    static auto of(const Dual<2>& mean, const Dual<2> lead, const Dual<2> unseen, const float spread) -> Mineral_fraction {
        const auto swung = [&] {
            const Dual<2> level = normal_quantile(mean);
            const float rate = mean.value * (1.0F - mean.value) / normal_density(level.value);
            const Dual<2> hidden = unseen * (rate * rate);
            const Dual<2> reached = (level * metal::sqrt(1.0F + spread * rate * rate) + lead * rate) / sqrt(1.0F + hidden);
            return Mineral_fraction{normal_survival(-reached), M_2_PI_F * metal::asin(hidden.value / (1.0F + hidden.value))};
        };
        return mean.value > 0.0F && mean.value < 1.0F && spread > FLT_EPSILON ? swung() : Mineral_fraction{min(1.0F, mean), 0.0F};
    }
};

struct Rock_texture {
    float4 parts MEANING("Share of each mineral");
    float segregation;
    float4 levels MEANING("Height of each mineral over the others");
    Dual<2> rise;
    Dual<2> depth;
    Dual<2> pores;
    float wall_power MEANING("Fourth power of roughness on the walls of its pores, by their share");
    float obscured;
    Dual<2> fine MEANING("Share in pores of the bed too fine to see") = 0.0F;
    Dual<2> edge MEANING("Meters to the outline of the solid body in view, negative inside, and 0 where the bed itself is") = 0.0F;
    float breadth MEANING("Its width in meters") = INFINITY;

    [[gnu::always_inline]] static auto of(const Mineral_fraction a, const Mineral_fraction b, const Mineral_fraction c, const float4 levels) -> Rock_texture {
        const Dual<2> total = a.share + b.share + c.share;
        const Dual<2> volume = max(1.0F, total);
        const float3 found(a.share.value, b.share.value, c.share.value);
        const float3 steps = levels.yzw - levels.x;
        return {
            .parts = float4(metal::max(0.0F, 1.0F - total.value), found / volume.value),
            .segregation = safe_div(metal::dot(found, float3(a.segregation, b.segregation, c.segregation)), total.value),
            .levels = levels,
            .rise = levels.x + (a.share * steps.x + b.share * steps.y + c.share * steps.z) / volume,
            .depth = 0.0F,
            .pores = 0.0F,
            .wall_power = 0.0F,
            .obscured = 0.0F
        };
    }

    [[gnu::always_inline]] auto taken(const uint named, const Dual<2> share) const -> Rock_texture {
        const float4 replacing = float4(uint4(0U, 1U, 2U, 3U) == metal::subsat(named, 1U));
        return with<&Rock_texture::parts, &Rock_texture::rise>(*this, metal::mix(parts, replacing, share.value), mix(rise, metal::dot(levels, replacing), share));
    }

    [[gnu::always_inline]] auto opened(const Dual<2> share, const Dual<2> hole) const -> Rock_texture {
        return with<&Rock_texture::depth, &Rock_texture::pores, &Rock_texture::wall_power>(*this, max(depth, hole), mix(pores, 1.0F, share), metal::mix(wall_power, 1.0F, share.value));
    }

    auto dominant() const -> uint { return uint(highest_lane(parts)); }

    [[gnu::always_inline]] auto crystallized(const Grain_sample lump, const float purity) const -> Rock_texture {
        const float3 upper(parts.y, parts.y + parts.z, parts.y + parts.z + parts.w);
        const auto selected = [&](const float draw) { return metal::select(float4(0.0F), float4(1.0F), draw >= float4(upper.z, 0.0F, upper.xy) && draw < float4(INFINITY, upper)); };
        const float4 offset = (levels - rise.value) * purity;
        const auto height = [&](const float4 draw) __attribute__((always_inline)) { return purity * (metal::dot(selected(draw.x), levels) - rise.without_unresolved_variance()); };
        const Dual<2> relief = lump.relief(metal::dot(parts, offset * offset), height);
        const float4 found = metal::mix(selected(lump.own.x), selected(lump.other.x), lump.beyond.value);
        return with<&Rock_texture::parts, &Rock_texture::rise>(*this, metal::mix(parts, found, purity * lump.seen), rise + relief);
    }

    [[gnu::always_inline]] auto holding(const material_inclusion& kind, const Rock_body& body) const -> Rock_texture {
        const float flatness = kind.bodies.shape.flatness * kind.bodies.shape.flatness;
        const Dual<2> solid = body.area * (kind.concentration * (1.0F - kind.openness));
        const bool shown = solid.value > 0.5F && body.breadth < INFINITY;
        return with<&Rock_texture::fine, &Rock_texture::edge, &Rock_texture::breadth, &Rock_texture::depth, &Rock_texture::pores, &Rock_texture::wall_power, &Rock_texture::obscured>(
            taken(kind.mineral, body.area * kind.concentration),
            fine * (1.0F - solid),
            shown ? body.edge : edge,
            shown ? body.breadth : breadth,
            depth * (1.0F - body.area * (1.0F - kind.openness)) + body.sunk * kind.openness,
            pores * (1.0F - body.area) + body.opened * kind.openness,
            metal::mix(wall_power, kind.openness * roughness_variance(kind.roughness), body.area.value),
            obscured * (1.0F - body.area.value) + body.fines * kind.openness * flatness / (1.0F + flatness));
    }
};

struct Bed_reading {
    Stratigraphy_sample layers;
    material_stratum kind;
    uint index MEANING("Place of that kind in the list");
    Grain_sample grain;
    Rock_texture texture;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SLABS]

[[gnu::always_inline]] inline auto material_slabs::operator()(const Surface_state held) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        constexpr float quarry = 32.0F;
        const Lattice_repeat lattice = Lattice_repeat::fitted(held.period.on(held.stock), float2(extent), Matched_piece::period(match).yx);
        const float2 point = held.stock.point.xy;
        const bool2 cut = lattice.pitch > 0.0F;
        const float2 at = safe_div(point, lattice.pitch);
        const float2 cell = metal::floor(at);
        const float2 inside = at - cell - 0.5F;
        const float2 page = lattice.wrapped(cell);

        const bool divided = metal::any(cut);
        const bool parted = divided && match != material_match_continuous;
        const Matched_piece piece = Matched_piece::of(match, page.yx, leaves);
        const float2 facing = parted ? piece.facing.yx : float2(1.0F);
        const float2 local = metal::select(point, facing * inside * lattice.pitch, cut && parted);
        const int number = match == material_match_box ? 0 : int(page.y);
        const uint wall = (held.object.object | held.object.instance) != 0U ? shading_mixed_word(shading_mixed_word(held.object.object) + held.object.instance) : 0U;
        const float3 start = parted ? quarry * unit_draws(int4(int2(piece.block), number, 0), wall).xyz : float3(0.0F);
        const float side = facing.x * facing.y;
        const float depth = parted ? piece.depth(feed, kerf, side) : 0.0F;

        const metal::float3x3 block = turned(float3(0.0F, 0.0F, 1.0F), strike) * turned(float3(1.0F, 0.0F, 0.0F), dip) * turned(float3(0.0F, 0.0F, 1.0F), turn);
        const auto carried = [&](const float3 step) { return block * float3(facing * step.xy, side * step.z); };
        const Surface_location laid = held.stock.mapped(carried, 1.0F);
        const float2 border = lattice.pitch * (0.5F - metal::abs(inside));
        const bool across = !cut.y || (cut.x && border.x < border.y);
        const float2 way = float2(across, !across) * metal::sign(inside);
        const Dual<2> edge(-(across ? border.x : border.y), float2(metal::dot(way, held.stock.dx.xy), metal::dot(way, held.stock.dy.xy)));
        return held.with<&Surface_state::stock, &Surface_state::edge, &Surface_state::element>(
            with<&Surface_location::point, &Surface_location::sides>(
                laid, block * (float3(local, side * held.stock.point.z - depth) + start) + float3(place), parted ? metal::array<metal::packed_float3, 2>{} : laid.sides),
            divided ? max(edge, held.edge) : held.edge,
            divided ? hashed(int4(int2(page), 0, 0), held.element).x : held.element);
    });
}

// --- [VEINS]

[[gnu::always_inline]] static inline auto veined(const material_flow_rows motions, const material_vein_rows veins, const Surface_state& sawn, const uint joints = 0U) -> Rock_place {
    return by_reference([&]() __attribute__((always_inline)) -> Rock_place {
        struct Older {
            Fracture_hold hold;
            uint generation;
            uint after MEANING("Motions that were over when it opened");
        };

        struct Broken {
            Surface_pieces pieces;
            float clear MEANING("Share of the place the cracks between those pieces leave") = 1.0F;
            uint sheeted MEANING("Generations met so far whose sheets a younger crack can end on") = 0U;
        };

        constexpr uint spar = 40U;
        constexpr uint heeded = 8U;

        const auto settled = [&](const uint generation) __attribute__((always_inline)) {
            return fold(Steps<field_rows_limit>(veins.count - generation), motions.count, [&](const uint later, const uint least) __attribute__((always_inline)) {
                const auto& vein = veins.first[generation + later];
                return vein.fractures.network.active() ? metal::min(least, vein.after) : least;
            });
        };
        const auto crossed = [&](const uint age, const Rock_place& younger) __attribute__((always_inline)) {
            const uint generation = veins.count - 1U - age;
            const auto& vein = veins.first[generation];
            const auto opened = [&]() __attribute__((always_inline)) {
                const material_fractures set = vein.sized();
                const Rock_place at = younger.restored(motions, vein.after);
                const float arrest = set.network.arrest;
                metal::array<Older, heeded> sheeted;
                const Broken rock = fold(Steps<field_rows_limit>(arrest > 0.0F ? generation : 0U), Broken{}, [&](const uint older, const Broken held) __attribute__((always_inline)) {
                    const auto& network = veins.first[older].fractures.network;
                    const bool stands = network.sheets > 0U && network.ligament < 1.0F;
                    const auto met = [&]() __attribute__((always_inline)) {
                        const material_fractures cracks = veins.first[older].sized();
                        const uint after = settled(older);
                        const auto ground = with<&Fracture_ground::pieces>(Fracture_ground(at.restored(motions, after).stock), held.pieces);
                        const auto kept = [&]() __attribute__((always_inline)) { sheeted[held.sheeted % heeded] = Older{Fracture_hold::of(Fracture_frame::of(cracks, ground)), older, after}; };
                        const auto cut = [&]() __attribute__((always_inline)) {
                            const Fractured found = fractures(cracks, ground);
                            return Broken{held.pieces.parted(with<&Surface_piece::depth>(found.shape, 0.0F)), held.clear * (1.0F - found.presence.value * found.within(found.opening).value)};
                        };
                        stands ? kept() : void();
                        return with<&Broken::sheeted>(network.divides() ? cut() : held, held.sheeted + uint(stands));
                    };
                    return network.active() ? met() : held;
                });
                const auto halting = [&](const float3 away, const uint name) __attribute__((always_inline)) {
                    const auto ended = [&](const uint index, const float left) __attribute__((always_inline)) {
                        const auto& older = sheeted[index];
                        const float3 middle = with<&Rock_place::stock>(at, at.stock.shifted(away)).restored(motions, older.after).stock.point;
                        return left * older.hold.halted(veins.first[older.generation].sized().network, middle - float3(older.hold.point), arrest, name);
                    };
                    return fold(Steps<heeded>(rock.sheeted), arrest < 1.0F ? 1.0F : rock.clear, ended, [](const float left) { return left > 0.0F; });
                };
                const Fractured found = fractures(set, with<&Fracture_ground::pieces>(Fracture_ground(at.stock), rock.pieces), 1.0F, 0.0F, halting);
                const Filled laid = filled(set, found);
                const Constituent_stack bordered = at.above.over(laid.residue, laid.margin, {.rise = laid.edged});
                const auto sparry = [&]() __attribute__((always_inline)) {
                    const Grain_sample lump = vein.grain(Strata_point::framed(set.network.attitude, at.stock), branch(set.network.seed, spar));
                    return bordered.over(
                        grained(vein.grain, lump, laid.body), laid.share, {.rise = laid.crest + lump.relief(), .edge = lump.edge, .breadth = vein.grain.size, .opacity = laid.opacity});
                };
                const Constituent_stack above = vein.grain.size > 0.0F && laid.share.value > 0.0F ? sparry() : bordered.over(laid.body, laid.share, {.rise = laid.crest, .opacity = laid.opacity});
                return with<&Rock_place::stock, &Rock_place::element, &Rock_place::above, &Rock_place::soaked>(
                    at, found.stock, set.network.divides() ? found.piece : at.element, above.stained(laid.kept), generation + 1U == joints ? at.stock : at.soaked);
            };
            return vein.fractures.network.active() ? opened() : younger;
        };
        const Rock_place sound{sawn.stock, sawn.strain.field(), sawn.element, motions.count, {.light = {.thickness = sawn.surface.thickness}}, sawn.stock};
        const Rock_place oldest = fold(Steps<field_rows_limit>(veins.count), sound, crossed, [](const Rock_place& at) { return at.above.open(); });
        return oldest.above.open() ? oldest.restored(motions, 0U) : oldest;
    });
}

// --- [BEDS]

[[gnu::always_inline]] inline auto material_rock::beneath(const Rock_place& at, const Surface_state& sawn) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        enum Stream : uint { splits = 3U, crystals, clouds, wisps, floors, bushes, seams = 16U, bodies = 1U << 17U };

        const auto stream = [&](const uint index) { return branch(layering.seed, index); };
        const Surface_location block = at.stock;
        const float3 outward = block.normal();
        const Strata_point blank = Strata_point::framed(layering.attitude, block);
        const auto crusted = [&](const Strata_point& held) __attribute__((always_inline)) { return growth.grown(layering.restored(held), stream(floors)); };
        const auto cleft = [&]() __attribute__((always_inline)) {
            return splitting.split(
                blank,
                block,
                [&](const Strata_point& held) __attribute__((always_inline)) {
                    const Strata_point rock = crusted(held);
                    return layering.laminated(rock, layering.bed(rock, Layer_grading{}), Layer_grading{});
                },
                stream(splits));
        };
        const bool split = splitting.active();
        const Split_face face = split ? cleft() : Split_face{.under = blank};
        const Dual<2> relief = split ? along(face.relief, block) : Dual<2>();
        const Strata_point& solid = face.under;
        const Strata_point point = crusted(solid);

        const bool bedded = layering.beds.thickness > 0.0F;
        const auto kind_of = [&](const uint key, const float drawn) {
            constexpr float sorting = 2.0F;
            constexpr float farthest = 4.0F;
            constexpr float unsorted = 1.26F;
            const auto likely = [&](const uint index) __attribute__((always_inline)) {
                const float usual = strata.first[index].thickness;
                const float apart = bedded && usual > 0.0F ? metal::min(metal::abs(metal::log(drawn / usual)) * sorting, farthest) : unsorted;
                return strata.first[index].share * metal::exp(-0.5F * apart * apart);
            };
            return strata.count > 1U ? row_drawn<&material_stratum::name>(strata, likely, [&](const uint name) { return unit_draws(key, name).x; }) : 0U;
        };
        const auto hosting = [&](const material_inclusion& kind, const Strata_point& middle) {
            const auto within = [&] {
                const Layer host = layering.bed(middle, Layer_grading{});
                return kind.content(kind_of(bedded ? host.key : at.element, host.drawn.x));
            };
            return kind.hosts.count > 0U ? within() : 1.0F;
        };

        const Strata_point laid = fold(Steps<field_rows_limit>(inclusions.count), point, [&](const uint index, const Strata_point& place) __attribute__((always_inline)) {
            const material_inclusion kind = inclusions.first[index];
            return kind.draping > 0.0F && kind.bodies.film > 0.0F && kind.bodies.volume > 0.0F
                       ? kind.parted(place, block, stream(bodies + index), [&](const Strata_point& middle) { return hosting(kind, middle); })
                       : place;
        });

        const Layer_grading bedding = Layer_grading::of(minerals[1].beds, minerals[2].beds, minerals[3].beds, porosity.beds);
        const Layer_grading lamination = Layer_grading::of(minerals[1].laminae, minerals[2].laminae, minerals[3].laminae, porosity.laminae);
        const float4 levels = lanes_of<material_rock_minerals, float>([&](const int index) { return minerals[index].rise; });
        const float4 gathering(minerals[1].gathering, minerals[2].gathering, minerals[3].gathering, porosity.gathering);
        const float2 swings = metal::select(float2(0.0F), float2(mottle.contrast, veils.contrast), float2(mottle.size, veils.size) > 0.0F);
        const float swinging = metal::length_squared(swings) + variety * variety;
        const Dual<2> strayed = (variety > 0.0F ? variety * normal_quantile(unit_draws(at.element, layering.seed).x) : 0.0F) + log(straining * at.strain.without_unresolved_variance() + 1.0F);

        const auto averaged = [&] {
            const float4 sum = fold(Steps<field_rows_limit>(strata.count), float4(0.0F), [&](const uint index, const float4 held) {
                return held + strata.first[index].share * float4(float3(strata.first[index].content), 1.0F);
            });
            return safe_div(sum.xyz, float3(sum.w));
        };
        const Dual<2> joint =
            stain.vein > 0U && stain.vein <= veins.count && stain.reach > 0.0F ? fractures(veins.first[stain.vein - 1U].sized(), at.soaked, 1.0F, stain.reach).edge : Dual<2>(INFINITY);

        const auto beds_at = [&](const Strata_point& place, const Strata_point& rock, const float blur) __attribute__((always_inline)) {
            return by_reference([&]() __attribute__((always_inline)) {
                const bool shown = blur <= 0.0F;
                const auto softened = [&](const Strata_point& held) __attribute__((always_inline)) {
                    return with<&Strata_point::depth>(held, with<&Dual<3>::variance>(held.depth, held.depth.variance + blur * blur * metal::length_squared(held.depth.slope)));
                };
                const Layer bed = layering.bed(softened(place), bedding);
                const uint index = kind_of(bedded ? bed.key : at.element, bed.drawn.x);
                const material_stratum kind = row_at(strata, index + 1U);
                const bool bushy = kind.growth.active();
                const Strata_point base = with<&Strata_point::depth, &Strata_point::origin>(place, bed.height, float3(place.origin.x, 0.0F, place.origin.z));
                const Strata_point within = bushy ? kind.growth.grown(base, branch(bed.key, bushes)) : place;
                const Grain_sample lump = shown && kind.grain.size > 0.0F ? kind.grain(bushy || growth.active() ? within : rock, branch(bushy ? bed.key : layering.seed, crystals)) : Grain_sample{};
                const Strata_point nucleus = shown ? within.displaced(lump.travel * (lump.seen * kind.purity)) : within;
                const Stratigraphy_sample layers = layering.laminated(softened(nucleus), bed, Layer_grading{lamination.contrast * kind.lamination, lamination.coherence}, bushy);

                const float3 own(kind.content);
                const bool border = bedded && bed.inside.value < 1.0F;
                const auto adjacent = [&] {
                    const auto beside = row_at(strata, kind_of(bed.beside, bed.drawn.y) + 1U);
                    return float4(float3(beside.content), beside.porosity);
                };
                const float4 across = border ? adjacent() : float4(own, kind.porosity);
                const float3 mean = bedded && bed.resolved.value < 1.0F ? averaged() : own;
                const Dual<2> inside = bed.inside.pulled_back(place.pixel);
                const Dual<2> seen = bed.resolved.pulled_back(place.pixel);
                const auto content = [&](const int lane) { return mix(mean[lane], mix(across[lane], own[lane], inside), seen); };
                const Dual<2> drifting = swings.x > 0.0F ? mottle.drift(place, stream(clouds)) * swings.x : Dual<2>();
                const Dual<2> patch = strayed + drifting + (swings.y > 0.0F ? veils.drift(place, stream(wisps)) * swings.y : Dual<2>());
                const float4 layered = log_variance(bedding.contrast) + log_variance(lamination.contrast * kind.lamination);
                const float4 clouded = gathering * gathering;
                const auto fraction = [&](const int lane, const Dual<2> share) {
                    constexpr float poorest = 0.25F;
                    const Dual<2> unseen = layers.unseen[lane].pulled_back(place.pixel);
                    const Dual<2> lead = log(max(layers.grade[lane].pulled_back(place.pixel), poorest)) + 0.5F * (layered[lane] - unseen) + patch * gathering[lane];
                    return Mineral_fraction::of(share, lead, unseen + clouded[lane] * patch.variance, layered[lane] + clouded[lane] * swinging);
                };
                const Rock_texture mixture = Rock_texture::of(fraction(0, content(0)), fraction(1, content(1)), fraction(2, content(2)), levels);
                const Rock_texture sorted = shown ? mixture.crystallized(lump, kind.purity) : mixture;
                const Rock_texture seamed = fold(Steps<field_rows_limit>(partings.count), sorted, [&](const uint order, const Rock_texture& held) __attribute__((always_inline)) {
                    const material_parting parting = partings.first[order];
                    const Seam_sample seam = parting.seam.laid(layers, stream(seams + order));
                    const Rock_texture filled = held.taken(parting.mineral, seam.share * (1.0F - parting.openness));
                    return parting.openness > 0.0F ? filled.opened(seam.share * parting.openness, seam.depth * (2.0F * parting.openness)) : filled;
                });
                const auto ringed = [&]() __attribute__((always_inline)) {
                    const Dual<2> fading = saturate((stain.reach - joint) * (4.0F / stain.reach));
                    return seamed.taken(stain.mineral, stain.share * fading * (stain.rings.spacing > 0.0F ? stain.rings.settled(joint) : Dual<2>(1.0F)));
                };
                const Dual<2> pores = border ? mix(across.w, kind.porosity, inside) : Dual<2>(kind.porosity);
                return Bed_reading{layers, kind, index, lump, with<&Rock_texture::fine>(joint.value < stain.reach ? ringed() : seamed, fraction(3, pores).share)};
            });
        };
        const auto bodied = [&](const Bed_reading& bed, const Strata_point& place) __attribute__((always_inline)) {
            return by_reference([&]() __attribute__((always_inline)) {
                return fold(Steps<field_rows_limit>(inclusions.count), bed.texture, [&](const uint index, const Rock_texture& rock) __attribute__((always_inline)) {
                    const material_inclusion kind = inclusions.first[index];
                    const bool draping = kind.draping > 0.0F;
                    const float content = draping ? 1.0F : kind.content(bed.index) * bed.layers.bed.grade[3].value;
                    const float crowding = draping ? 1.0F : kind.richest() * (1.0F + porosity.beds.contrast);
                    const auto hosted = [&](const Strata_point& middle) { return draping ? hosting(kind, middle) : content; };
                    return content * kind.bodies.volume > 0.0F ? rock.holding(kind, Rock_body::of(kind, place, crowding, stream(bodies + index), hosted)) : rock;
                });
            });
        };
        const float slab = sawn.surface.thickness;
        const auto matter = [&](const Bed_reading& found, const Rock_texture& rock) {
            const auto mixture = fold(Steps<material_rock_minerals>(), Constituent_mixture{.thickness = slab}, [&](const uint index, const Constituent_mixture& held) __attribute__((always_inline)) {
                return held.joined(minerals[index].body, rock.parts[index]);
            });
            const float parted = 1.0F - (1.0F - rock.segregation) * (1.0F - found.kind.purity * (1.0F - found.grain.seen * found.grain.seen));
            return grained(found.kind.grain, found.grain, mixture.settled(parted));
        };

        const Bed_reading cut = beds_at(laid, solid, 0.0F);
        const Rock_texture texture = bodied(cut, point);
        const material_constituent light = read_through(matter(cut, texture), -outward, slab, block.footprint(), [&](const float3 step, const float depth, const float) {
            const Bed_reading buried = beds_at(laid.displaced(step), solid.displaced(step), 0.5F * depth);
            return matter(buried, bodied(buried, point.displaced(step)));
        });

        const float polished = 1.0F - texture.pores.value;
        const float tight = 1.0F - texture.fine.value;
        const float sound = 1.0F - cut.kind.porosity;
        const float power = polished * metal::mix(roughness_variance(light.roughness), 1.0F, texture.fine.value) + texture.wall_power;
        const material_constituent body = with<&material_constituent::roughness, &material_constituent::hardness>(light, variance_roughness(power), light.hardness * tight * tight);

        const float4 facets = lanes_of<material_rock_minerals, float>([&](const int index) { return safe_div(1.0F, minerals[index].flake * minerals[index].flake); });
        const float4 resistances = lanes_of<material_rock_minerals, float>([&](const int index) { return minerals[index].body.resistance(sawn.hardness).value; });
        const float3 held(cut.kind.content);
        const float total = metal::dot(held, float3(1.0F));
        const float4 whole(metal::max(1.0F - total, 0.0F), held / metal::max(total, 1.0F));
        const float2 moments(metal::dot(whole, resistances), metal::dot(whole, resistances * resistances));
        const float unsorted = metal::fdim(moments.y, moments.x * moments.x) * cut.kind.purity * (1.0F - cut.grain.seen * cut.grain.seen);

        const Layer bed = cut.layers.bed;
        const bool parted = bedded && bed.resolved.value > 0.0F;
        const bool laminated = layering.laminae.thickness > 0.0F && cut.layers.lamina.resolved.value > 0.0F;
        const auto weathered = [&] {
            const Dual<3> inside = bed.thickness.value > 0.0F ? saturate(2.0F * bed.contact / bed.thickness) : Dual<3>();
            return along((squared(1.0F - inside) - 1.0F) * (recession * bed.resolved * unit_draws(int2(1, 0), bed.key).x), block);
        };
        const bool embedded = texture.breadth < INFINITY;
        const Constituent_face laying{
            .rise = relief + (recession > 0.0F && parted ? weathered() : Dual<2>()) - texture.depth + texture.rise,
            .edge = embedded ? texture.edge : cut.grain.edge,
            .breadth = embedded                     ? texture.breadth
                       : cut.kind.grain.size > 0.0F ? cut.kind.grain.size
                                                    : INFINITY,
            .hardness = with<&Dual<2>::variance>(Dual<2>(body.hardness), embedded ? 0.0F : unsorted)
        };
        const Dual<2> shown = at.above.exposed;
        const bool vein = at.above.shown() < 0.5F;
        const float splits_along = metal::copysign(1.0F, metal::dot(cut.grain.pole, outward));
        const auto exposed = [&] {
            const float tone = surface_tone(sawn, splitting.walls.wavelength, laying.rise.value / splitting.walls.amplitude, cut.kind.porosity);
            return with<&material_constituent::color>(body, packed_float3(tinted(float3(body.color), float3(tone))));
        };
        const material_constituent face_body = splitting.active() && cut.kind.porosity > 0.0F ? exposed() : body;
        const Surface_state formed = at.above.over(face_body, 1.0F, laying).laid(sawn, vein ? uint(material_rock_minerals) : texture.dominant());
        return formed.with<&Surface_state::pores,
            &Surface_state::pore_depth,
            &Surface_state::local_visibility,
            &Surface_state::element,
            &Surface_state::body_hardness,
            &Surface_state::constituent_cleavage,
            &Surface_state::flakes>(mix(texture.fine, 1.0F, texture.pores) * shown,
            safe_div(texture.depth, texture.pores),
            sawn.local_visibility * (1.0F - texture.obscured * shown.value),
            vein        ? sawn.element
            : laminated ? branch(at.element, cut.layers.lamina.key)
            : parted    ? branch(at.element, bed.key)
                        : at.element,
            moments.x * sound * sound,
            vein || embedded || cut.grain.seen <= 0.0F ? Dual<2>() : along(dot(cut.grain.travel, cut.grain.pole), block) * -splits_along,
            formed.flakes.added(graphics::shading::Flakes::of(metal::dot(texture.parts, facets) * polished * shown.value, body.roughness)));
    });
}

[[gnu::always_inline]] inline auto material_rock::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state cut = slabs(held);
    const Surface_state sawn = thickness > 0.0F ? cut.with<&Surface_state::surface>(with<&shading_surface_properties::thickness>(cut.surface, thickness)) : cut;
    const Rock_place at = veined(motions, veins, sawn, stain.vein);
    return at.above.open() ? beneath(at, sawn) : at.above.laid(sawn, uint(material_rock_minerals));
}

#endif
