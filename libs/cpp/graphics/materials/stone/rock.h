#pragma once

#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/layouts/matching.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/crystals.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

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
    float kerf PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Share of that depth the saw turned to dust. The two faces of one cut lie this far apart") USUAL(0.004F, 0.012F);
    packed_float3 place PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Place of the first slab in its quarry");
#ifdef __METAL_VERSION__
    auto row() const -> float2 { return float2(match == material_match_box || match == material_match_book ? 2.0F : 1.0F, match == material_match_box ? 2.0F : 1.0F); }

    auto spacings() const -> metal::array<Pattern_steps, 1> { return {{grid_steps(row() * float2(extent))}}; }
#endif
    STAGE
} material_slabs;

typedef struct SUBJECT(pattern) material_vein {
    material_fractures fractures;
    material_grain grain MEANING("Crystals of its filling, long ones standing across the set, of size 0 where they are too fine to tell apart");
    uint32_t after PARAMETER(parameter_unit_one, 0, 65536, "Motions of the rock that were over when it opened, the later ones carrying it along") USUAL(0, 3);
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
    material_roughness outline MEANING("Wander of its outline, worn inward");
    float wall PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Thickness of a hollow body's wall over half its breadth, 0 for a solid one") USUAL(0.0F, 0.4F);
    float broken PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the body broken off across its thickness, half of a shell leaving a valve");
    uint32_t ribs PARAMETER(parameter_unit_one, 0, 96, "Ribs radiating on its outer wall");
    float rib_depth PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Height of those ribs over half the breadth");
    float fading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of half its breadth over which the border fades into the rock, 0 for a sharp one") USUAL(0.0F, 0.8F);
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

    auto met(const struct Surface_location at, const float volume, const uint field) const -> struct Packed;
    auto cut(const struct Surface_location at, const float content, const float crowding, const uint field) const -> struct Rock_body;
    auto parted(const struct Strata_point at, const struct Surface_location block, const uint field) const -> struct Strata_point;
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
    material_vein_rows veins MEANING("Generations of cracks and veins, oldest first, each crossing and shifting what is older. One whose network arrests ends on the older ones that part the rock");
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
    auto beneath(const struct Rock_place& at, const Surface_state& sawn) const -> Surface_state;
#endif
} material_rock;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/flakes.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

struct Rock_place {
    Surface_location stock MEANING("Place in the rock before anything younger moved it");
    Dual<2> strain;
    uint element MEANING("Fragment, or the slab or stone it was cut into");
    Constituent_stack above MEANING("What the younger veins already show");
};

struct Rock_body {
    Dual<2> area MEANING("Share of the pixel inside its outline, the wall alone of a hollow one");
    Dual<2> opened MEANING("Share within its lining");
    Dual<2> sunk MEANING("Mean meters it leaves empty below the face");
    float fines MEANING("Share of bodies too fine for the pixel");
};

struct Mineral_fraction {
    Dual<2> share;
    float segregation;

    static auto of(const Dual<2> mean, const Dual<2> lead, const Dual<2> unseen, const float spread) -> Mineral_fraction;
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

    static auto of(const Mineral_fraction a, const Mineral_fraction b, const Mineral_fraction c, const float4 levels) -> Rock_texture;

    auto taken(const uint named, const Dual<2> share) const -> Rock_texture {
        const float4 replacing = float4(uint4(0U, 1U, 2U, 3U) == metal::subsat(named, 1U));
        return with<&Rock_texture::parts, &Rock_texture::rise>(*this, metal::mix(parts, replacing, share.value), mix(rise, metal::dot(levels, replacing), share));
    }

    auto opened(const Dual<2> share, const Dual<2> hole) const -> Rock_texture {
        return with<&Rock_texture::depth, &Rock_texture::pores, &Rock_texture::wall_power>(*this, max(depth, hole), mix(pores, 1.0F, share), metal::mix(wall_power, 1.0F, share.value));
    }

    auto dominant() const -> uint { return uint(highest_lane(parts)); }

    auto crystallized(const Grain_sample lump, const float purity) const -> Rock_texture;

    auto holding(const material_inclusion& kind, const Rock_body body) const -> Rock_texture;
};

struct Bed_reading {
    Stratigraphy_sample layers;
    material_stratum kind;
    uint index MEANING("Place of that kind in the list");
    Grain_sample grain;
    Rock_texture texture;
    Dual<2> fine MEANING("Share in pores too fine to see");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SLABS]

[[gnu::always_inline]] inline auto material_slabs::operator()(const Surface_state held) const -> Surface_state {
    constexpr float quarry = 32.0F;
    const Lattice_repeat lattice = Lattice_repeat::fitted(held.period, float2(extent), row());
    const float2 point = held.stock.point.xy;
    const bool2 cut = lattice.pitch > 0.0F;
    const float2 at = safe_div(point, lattice.pitch);
    const float2 cell = metal::floor(at);
    const float2 inside = at - cell - 0.5F;
    const float2 page = lattice.wrapped(cell);

    const bool parted = metal::any(cut) && match != material_match_continuous;
    const Matched_piece piece = Matched_piece::of(match, page.yx, leaves);
    const float2 facing = parted ? piece.facing.yx : float2(1.0F);
    const float2 local = metal::select(point, facing * inside * lattice.pitch, cut && parted);
    const int number = match == material_match_box ? 0 : int(page.y);
    const float3 start = parted ? quarry * unit_draws(int4(int2(piece.block), number, 0), held.element).xyz : float3(0.0F);
    const float side = facing.x * facing.y;
    const float depth = parted ? piece.depth(feed, kerf, side) : 0.0F;

    const metal::float3x3 block = turned(float3(0.0F, 0.0F, 1.0F), strike) * turned(float3(1.0F, 0.0F, 0.0F), dip) * turned(float3(0.0F, 0.0F, 1.0F), turn);
    const auto carried = [&](const float3 step) { return block * float3(facing * step.xy, side * step.z); };
    const float2 border = lattice.pitch * (0.5F - metal::abs(inside));
    const bool across = !cut.y || (cut.x && border.x < border.y);
    const float2 way = float2(across, !across) * metal::sign(inside);
    const Dual<2> edge(-(across ? border.x : border.y), float2(metal::dot(way, held.stock.dx.xy), metal::dot(way, held.stock.dy.xy)));
    return held.with<&Surface_state::stock, &Surface_state::edge, &Surface_state::element>(
        Surface_location{block * (float3(local, side * held.stock.point.z - depth) + start) + float3(place), carried(held.stock.dx), carried(held.stock.dy), held.stock.outward},
        metal::any(cut) ? max(edge, held.edge) : held.edge,
        metal::any(cut) ? hashed(int4(int2(page), 0, 0), held.element).x : held.element);
}

// --- [VEINS]

[[gnu::always_inline]] static inline auto veined(const material_flow_rows motions, const material_vein_rows veins, const Surface_state& sawn) -> Rock_place {
    constexpr uint spar = 40U;

    struct Descent {
        Rock_place place;
        uint motions;
    };

    const auto restored = [&](const Descent& at, const uint after) {
        return fold(Steps<field_rows_limit>(metal::subsat(at.motions, after)), at, [&](const uint, const Descent& later) {
            const uint motion = later.motions - 1U;
            const auto unmoved = [&] {
                const Flowed before = motions.first[motion].restored(later.place.stock);
                return with<&Rock_place::stock, &Rock_place::strain>(later.place, before.stock, later.place.strain + before.strain);
            };
            return Descent{motions.first[motion].active() ? unmoved() : later.place, motion};
        });
    };
    const auto parted = [&](const Descent& at, const uint generation) {
        return fold(Steps<field_rows_limit>(generation), Surface_pieces{}, [&](const uint older, const Surface_pieces held) {
            const auto& vein = veins.first[older];
            const auto cut = [&] { return with<&Surface_piece::depth>(fractures(vein.fractures, restored(at, vein.after).place.stock).shape, 0.0F); };
            return vein.fractures.network.divides() ? held.parted(cut()) : held;
        });
    };
    const Descent oldest = fold(
        Steps<field_rows_limit>(veins.count),
        Descent{{sawn.stock, sawn.strain.field(), sawn.element, {.light = {.thickness = sawn.surface.thickness}}}, motions.count},
        [&](const uint age, const Descent& younger) {
            const uint generation = veins.count - 1U - age;
            const auto& vein = veins.first[generation];
            const auto& set = vein.fractures;
            const auto crossed = [&] {
                const Descent at = restored(younger, vein.after);
                const Surface_location stock = at.place.stock;
                const Surface_pieces pieces = set.network.arrest > 0.0F ? parted(at, generation) : Surface_pieces{};
                const Fractured found = fractures(set, with<&Fracture_ground::pieces>(Fracture_ground(stock), pieces));
                const Filled laid = filled(set, found);
                const Constituent_stack bordered = at.place.above.over(laid.residue, laid.margin, {.rise = laid.edged});
                const auto sparry = [&] {
                    const Grain_sample lump = vein.grain(Strata_point::framed(set.network.attitude, stock), branch(set.network.seed, spar));
                    return bordered.over(
                        grained(vein.grain, lump, laid.body), laid.share, {.rise = laid.crest + lump.relief(), .edge = lump.edge, .breadth = vein.grain.size, .opacity = laid.opacity});
                };
                const Constituent_stack above = vein.grain.size > 0.0F && laid.share.value > 0.0F ? sparry() : bordered.over(laid.body, laid.share, {.rise = laid.crest, .opacity = laid.opacity});
                return Descent{{found.stock, at.place.strain, set.network.divides() ? found.piece : at.place.element, above.stained(laid.kept)}, at.motions};
            };
            return set.network.active() ? crossed() : younger;
        },
        [](const Descent& at) { return at.place.above.open(); });
    return oldest.place.above.open() ? restored(oldest, 0U).place : oldest.place;
}

// --- [MINERALS]

inline auto Mineral_fraction::of(const Dual<2> mean, const Dual<2> lead, const Dual<2> unseen, const float spread) -> Mineral_fraction {
    const auto swung = [&] {
        const Dual<2> level = normal_quantile(mean);
        const float rate = mean.value * (1.0F - mean.value) / normal_density(level.value);
        const Dual<2> hidden = unseen * (rate * rate);
        const Dual<2> reached = (level * metal::sqrt(1.0F + spread * rate * rate) + lead * rate) / sqrt(1.0F + hidden);
        return Mineral_fraction{normal_survival(-reached), M_2_PI_F * metal::asin(hidden.value / (1.0F + hidden.value))};
    };
    return mean.value > 0.0F && mean.value < 1.0F && spread > FLT_EPSILON ? swung() : Mineral_fraction{min(1.0F, mean), 0.0F};
}

inline auto Rock_texture::of(const Mineral_fraction a, const Mineral_fraction b, const Mineral_fraction c, const float4 levels) -> Rock_texture {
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

inline auto Rock_texture::crystallized(const Grain_sample lump, const float purity) const -> Rock_texture {
    const float3 upper(parts.y, parts.y + parts.z, parts.y + parts.z + parts.w);
    const auto selected = [&](const float draw) { return metal::select(float4(0.0F), float4(1.0F), draw >= float4(upper.z, 0.0F, upper.xy) && draw < float4(INFINITY, upper)); };
    const float4 offset = (levels - rise.value) * purity;
    const auto height = [&](const float4 draw) { return purity * (metal::dot(selected(draw.x), levels) - rise.without_unresolved_variance()); };
    const Dual<2> relief = lump.relief(metal::dot(parts, offset * offset), height);
    const float4 found = metal::mix(selected(lump.own.x), selected(lump.other.x), lump.beyond.value);
    return with<&Rock_texture::parts, &Rock_texture::rise>(*this, metal::mix(parts, found, purity * lump.seen), rise + relief);
}

inline auto Rock_texture::holding(const material_inclusion& kind, const Rock_body body) const -> Rock_texture {
    const float flatness = kind.bodies.shape.flatness * kind.bodies.shape.flatness;
    return with<&Rock_texture::depth, &Rock_texture::pores, &Rock_texture::wall_power, &Rock_texture::obscured>(taken(kind.mineral, body.area * kind.concentration),
        depth * (1.0F - body.area * (1.0F - kind.openness)) + body.sunk * kind.openness,
        pores * (1.0F - body.area) + body.opened * kind.openness,
        metal::mix(wall_power, kind.openness * roughness_variance(kind.roughness), body.area.value),
        obscured * (1.0F - body.area.value) + body.fines * kind.openness * flatness / (1.0F + flatness));
}

// --- [INCLUSIONS]

static inline auto lying(const Strata_point at, const float stretch) -> Surface_location {
    const metal::float3x3 upright(float3(1.0F, 0.0F, 0.0F), float3(0.0F, 0.0F, 1.0F), float3(0.0F, -1.0F, 0.0F));
    return (upright * at.location()) * float3(1.0F, 1.0F, 1.0F / metal::max(stretch, 1.0F));
}

inline auto material_inclusion::met(const Surface_location at, const float volume, const uint field) const -> Packed {
    const material_packing held = with<&material_packing::volume, &material_packing::seed>(bodies, volume, branch(field, bodies.seed));
    return held.met(at, {.settings = {.cut = bodies.grading.coarsest(), .hold = float(openness > 0.0F)}});
}

inline auto material_inclusion::cut(const Surface_location at, const float content, const float crowding, const uint field) const -> Rock_body {
    constexpr float fullest = 0.85F;
    const float volume = metal::min(bodies.volume * crowding, fullest);
    const float left = metal::min(content * bodies.volume / volume, 1.0F);
    const Packed packed = met(at, volume, field);
    const Aggregate_sample found = packed.front;
    const bool drawn = found.breadth < INFINITY;
    const float kept = drawn ? float(unit_draws(found.element, field).x < left) : left;
    const float radius = 0.5F * found.breadth;
    const auto figured = [&]() -> Dual_vector<2, 2> {
        const auto body = found.stock.coordinates();
        const auto worn = [&] { return max(outline(found.stock.shifted(found.origin), found.element) + outline.amplitude, 0.0F); };
        const auto ribbed = [&] {
            const Dual<2> flank = saturate(length(body[0], body[1]) / radius);
            const Dual<2> angle = turn(body[0], body[1]) * float(ribs);
            return squared(flank) * (0.5F + 0.5F * frequency_clamp(at.footprint() * float(ribs) / radius) * cospi(angle * 2.0F)) * (rib_depth * radius);
        };
        const Dual<2> rim = found.edge + (outline.active() ? worn() : Dual<2>()) + (ribs > 0U ? ribbed() : Dual<2>());
        const Dual<2> fracture = broken > 0.0F ? body[2] - radius * bodies.shape.flatness * (1.0F - 2.0F * broken) : Dual<2>(-INFINITY);
        const float blend = fading * radius;
        const auto within = [&](const Dual<2> edge) { return shape_coverage(max(edge, fracture) + 0.5F * blend, blend); };
        const Dual<2> whole = within(rim);
        const Dual<2> shell = wall > 0.0F ? whole - within(rim + wall * radius) : whole;
        const Dual<2> clear = safe_div(found.share + found.vacancy, shape_coverage(found.edge));
        return {{{shell * clear, (lining > 0.0F ? within(rim + lining) : shell) * clear}}};
    };
    const auto seen = drawn && kept > 0.0F ? figured() : Dual_vector<2, 2>{};
    const Dual<2> fine = packed.fines * left * (1.0F - seen[0]);
    return {seen[0] + fine, seen[1] + fine, found.relief * -kept, fine.value};
}

inline auto material_inclusion::parted(const Strata_point at, const Surface_location block, const uint field) const -> Strata_point {
    const Surface_location place = lying(at, stretch);
    const Aggregate_sample found = met(place, bodies.volume, field).front;
    const auto pressed = [&] {
        const Dual<2> near = saturate(1.0F - max(found.edge, 0.0F) / bodies.film) * -draping;
        const float3 middle = found.stock.point;
        const float2 across = middle * reciprocal_steps(found.stock);
        const float height = metal::max(stretch, 1.0F) * (metal::dot(across, float2(place.dx.z, place.dy.z)) + metal::dot(middle, found.stock.normal()) * place.normal().z);
        return with<&Strata_point::depth>(at, at.depth + Dual<3>(near.value * height, near.value * at.depth.slope + height * (reciprocal_steps(block) * near.slope)));
    };
    return found.edge.value < bodies.film ? pressed() : at;
}

// --- [BEDS]

[[gnu::always_inline]] inline auto material_rock::beneath(const Rock_place& at, const Surface_state& sawn) const -> Surface_state {
    enum Stream : uint { splits = 3U, crystals, clouds, wisps, floors, bushes, seams = 16U, bodies = 1U << 17U };

    const auto stream = [&](const uint index) { return branch(layering.seed, index); };
    const Surface_location block = at.stock;
    const float3 outward = block.normal();
    const Strata_point blank = Strata_point::framed(layering.attitude, block);
    const auto crusted = [&](const Strata_point held) { return growth.grown(layering.restored(held), stream(floors)); };
    const auto cleft = [&] {
        return splitting.split(
            blank,
            block,
            [&](const Strata_point held) {
                const Strata_point rock = crusted(held);
                return layering.laminated(rock, layering.bed(rock, Layer_grading{}), Layer_grading{});
            },
            stream(splits));
    };
    const Split_face face = splitting.active() ? cleft() : Split_face{.under = blank};
    const Dual<2> relief = splitting.active() ? along(face.relief, block) : Dual<2>();
    const Strata_point solid = face.under;
    const Strata_point point = crusted(solid);

    const Strata_point laid = fold(Steps<field_rows_limit>(inclusions.count), point, [&](const uint index, const Strata_point place) {
        const material_inclusion kind = inclusions.first[index];
        return kind.draping > 0.0F ? kind.parted(place, block, stream(bodies + index)) : place;
    });

    const Layer_grading bedding = Layer_grading::of(minerals[1].beds, minerals[2].beds, minerals[3].beds, porosity.beds);
    const Layer_grading lamination = Layer_grading::of(minerals[1].laminae, minerals[2].laminae, minerals[3].laminae, porosity.laminae);
    const float4 levels = lanes_of<material_rock_minerals, float>([&](const int index) { return minerals[index].rise; });
    const float4 gathering(minerals[1].gathering, minerals[2].gathering, minerals[3].gathering, porosity.gathering);
    const float2 swings = metal::select(float2(0.0F), float2(mottle.contrast, veils.contrast), float2(mottle.size, veils.size) > 0.0F);
    const float swinging = metal::length_squared(swings) + variety * variety;
    const Dual<2> strayed = (variety > 0.0F ? variety * normal_quantile(unit_draws(at.element, layering.seed).x) : 0.0F) + log(straining * at.strain.without_unresolved_variance() + 1.0F);

    const bool bedded = layering.beds.thickness > 0.0F;
    const auto stratum = [&](const uint index) { return index < strata.count ? material_stratum(strata.first[index]) : material_stratum{}; };
    const auto kind_of = [&](const uint key, const float drawn) {
        constexpr float sorting = 2.0F;
        constexpr float farthest = 4.0F;
        constexpr float unsorted = 1.26F;
        const auto likely = [&](const uint index) {
            const float usual = strata.first[index].thickness;
            const float apart = bedded && usual > 0.0F ? metal::min(metal::abs(metal::log(drawn / usual)) * sorting, farthest) : unsorted;
            return strata.first[index].share * metal::exp(-0.5F * apart * apart);
        };
        return strata.count > 1U ? row_drawn<&material_stratum::name>(strata, likely, [&](const uint name) { return unit_draws(key, name).x; }) : 0U;
    };
    const auto averaged = [&] {
        const float4 sum = fold(Steps<field_rows_limit>(strata.count), float4(0.0F), [&](const uint index, const float4 held) {
            return held + strata.first[index].share * float4(float3(strata.first[index].content), 1.0F);
        });
        return safe_div(sum.xyz, float3(sum.w));
    };
    const Dual<2> joint = stain.vein > 0U && stain.reach > 0.0F ? fractures(veins.first[stain.vein - 1U].fractures, sawn.stock, 1.0F, stain.reach).edge : Dual<2>(INFINITY);

    const auto beds_at = [&](const Strata_point place, const Strata_point rock, const float blur) {
        const bool shown = blur <= 0.0F;
        const auto softened = [&](const Strata_point held) {
            return with<&Strata_point::depth>(held, with<&Dual<3>::variance>(held.depth, held.depth.variance + blur * blur * metal::length_squared(held.depth.slope)));
        };
        const Layer bed = layering.bed(softened(place), bedding);
        const uint index = kind_of(bedded ? bed.key : at.element, bed.drawn.x);
        const material_stratum kind = stratum(index);
        const bool bushy = kind.growth.active();
        const Strata_point base = with<&Strata_point::depth, &Strata_point::origin>(place, bed.height, float3(place.origin.x, 0.0F, place.origin.z));
        const Strata_point within = bushy ? kind.growth.grown(base, branch(bed.key, bushes)) : place;
        const Grain_sample lump = shown ? kind.grain(bushy || growth.active() ? within : rock, branch(bushy ? bed.key : layering.seed, crystals)) : Grain_sample{};
        const Strata_point nucleus = shown ? within.displaced(lump.travel * (lump.seen * kind.purity)) : within;
        const Stratigraphy_sample layers = layering.laminated(softened(nucleus), bed, Layer_grading{lamination.contrast * kind.lamination, lamination.coherence}, bushy);

        const float3 own(kind.content);
        const float3 across = bedded && bed.inside.value < 1.0F ? float3(stratum(kind_of(bed.beside, bed.drawn.y)).content) : own;
        const float3 mean = bedded && bed.resolved.value < 1.0F ? averaged() : own;
        const Dual<2> inside = bed.inside.pulled_back(place.pixel);
        const Dual<2> seen = bed.resolved.pulled_back(place.pixel);
        const auto content = [&](const int lane) { return mean[lane] + ((own[lane] - across[lane]) * inside + (across[lane] - mean[lane])) * seen; };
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
        const Rock_texture seamed = fold(Steps<field_rows_limit>(partings.count), sorted, [&](const uint order, const Rock_texture held) {
            const material_parting parting = partings.first[order];
            const Seam_sample seam = parting.seam.laid(layers, stream(seams + order));
            const Rock_texture filled = held.taken(parting.mineral, seam.share * (1.0F - parting.openness));
            return parting.openness > 0.0F ? filled.opened(seam.share * parting.openness, seam.depth * (2.0F * parting.openness)) : filled;
        });
        const auto ringed = [&] {
            const Dual<2> fading = saturate((stain.reach - joint) * (4.0F / stain.reach));
            return seamed.taken(stain.mineral, stain.share * fading * (stain.rings.spacing > 0.0F ? stain.rings.settled(joint) : Dual<2>(1.0F)));
        };
        return Bed_reading{layers, kind, index, lump, joint.value < stain.reach ? ringed() : seamed, fraction(3, kind.porosity).share};
    };
    const auto bodied = [&](const Bed_reading& bed, const Strata_point place) {
        return fold(Steps<field_rows_limit>(inclusions.count), bed.texture, [&](const uint index, const Rock_texture rock) {
            const material_inclusion kind = inclusions.first[index];
            const bool draping = kind.draping > 0.0F;
            const float content = draping ? 1.0F : kind.content(bed.index) * bed.layers.bed.grade[3].value;
            const float crowding = draping ? 1.0F : kind.richest() * (1.0F + porosity.beds.contrast);
            return content * kind.bodies.volume > 0.0F ? rock.holding(kind, kind.cut(lying(place, kind.stretch), content, crowding, stream(bodies + index))) : rock;
        });
    };
    const float slab = sawn.surface.thickness;
    const auto matter = [&](const Bed_reading& found, const Rock_texture& rock) {
        const auto mixture = fold(Steps<material_rock_minerals>(), Constituent_mixture{.thickness = slab}, [&](const uint index, const Constituent_mixture held) {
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
    const float tight = 1.0F - cut.fine.value;
    const float power = polished * metal::mix(roughness_variance(light.roughness), 1.0F, cut.fine.value) + texture.wall_power;
    const material_constituent body = with<&material_constituent::roughness, &material_constituent::hardness>(light, variance_roughness(power), light.hardness * tight * tight);

    const float4 facets = lanes_of<material_rock_minerals, float>([&](const int index) { return safe_div(1.0F, minerals[index].flake * minerals[index].flake); });
    const float4 resistances = lanes_of<material_rock_minerals, float>([&](const int index) { return minerals[index].body.hardness; });
    const float3 held(cut.kind.content);
    const float4 whole(metal::max(1.0F - metal::dot(held, float3(1.0F)), 0.0F), held);
    const float2 moments(metal::dot(whole, resistances), metal::dot(whole, resistances * resistances));
    const float unsorted = metal::fdim(moments.y, moments.x * moments.x) * cut.kind.purity * (1.0F - cut.grain.seen * cut.grain.seen);

    const Layer bed = cut.layers.bed;
    const bool parted = bedded && bed.resolved.value > 0.0F;
    const bool laminated = layering.laminae.thickness > 0.0F && cut.layers.lamina.resolved.value > 0.0F;
    const auto weathered = [&] {
        const Dual<3> inside = bed.thickness.value > 0.0F ? saturate(2.0F * bed.contact / bed.thickness) : Dual<3>();
        return along((squared(1.0F - inside) - 1.0F) * (recession * bed.resolved * unit_draws(int2(1, 0), bed.key).x), block);
    };
    const Constituent_face laying{
        .rise = relief + (recession > 0.0F && parted ? weathered() : Dual<2>()) - texture.depth + texture.rise,
        .edge = cut.grain.edge,
        .breadth = cut.kind.grain.size > 0.0F ? cut.kind.grain.size : INFINITY,
        .hardness = with<&Dual<2>::variance>(Dual<2>(body.hardness), unsorted)
    };
    const Dual<2> shown = at.above.exposed;
    const bool vein = at.above.shown() < 0.5F;
    const float splits_along = metal::copysign(1.0F, metal::dot(cut.grain.pole, outward));
    const Surface_state formed = at.above.over(body, 1.0F, laying).laid(sawn, vein ? uint(material_rock_minerals) : texture.dominant());
    return formed.with<&Surface_state::pores,
        &Surface_state::pore_depth,
        &Surface_state::local_visibility,
        &Surface_state::element,
        &Surface_state::body_hardness,
        &Surface_state::constituent_cleavage,
        &Surface_state::flakes>(mix(cut.fine, 1.0F, texture.pores) * shown,
        safe_div(texture.depth, texture.pores),
        sawn.local_visibility * (1.0F - texture.obscured * shown.value),
        vein        ? sawn.element
        : laminated ? branch(at.element, cut.layers.lamina.key)
        : parted    ? branch(at.element, bed.key)
                    : at.element,
        moments.x,
        vein || cut.grain.seen <= 0.0F ? Dual<2>() : along(dot(cut.grain.travel, cut.grain.pole), block) * -splits_along,
        formed.flakes.added(shading::Flakes::of(metal::dot(texture.parts, facets) * polished * shown.value, body.roughness)));
}

inline auto material_rock::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state cut = slabs(held);
    const Surface_state sawn = thickness > 0.0F ? cut.with<&Surface_state::surface>(with<&metal_surface_properties::thickness>(cut.surface, thickness)) : cut;
    const Rock_place at = veined(motions, veins, sawn);
    return at.above.open() ? beneath(at, sawn) : at.above.laid(sawn, uint(material_rock_minerals));
}

#endif
