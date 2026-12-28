#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/crystals.h"
#include "graphics/materials/structure/flow.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/materials/structure/splitting.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "slabs.h"
#include "veins.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_rock_minerals = 4, material_banded_inclusions = 3, material_inclusion_scales = 8, material_banded_bodies = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_rock_mineral {
    material_constituent body MEANING("Substance it is");
    float rise PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Height it stands above the others on a worn face") USUAL(-0.0002F, 0.0002F);
    float gathering PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of the clouds' contrast it follows, minerals of one sign gathering together and those of the other keeping apart");
    material_variation beds MEANING("Change of its content from bed to bed");
    material_variation laminae MEANING("Change of its content from lamina to lamina");
    float flake PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Width of its flakes that mirror light one at a time, 0 for a mineral without them") USUAL(0.0F, 0.003F);
} material_rock_mineral;

typedef struct material_porosity {
    float gathering PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of the clouds' contrast the pores follow");
    material_variation beds MEANING("Change of the pores from bed to bed");
    material_variation laminae MEANING("Change of the pores from lamina to lamina");
} material_porosity;

typedef struct material_stratum {
    uint32_t name WORD("Name of the kind, as crust, shrub or mud. Its beds stay where they are when the list is reordered");
    float share PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Part of the rock its beds take against the other kinds") SHARE("beds");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Usual thickness of its beds, which it takes from the rhythm of the rock, 0 for beds of any thickness") USUAL(0.002F, 0.3F);
    packed_float3 content PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Volume shares of the second, third and fourth mineral, the first taking what they leave");
    float lamination PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Contrast of its laminae over the one its minerals state, 0 for a bed without them");
    material_accretion growth MEANING("Crusts, bushes or domes that grew up from its base");
    material_grain grain MEANING("Crystals or grains that make it up");
    float purity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those crystals holding one mineral, the rest being too fine to tell apart");
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it in pores too fine to see, which take no polish and drink water") USUAL(0.0F, 0.25F);
    packed_float3 bodies PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Content of each inclusion over the one it states");
} material_stratum;

ROWS(material_stratum);

typedef struct material_parting {
    material_seam seam;
    float openness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it left empty, a slit along the bed at 1 and a solid deposit at 0");
    uint32_t mineral ENTRY("minerals", "Mineral that fills it");
} material_parting;

ROWS(material_parting);

typedef struct material_inclusion {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the largest sites through the layers, 0 for none") USUAL(0.002F, 0.05F);
    float elongation PARAMETER(parameter_unit_one, 0.02F, 30.0F, "Length of an inclusion along the layers over its height");
    float size PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of the largest inclusion over the spacing");
    float occupancy PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Share of the sites taken in a layer of mean porosity");
    float gathering PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Octaves the share of taken sites swings by between places, 0 sowing them evenly") USUAL(0.0F, 4.0F);
    float cluster PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Sites across one gathering, whose bodies also lean alike") USUAL(4.0F, 16.0F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Depth of the irregular outline over the height");
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn out of the layers");
    float alignment PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that turn neighbors hold in common");
    float draping PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Layers cut off by the body at 0, laid and pressed around it at 1");
    float rim PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Crust of its mineral around the body");
    float shell PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Thickness of a hollow body's wall over its half height, 0 for a solid one") USUAL(0.0F, 0.4F);
    uint32_t ribs PARAMETER(parameter_unit_one, 0, 96, "Ribs radiating on the shell's outer wall");
    float rib_depth PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Height of the shell ribs over its half height");
    float opening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the body broken off across its height, half of a shell leaving a valve");
    float openness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth left empty, 1 being a pore and 0 a solid clast");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a wall no abrasive reaches");
    float concentration PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of an inclusion its mineral takes, the layers showing through the rest");
    uint32_t scales PARAMETER(parameter_unit_one, 0, material_inclusion_scales, "Generations, each half the size of the last, the kinds of a rock sharing one budget");
    uint32_t mineral ENTRY("minerals", "Mineral that lines a pore or makes a clast, the first where none is named");
} material_inclusion;

typedef struct material_ring_stain {
    material_rings rings;
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance the water soaked in from its joint, 0 for a rock it never stained") USUAL(0.0F, 0.5F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the rock the mineral takes at the rim of a ring");
    uint32_t vein PARAMETER(parameter_unit_one, 0, material_vein_generations, "Generation of veins whose joints let the water in, counted from 1");
    uint32_t mineral ENTRY("minerals", "Mineral that settled out of it");
} material_ring_stain;

typedef struct ROLE(substance, 1.0F) material_banded_stone {
    material_slabs slabs;
    material_flow motions MEANING("Motions of the rock after its layers formed, oldest first")[material_rock_motions];
    material_vein veins MEANING("Healed cracks and veins, oldest first, each shifting what is older")[material_vein_generations];
    material_layering layering MEANING("Beds and laminae, and the folds they lie in");
    material_accretion growth MEANING("Crusts that grew outward from a rough floor, with the beds and laminae following them");
    material_rock_mineral minerals MEANING("Minerals of the rock, the first taking what the others leave")[material_rock_minerals];
    material_cloud mottle MEANING("Clouds in which the minerals and the pores gather within a layer");
    material_porosity porosity;
    material_stratum_rows strata MEANING("Kinds of bed, one of them drawn for each bed");
    material_parting_rows partings MEANING("Seams on the contacts between layers: clay, stylolites, lenses of a stiffer layer, open slits");
    material_inclusion inclusions MEANING("Pores, clasts, shells and grains older than the layers around them")[material_banded_inclusions];
    material_ring_stain stain MEANING("Rings a mineral settled in as water soaked the rock from its joints, across the layers");
    material_splitting splitting MEANING("Break where the block is split along its layers, none where it is sawn");
    float recession PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth weather hollows the softest bed out between its neighbors, 0 for a fresh face") USUAL(0.0F, 0.05F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Thickness of a slab light can pass, 0 for opaque stock") USUAL(0.0F, 0.03F);
    packed_float3 quarry PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Place of the block in its quarry");
    STAGE
#ifdef __METAL_VERSION__
    auto read(const struct Rock_place& at, const Dual<2> joint) const -> struct Rock_reading;
#endif
} material_banded_stone;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

struct Rock_texture {
    float4 parts;
    float segregation;
    float4 levels;
    Dual<2> rise;
    Dual<2> depth;
    Dual<2> pores;
    float wall_power;
    float obscured;

    auto taken(const uint named, const Dual<2> share) const -> Rock_texture {
        const float4 replacing = float4(uint4(0U, 1U, 2U, 3U) == metal::subsat(named, 1U));
        return with<&Rock_texture::parts, &Rock_texture::rise>(*this, metal::mix(parts, replacing, share.value), mix(rise, metal::dot(levels, replacing), share));
    }

    auto opened(const Dual<2> share, const Dual<2> hole) const -> Rock_texture {
        return with<&Rock_texture::depth, &Rock_texture::pores, &Rock_texture::wall_power>(*this, max(depth, hole), mix(pores, 1.0F, share), metal::mix(wall_power, 1.0F, share.value));
    }

    auto dominant() const -> uint {
        return fold(Steps<material_rock_minerals>(), 0U, [&](const uint index, const uint most) { return parts[index] > parts[most] ? index : most; });
    }
};

struct Rock_reading {
    material_constituent body;
    Dual<2> relief;
    Dual<2> pores;
    Dual<2> pore_depth;
    float obscured;
    float flakes MEANING("Facets per square meter that mirror light one at a time");
    uint constituent;
    uint element;
    Dual<2> edge MEANING("Meters to the border of the crystal in view, negative inside");
    Dual<2> cleavage MEANING("Meters to the plane it splits along");
    float breadth;
    float2 hardness MEANING("Mean over the bed, and the variance a pixel hides");
};

struct Bed_reading {
    Stratigraphy_sample layers;
    material_stratum kind;
    Grain_sample grain;
    Rock_texture texture;
    Dual<2> fine MEANING("Share in pores too fine to see");
};

struct Inclusion_sample {
    Dual_vector<3, 3> local;
    Dual<3> radius_squared;
    Dual<3> fade;
    uint stream;

    auto level(const float elongation) const -> Dual<3> { return length(local * (1.0F / float3(elongation, 1.0F, elongation))); }
};

struct Inclusion_population {
    material_inclusion kind;
    float breadth;
    Dual<3> lean;
    Dual<3> taken;
    Dual<3> share;
    Dual<3> mean_depth;
    float obscured;
    metal::float2x2 slopes;
    uint field;
    uint count;
    Inclusion_sample first = {};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MIXTURES]

static inline auto mix_minerals(const material_rock_mineral* const minerals, const Rock_texture rock, const float segregation) -> material_constituent {
    const auto mixture =
        fold(Steps<material_rock_minerals>(), Constituent_mixture{}, [&](const uint index, const Constituent_mixture held) { return held.joined(minerals[index].body, rock.parts[index]); });
    return mixture.settled(segregation);
}

struct Mineral_fraction {
    Dual<2> share;
    float segregation;
};

static inline auto capped_lognormal_moments(const Dual<2> mean, const Dual<2> variance) -> Mineral_fraction {
    const auto capped = [&] {
        const float deviation = metal::sqrt(variance.value);
        const float limit = (0.5F * variance.value - metal::log(mean.value)) / deviation;
        const float full = normal_survival(limit);
        const float rate = normal_survival(deviation - limit);
        const float share = mean.value * rate + full;
        const float square = mean.value * mean.value * metal::exp(variance.value) * normal_survival(2.0F * deviation - limit) + full;
        const float density = metal::sqrt(0.5F * M_1_PI_F) * metal::exp(-0.5F * limit * limit);
        const float change = -0.5F * density / deviation;
        const float turning = (deviation - limit) / (2.0F * variance.value);
        const auto cross = Dual<2>::outer(mean.slope, variance.slope * (-density * turning / mean.value));
        const Dual<2> amount = mean.mapped(share, rate, safe_div(2.0F * change, mean.value * mean.value));
        const Dual<2> spread = variance.mapped(0.0F, change, -change * (0.5F / variance.value + limit * turning));
        const Dual<2> fraction = amount + spread;
        return Mineral_fraction{with<&Dual<2>::curvature>(fraction, fraction.curvature + cross + metal::transpose(cross)), metal::saturate(safe_div(square - share * share, share * (1.0F - share)))};
    };
    return mean.value > 0.0F && variance.value > FLT_EPSILON ? capped() : Mineral_fraction{min(1.0F, mean), 0.0F};
}

static inline auto resolve_mineral_fractions(const Mineral_fraction a, const Mineral_fraction b, const Mineral_fraction c, const float4 levels) -> Rock_texture {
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

static inline auto crystallized(const Rock_texture rock, const Grain_sample lump, const float purity) -> Rock_texture {
    const float3 upper(rock.parts.y, rock.parts.y + rock.parts.z, rock.parts.y + rock.parts.z + rock.parts.w);
    const auto selected = [&](const float draw) { return metal::select(float4(0.0F), float4(1.0F), draw >= float4(upper.z, 0.0F, upper.xy) && draw < float4(INFINITY, upper)); };
    const float4 offset = (rock.levels - rock.rise.value) * purity;
    const auto height = [&](const float4 draw) { return purity * (metal::dot(selected(draw.x), rock.levels) - rock.rise.without_unresolved_variance()); };
    const Dual<2> relief = lump.relief(metal::dot(rock.parts, offset * offset), height);
    const float4 found = metal::mix(selected(lump.own.x), selected(lump.other.x), lump.beyond.value);
    return with<&Rock_texture::parts, &Rock_texture::rise>(rock, metal::mix(rock.parts, found, purity * lump.seen), rock.rise + relief);
}

// --- [INCLUSIONS]

static inline auto gathered(const material_inclusion kind, const Strata_point at, const Dual<3> porosity, const uint field) -> Inclusion_population {
    const float2 extremes = metal::abs(bearing(metal::min(kind.tilt, M_PI_2_F)));
    const float breadth = extremes.x + kind.elongation * extremes.y;
    const float3 cell = kind.spacing * float3(kind.elongation, breadth, kind.elongation);
    const float sites = metal::max(kind.cluster, 1.0F);
    const auto common = [&](const uint lane, const float3 lengths) { return gradient_noise(branch(field, lane)).scaled(1.0F / (lengths * cell))(at.place()) * (1.0F / noise_deviation); };
    const auto crowd = [&] {
        const Dual<3> growth = common(1U, float3(sites, 1.0F, sites));
        return exp(M_LN2_F * kind.gathering * (growth - 0.5F * M_LN2_F * kind.gathering * metal::saturate(1.0F - growth.variance)));
    };
    const Dual<3> shared = kind.alignment > 0.0F && kind.tilt > 0.0F ? common(0U, float3(sites)) : 0.0F;
    const Dual<3> lean = kind.tilt * kind.alignment * min(1.0F, max(-1.0F, shared));
    const Dual<3> taken = kind.occupancy * porosity * (kind.gathering > 0.0F ? crowd() : 1.0F);
    const float inverse = 1.0F / metal::max(1.0F, taken.value);
    const float minimum_area = 1.0F - inverse;
    const float least = metal::sqrt(minimum_area);
    const float sum = 1.0F + least;
    const float occupied = metal::min(taken.value, 1.0F);
    const float square = inverse * inverse;
    const Dual<3> third_moment =
        taken.mapped(occupied * 0.4F * (least * (1.0F + minimum_area) + 1.0F / sum), square * (3.0F * least + (least + 2.0F) / (sum * sum)) / 5.0F, -1.5F * least * square * inverse);
    const Dual<3> fourth_moment = taken.mapped(occupied * (1.0F + minimum_area * (1.0F + minimum_area)) / 3.0F, square * (1.0F + 2.0F * minimum_area) / 3.0F, -2.0F * minimum_area * square * inverse);
    const float hollow = kind.shell > 0.0F ? 1.0F - kind.shell : 0.0F;
    const float whole = 1.0F - kind.opening * kind.opening * (3.0F - 2.0F * kind.opening);
    const float volume = (M_PI_F / 6.0F) * kind.size * kind.size * kind.size * (1.0F - hollow * hollow * hollow) * whole / breadth;
    const Dual<3> filled = third_moment * volume;
    const Dual<3> share = saturate(filled);
    const float depth = 0.5F * kind.openness;
    const float lengthwise = depth / kind.elongation;
    const auto walls = [&] {
        constexpr float mean_square_normal = 1.0F / 3.0F;
        const float slope = 2.0F * kind.openness;
        const float across = share.value * mean_square_normal * slope * slope;
        const float along_bed = across / (kind.elongation * kind.elongation);
        const float2 dip = bearing(lean.value);
        const Dual<2> normal = (at.along * dip.y + at.depth * dip.x).pulled_back(at.pixel);
        const Dual<2> tangent = (at.along * dip.x - at.depth * dip.y).pulled_back(at.pixel);
        return (hidden(normal, across) + hidden(tangent, along_bed) + hidden(at.strike.pulled_back(at.pixel), along_bed)).slope_covariance;
    };
    return {
        .kind = kind,
        .breadth = breadth,
        .lean = lean,
        .taken = taken.without_unresolved_variance(),
        .share = share,
        .mean_depth = (0.5F * kind.size * depth * volume) * fourth_moment / max(1.0F, filled),
        .obscured = 1.0F - metal::rsqrt((1.0F + depth * depth) * (1.0F + lengthwise * lengthwise)),
        .slopes = kind.openness > 0.0F ? walls() : metal::float2x2(0.0F),
        .field = field,
        .count = Steps<material_inclusion_scales>(kind.scales).count
    };
}

static inline auto embedded(const Inclusion_population population, const float height, const Strata_point at, const uint scale) -> Inclusion_sample {
    const material_inclusion kind = population.kind;
    const uint stream = branch(population.field, scale);
    const float3 cell = height * float3(kind.elongation, population.breadth, kind.elongation);
    const auto grid = at.place().scaled(1.0F / cell).branched(stream);
    const auto near = Cells<Euclidean_norm, 1U>{{}, 1.0F, 0.0F}(grid, at.lattice(cell));
    const float4 draw = unit_draws(near.first.cell, branch(stream, 1U));
    const Dual<3> turn = population.lean + kind.tilt * (1.0F - kind.alignment) * (2.0F * draw.z - 1.0F);
    const float heading = math_tau * (draw.y - metal::round(draw.y)) * (1.0F - kind.alignment);
    const float3 pole(metal::sin(heading), 0.0F, metal::cos(heading));
    const auto centered = Dual_vector<3, 3>::made([&](const int axis) { return grid.at[axis].mapped(-near.first.from[axis] * cell[axis], cell[axis]); });
    const auto tilted = [&] {
        const float2 dip = bearing(turn.value);
        const Dual<3> cosine = turn.mapped(dip.x, -dip.y, -dip.x);
        const Dual<3> sine = turn.mapped(dip.y, dip.x, -dip.y);
        const Dual<3> axial = dot(centered, pole) * (1.0F - cosine);
        return Dual_vector<3, 3>::made([&](const int axis) {
            const int next = (axis + 1) % 3;
            const int last = (axis + 2) % 3;
            return centered[axis] * cosine + pole[axis] * axial + (pole[next] * centered[last] - pole[last] * centered[next]) * sine;
        });
    };
    const auto grown = [&] {
        const float limit = near.radius().value;
        const Dual<3> area = (population.taken - draw.x) / population.taken;
        return height * height * min(0.25F * kind.size * kind.size * area, limit * limit);
    };
    return {
        .local = kind.tilt > 0.0F ? tilted() : centered,
        .radius_squared = population.taken.value > draw.x ? grown() : Dual<3>(),
        .fade = kind.draping > 0.0F && population.taken.value > draw.x ? saturate(2.0F * near.lifted(near.nearest_wall().gap)) : Dual<3>(),
        .stream = kind.alignment > 0.0F ? branch(stream, near.identity()) : stream
    };
}

static inline auto draped(const material_inclusion kind, const Strata_point at, const Inclusion_sample body) -> Strata_point {
    const auto squeezed = [&] {
        const Dual<3> distance = squared(body.level(kind.elongation));
        const Dual<3> weight = distance.value > body.radius_squared.value ? body.radius_squared / distance : Dual<3>(1.0F);
        const Dual<3> squeeze = body.local[1] * weight * (-kind.draping * body.fade);
        return with<&Strata_point::depth>(at, at.depth + squeeze);
    };
    return body.radius_squared.value > 0.0F ? squeezed() : at;
}

static inline auto included(const Rock_texture host, const Inclusion_population population, const uint scale, const Strata_point at, const Dual<2> pixel, const float open) -> Rock_texture {
    const material_inclusion kind = population.kind;
    const float height = kind.spacing * metal::exp2(-float(scale));
    const Dual<2> seen = frequency_clamp(pixel / (kind.size * height));
    const Dual<2> hidden = 1.0F - seen;
    const Dual<2> beyond = hidden.value > 0.0F ? population.share.pulled_back(at.pixel) * hidden : Dual<2>();
    const auto recessed = [&] {
        const auto slopes = population.slopes * (open * hidden.value * (1.0F + seen.value));
        return hidden * (open * height) * population.mean_depth.pulled_back(at.pixel) + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, slopes);
    };
    const Dual<2> unseen = hidden.value * open * kind.openness > 0.0F ? recessed() : Dual<2>();
    const auto held = [&](const Dual<2> covered, const Dual<2> rim, const Dual<2> hole) {
        const Dual<2> solid = covered * (1.0F - kind.openness);
        return with<&Rock_texture::depth, &Rock_texture::pores, &Rock_texture::wall_power, &Rock_texture::obscured>(host.taken(kind.mineral, (rim + solid) * kind.concentration),
            max(host.depth * (1.0F - solid), hole) + unseen,
            mix(host.pores, kind.openness, covered),
            metal::mix(host.wall_power, kind.openness * roughness_variance(kind.roughness), covered.value),
            host.obscured * (1.0F - covered.value) + beyond.value * population.obscured);
    };
    const auto resolved = [&] {
        const Inclusion_sample found = scale == 0U && kind.draping > 0.0F ? population.first : embedded(population, height, at, scale);
        const auto opened = [&] {
            const Dual<3> radius = sqrt(found.radius_squared);
            const auto irregular = [&] {
                const float span = metal::mix(1.0F, kind.elongation, kind.alignment);
                const auto place = kind.alignment > 0.0F ? at.place().moved(found.local) : at.place();
                const auto scaled = place.moved(place.at * (1.0F / radius)).scaled(1.0F / float3(span, 1.0F, span));
                return gradient_noise(branch(found.stream, 2U))(scaled) * (kind.raggedness * radius);
            };
            const Dual<3> ragged = kind.raggedness > 0.0F ? irregular() : Dual<3>();
            const auto ribbed = [&] {
                const Dual<3> angle = turn(found.local[0], found.local[2]);
                const Dual<3> contrast = frequency_clamp(at.blur(angle) * float(kind.ribs));
                const Dual<3> flank = saturate(length(found.local[0], found.local[2]) / (radius * kind.elongation));
                return squared(flank) * (0.5F + 0.5F * contrast * cospi(angle * (2.0F * float(kind.ribs)))) * (kind.rib_depth * radius);
            };
            const Dual<3> body = found.level(kind.elongation) + ragged - radius - (kind.ribs > 0U && kind.rib_depth > 0.0F ? ribbed() : Dual<3>());
            const Dual<3> inside = body + kind.shell * radius;
            const Dual<3> fracture = kind.opening > 0.0F ? found.local[1] - radius * (1.0F - 2.0F * kind.opening) : Dual<3>(-INFINITY);
            const auto section = [&](const float rim) {
                const Dual<2> outside = shape_coverage(max(body - rim, fracture).pulled_back(at.pixel));
                const Dual<2> hollow = kind.shell > 0.0F ? shape_coverage(max(inside + rim, fracture).pulled_back(at.pixel)) : Dual<2>();
                return max(outside - hollow, 0.0F);
            };
            const auto hollowed = [&] {
                const Dual<2> wall = max(kind.shell > 0.0F ? max(body, -inside) : body, fracture).pulled_back(at.pixel);
                return max(-wall, 0.0F) * (2.0F * kind.openness * seen);
            };
            const Dual<2> covered = section(0.0F);
            const Dual<2> rim = kind.rim > 0.0F ? seen * max(section(kind.rim) - covered, 0.0F) : Dual<2>();
            return held(beyond + seen * covered, rim, kind.openness > 0.0F ? hollowed() : Dual<2>());
        };
        return found.radius_squared.value > 0.0F ? opened() : held(beyond, 0.0F, 0.0F);
    };
    return seen.value > 0.0F ? resolved() : held(beyond, 0.0F, 0.0F);
}

// --- [BEDS]

inline auto material_banded_stone::read(const Rock_place& at, const Dual<2> joint) const -> Rock_reading {
    enum Stream : uint { splits = material_fold_generations, crystals, clouds, floors, bushes, seams = 16U, bodies = 32U };

    const auto stream = [&](const uint index) { return branch(layering.seed, index); };
    const Surface_location block = at.stock;
    const float3 outward = block.normal();
    const Strata_point blank = undeformed(layering, block, float3(quarry));
    const auto crusted = [&](const Strata_point held) { return growth.grown(restored(layering, held), stream(floors)); };
    const auto cleft = [&] {
        return splitting.split(
            blank,
            block,
            [&](const Strata_point held) {
                const Strata_point rock = crusted(held);
                return layering.laminated(rock, layering.bed(rock, Layer_grading{}), Layer_grading{});
            },
            stream(splits),
            float3(quarry));
    };
    const Split_face face = splitting.active() ? cleft() : Split_face{.under = blank};
    const Dual<2> relief = splitting.active() ? along(face.relief, block) : Dual<2>();
    const Strata_point solid = face.under;
    const Strata_point point = crusted(solid);

    const auto present = [&](const material_inclusion kind) { return kind.scales > 0U && kind.spacing * kind.size * kind.elongation * kind.occupancy > 0.0F; };
    const auto draping = [&](const uint index, const Strata_point place) {
        const auto kind = inclusions[index];
        const auto formed = [&] {
            const Inclusion_population population = gathered(kind, place, 1.0F, stream(bodies + index));
            return with<&Inclusion_population::first>(population, embedded(population, kind.spacing, place, 0U));
        };
        return kind.draping > 0.0F && present(kind) ? formed() : Inclusion_population{};
    };
    const auto around = collected<material_banded_inclusions>([&](const uint index) { return draping(index, point); });
    const Strata_point laid = fold(Steps<material_banded_inclusions>(), point, [&](const uint index, const Strata_point place) {
        const auto body = place.depth.value == point.depth.value ? around[index].first : draping(index, place).first;
        return draped(inclusions[index], place, body);
    });

    const Layer_grading bedding = Layer_grading::of(minerals[1].beds, minerals[2].beds, minerals[3].beds, porosity.beds);
    const Layer_grading lamination = Layer_grading::of(minerals[1].laminae, minerals[2].laminae, minerals[3].laminae, porosity.laminae);
    const float4 levels = lanes_of<material_rock_minerals, float>([&](const int index) { return minerals[index].rise; });
    const float4 gathering = (mottle.size > 0.0F ? mottle.contrast : 0.0F) * float4(minerals[1].gathering, minerals[2].gathering, minerals[3].gathering, porosity.gathering);
    const bool bedded = layering.beds.thickness > 0.0F && strata.count > 1U;
    const auto stratum = [&](const uint index) { return index < strata.count ? material_stratum(strata.first[index]) : material_stratum{}; };
    const auto kind_of = [&](const uint key, const float drawn) {
        constexpr float sorting = 2.0F;
        constexpr float farthest = 4.0F;
        constexpr float unsorted = 1.26F;
        const auto likely = [&](const uint index) {
            const material_stratum kind = strata.first[index];
            const float apart = kind.thickness > 0.0F ? metal::min(metal::abs(metal::log(drawn / kind.thickness)) * sorting, farthest) : unsorted;
            return kind.share * metal::exp(-0.5F * apart * apart);
        };
        return bedded ? row_drawn<&material_stratum::name>(strata, likely, [&](const uint name) { return unit_draws(key, name).x; }) : 0U;
    };
    const auto averaged = [&] {
        const float4 sum = fold(Steps<field_rows_limit>(strata.count), float4(0.0F), [&](const uint index, const float4 held) {
            const material_stratum kind = strata.first[index];
            return held + kind.share * float4(float3(kind.content), 1.0F);
        });
        return safe_div(sum.xyz, float3(sum.w));
    };

    const auto beds_at = [&](const Strata_point place, const Strata_point rock, const float blur) {
        const bool shown = blur <= 0.0F;
        const auto softened = [&](const Strata_point held) {
            return with<&Strata_point::depth>(held, with<&Dual<3>::variance>(held.depth, held.depth.variance + blur * blur * metal::length_squared(held.depth.slope)));
        };
        const Layer bed = layering.bed(softened(place), bedding);
        const material_stratum kind = stratum(kind_of(bed.key, bed.drawn.x));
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
        const Dual<2> patch = metal::any(gathering != 0.0F) ? mottle.drift(place, stream(clouds)) : Dual<2>();
        const auto fraction = [&](const int lane, const Dual<2> share) {
            const float weight = gathering[lane];
            const Dual<2> amount = share * layers.grade[lane].pulled_back(place.pixel) * exp((patch - 0.5F * weight * (1.0F - patch.variance)) * weight);
            return capped_lognormal_moments(amount, layers.unseen[lane].pulled_back(place.pixel) + weight * weight * patch.variance);
        };
        const Rock_texture mixed = resolve_mineral_fractions(fraction(0, content(0)), fraction(1, content(1)), fraction(2, content(2)), levels);
        const Rock_texture sorted = shown ? crystallized(mixed, lump, kind.purity) : mixed;
        const Rock_texture parted = fold(Steps<field_rows_limit>(partings.count), sorted, [&](const uint index, const Rock_texture held) {
            const material_parting parting = partings.first[index];
            const Seam_sample seam = parting.seam.laid(layers, stream(seams + index));
            const Rock_texture filled = held.taken(parting.mineral, seam.share * (1.0F - parting.openness));
            return parting.openness > 0.0F ? filled.opened(seam.share * parting.openness, seam.depth * (2.0F * parting.openness)) : filled;
        });
        const auto ringed = [&] {
            const Dual<2> fading = saturate((stain.reach - joint) * (4.0F / stain.reach));
            return parted.taken(stain.mineral, stain.share * fading * (stain.rings.spacing > 0.0F ? stain.rings.settled(joint) : Dual<2>(1.0F)));
        };
        return Bed_reading{layers, kind, lump, joint.value < stain.reach ? ringed() : parted, fraction(3, kind.porosity).share};
    };
    const auto body_of = [&](const Bed_reading& found, const Rock_texture& rock) {
        const float unmixed = 1.0F - (1.0F - rock.segregation) * (1.0F - found.kind.purity * (1.0F - found.grain.seen * found.grain.seen));
        return grained(found.kind.grain, found.grain, mix_minerals(minerals, rock, unmixed));
    };

    const Bed_reading cut = beds_at(laid, solid, 0.0F);
    const auto sown = [&](const uint index) {
        const material_inclusion kind = inclusions[index];
        const auto spread = [&] { return gathered(kind, point, cut.layers.grade[3] * cut.kind.bodies[index], stream(bodies + index)); };
        return kind.draping > 0.0F ? around[index] : present(kind) && cut.kind.bodies[index] > 0.0F ? spread() : Inclusion_population{};
    };
    const auto projected = [&] {
        const auto slope = gradient(relief.without_unresolved_variance());
        const Dual<2> a = metal::length_squared(block.dx) + squared(slope[0]);
        const Dual<2> b = metal::dot(block.dx, block.dy) + slope[0] * slope[1];
        const Dual<2> c = metal::length_squared(block.dy) + squared(slope[1]);
        return sqrt(0.5F * (a + c + length(a - c, 2.0F * b)));
    };
    const Dual<2> pixel = splitting.active() ? projected() : Dual<2>(block.footprint());
    const Rock_texture texture =
        fold_groups(Steps<material_banded_bodies>(), material_banded_inclusions, cut.texture, sown, [&](const Inclusion_population population, const uint scale, const Rock_texture rock) {
            return included(rock, population, scale, point, pixel, 1.0F);
        });
    const material_constituent light = read_through(body_of(cut, texture), -outward, thickness, block.footprint(), [&](const float3 step, const float depth) {
        const Bed_reading buried = beds_at(laid.displaced(step), solid.displaced(step), 0.5F * depth);
        return body_of(buried, buried.texture);
    });

    const float3 lost = float3(light.absorption) + float3(light.scattering);
    const float3 path = metal::any(lost > 0.0F) ? 1.0F / metal::max(lost, clearest_extinction) : float3(light.free_path);
    const Dual<2> pores = mix(cut.fine, 1.0F, texture.pores);
    const float power = (1.0F - texture.pores.value) * metal::mix(roughness_variance(light.roughness), 1.0F, cut.fine.value) + texture.wall_power;
    const float4 facets = lanes_of<material_rock_minerals, float>([&](const int index) { return safe_div(1.0F, minerals[index].flake * minerals[index].flake); });
    const float flakes = metal::dot(texture.parts, facets) * (1.0F - texture.pores.value);

    const float4 resistances = lanes_of<material_rock_minerals, float>([&](const int index) { return minerals[index].body.hardness; });
    const float3 held(cut.kind.content);
    const float4 whole(metal::max(1.0F - metal::dot(held, float3(1.0F)), 0.0F), held);
    const float2 moments(metal::dot(whole, resistances), metal::dot(whole, resistances * resistances));
    const float splits_along = metal::copysign(1.0F, metal::dot(cut.grain.pole, outward));

    const Layer bed = cut.layers.bed;
    const bool laminated = layering.laminae.thickness > 0.0F && cut.layers.lamina.resolved.value > 0.0F;
    const bool parted = layering.beds.thickness > 0.0F && bed.resolved.value > 0.0F;
    const auto weathered = [&] {
        const Dual<3> inside = bed.thickness.value > 0.0F ? saturate(2.0F * bed.contact / bed.thickness) : Dual<3>();
        return along((squared(1.0F - inside) - 1.0F) * (recession * bed.resolved * unit_draws(int2(1, 0), bed.key).x), block);
    };
    return {
        .body = with<&material_constituent::free_path, &material_constituent::absorption, &material_constituent::scattering, &material_constituent::roughness, &material_constituent::hardness>(
            light, path, float3(0.0F), float3(0.0F), variance_roughness(power), light.hardness * (1.0F - cut.fine.value) * (1.0F - cut.fine.value)),
        .relief = relief + (recession > 0.0F && parted ? weathered() : Dual<2>()) - texture.depth + texture.rise,
        .pores = pores,
        .pore_depth = safe_div(texture.depth, texture.pores),
        .obscured = texture.obscured,
        .flakes = flakes,
        .constituent = texture.dominant(),
        .element = laminated ? branch(at.element, cut.layers.lamina.key)
                   : parted  ? branch(at.element, bed.key)
                             : at.element,
        .edge = cut.grain.edge,
        .cleavage = cut.grain.seen > 0.0F ? along(dot(cut.grain.travel, cut.grain.pole), block) * -splits_along : Dual<2>(),
        .breadth = cut.kind.grain.size > 0.0F ? cut.kind.grain.size : INFINITY,
        .hardness = float2(moments.x, metal::fdim(moments.y, moments.x * moments.x) * cut.kind.purity * (1.0F - cut.grain.seen * cut.grain.seen))
    };
}

inline auto material_banded_stone::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state cut = slabs(held);
    const Surface_state sawn = thickness > 0.0F ? cut.with<&Surface_state::surface>(with<&metal_surface_properties::thickness>(cut.surface, thickness)) : cut;
    const Rock_place at = veined(motions, veins, sawn);
    const auto beneath = [&] {
        const auto soaked = [&] { return fractures(veins[stain.vein - 1U].fractures, sawn.stock, 1.0F, stain.reach).edge; };
        const Rock_reading rock = read(at, stain.vein > 0U && stain.reach > 0.0F ? soaked() : Dual<2>(INFINITY));
        const Dual<2> shown = at.above.exposed;
        const bool vein = at.above.transmittance < 0.5F;
        const Surface_state laid = at.above.over(rock.body, 1.0F, rock.relief, 1.0F, rock.edge, rock.breadth).laid(sawn, vein ? uint(material_rock_minerals) : rock.constituent);
        const float flakes = rock.flakes * shown.value;
        const float density = laid.glint_density + flakes;
        const float spread = laid.glint_density * laid.glint_roughness * laid.glint_roughness + flakes * rock.body.roughness * rock.body.roughness;
        return laid.with<&Surface_state::pores,
            &Surface_state::pore_depth,
            &Surface_state::local_visibility,
            &Surface_state::element,
            &Surface_state::hardness,
            &Surface_state::body_hardness,
            &Surface_state::constituent_cleavage,
            &Surface_state::glint_density,
            &Surface_state::glint_roughness>(rock.pores * shown,
            rock.pore_depth,
            sawn.local_visibility * (1.0F - rock.obscured * shown.value),
            vein ? sawn.element : rock.element,
            with<&Dual<2>::variance>(laid.hardness, laid.hardness.variance + rock.hardness.y * shown.value),
            rock.hardness.x,
            vein ? Dual<2>() : rock.cleavage,
            density,
            metal::sqrt(safe_div(spread, density)));
    };
    return at.above.open() ? beneath() : at.above.laid(sawn, uint(material_rock_minerals));
}

#endif
