#pragma once

#include "finish.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/grain.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/materials/structure/relief.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum {
    material_banded_minerals = 4,
    material_banded_partings = 2,
    material_banded_inclusions = 3,
    material_banded_tools = 2,
    material_mottling_octaves = 12,
    material_inclusion_scales = 8,
    material_banded_bodies = 16
};

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_contact : uint32_t { material_contact_lamina, material_contact_bed } material_contact;

typedef struct material_banded_mineral {
    material_constituent body MEANING("Substance it is");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share of the volume it takes, the first mineral taking what the others leave");
    float swing PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Stops its concentration changes by between patches of a layer, minerals of one sign gathering together") USUAL(-3.0F, 3.0F);
    material_variation beds MEANING("Change of its concentration from bed to bed");
    material_variation laminae MEANING("Change of its concentration from lamina to lamina");
} material_banded_mineral;

typedef struct material_porosity {
    float swing PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Stops the porosity changes by between patches of a layer") USUAL(-3.0F, 3.0F);
    material_variation beds MEANING("Change of the porosity from bed to bed");
    material_variation laminae MEANING("Change of the porosity from lamina to lamina");
} material_porosity;

typedef struct material_parting {
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Mean thickness of the film on a contact");
    float occupancy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the contacts that hold one");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance along a contact over which its film swells and dies, 0 for a film alike everywhere");
    float swelling PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Rise and fall of the film along its reach over its thickness") USUAL(0.0F, 3.0F);
    float suture PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the teeth that pressure dissolved into the contact, 0 for a plain film") USUAL(0.0F, 0.02F);
    float tooth PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Width of a tooth, 0 for none");
    float gradation PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width over which the mineral grades into the host on each side of the deposit");
    material_contact contact MEANING("Contacts it lies on");
    uint32_t mineral PARAMETER(parameter_unit_one, 0, material_banded_minerals - 1, "Mineral of the film");
} material_parting;

typedef struct material_mottling {
    float wavelength PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between the largest patches through the layers, 0 for none") USUAL(0.002F, 0.05F);
    simd_float2 elongation PARAMETER(parameter_unit_one, 0.1F, 50.0F, "Length of a patch along the layers and along their hinges over its height");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength each halving of the patches keeps");
    uint32_t octaves PARAMETER(parameter_unit_one, 0, material_mottling_octaves, "Halvings of the patches");
} material_mottling;

typedef struct material_inclusion {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the largest sites through the layers, 0 for none") USUAL(0.002F, 0.05F);
    float elongation PARAMETER(parameter_unit_one, 0.1F, 30.0F, "Length of an inclusion along the layers over its height");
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
    uint32_t mineral PARAMETER(parameter_unit_one, 0, material_banded_minerals - 1, "Mineral that lines a pore or makes a clast");
} material_inclusion;

typedef struct material_rings {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from the joint that let the water in to the first ring, 0 for none") USUAL(0.002F, 0.05F);
    float growth PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Share each ring is wider by than the one before it") USUAL(0.0F, 0.5F);
    float wavelength PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between the joints, 0 for none");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength each halving of the joints' waves keeps");
    uint32_t octaves PARAMETER(parameter_unit_one, 0, material_mottling_octaves, "Halvings of the joints' waves");
    float gathering PARAMETER(parameter_unit_one, 0.0F, 32.0F, "Power by which the mineral rises towards the outer rim of a ring, 0 staining it evenly") USUAL(0.0F, 8.0F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the rock the mineral takes at that rim");
    uint32_t mineral PARAMETER(parameter_unit_one, 0, material_banded_minerals - 1, "Mineral of the rings");
} material_rings;

typedef struct material_precipitation {
    packed_float2 basin PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length and breadth of hollows in the floor where mineral crusts grow");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Relief of the floor before mineral deposition");
    float leveling PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of growth separating the relief of successive mineral floors");
} material_precipitation;

typedef struct ROLE(substance, 1.0F) material_banded {
    material_mottling mottling;
    material_layering layering;
    material_precipitation precipitation;
    material_banded_mineral minerals[material_banded_minerals];
    material_porosity porosity;
    float purity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the crystals holding one mineral, the rest being too fine to tell apart");
    material_grain grain;
    material_parting partings[material_banded_partings];
    material_rings rings MEANING("Rings a mineral settled in as water soaked the rock from its joints, across the layers");
    material_inclusion inclusions[material_banded_inclusions];
    material_fracture_walls cleft MEANING("Shape of the break where the block is split along its layers, of no amplitude where it is sawn");
    float riser PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a layer its broken edge slopes over");
    float recession PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth weather hollows the softest bed out between its neighbors, 0 for a fresh face") USUAL(0.0F, 0.05F);
    float clarity PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth under the face from which the layers still show, 0 for an opaque body");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Depth of a slab that passes light through its mineral layers, 0 for opaque stock");
    packed_float3 quarry PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Place of the block in its quarry");
    STAGE
#ifdef __METAL_VERSION__
    auto sectioned(const Surface_state held, const float open, const Stone_tool& tool) const -> struct Banded_section;
#endif
} material_banded;

typedef struct ROLE(finish, 0.3F) material_filling {
    packed_float3 color COLOR("Color of the filler, linear Rec.709");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a void the filler hides, 0 leaving it open");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the filler");
    float sag PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of the filler below the face");
    STAGE
} material_filling;

typedef struct material_margin {
    float width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the band dressed along the edges of a block, 0 for none") USUAL(0.0F, 0.05F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Rise of the panel above it") USUAL(0.0F, 0.02F);
    float shoulder PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Width the panel falls to it over");
    material_figure marks MEANING("Marks of the chisel that dressed it");
} material_margin;

typedef struct ROLE(substance, 1.0F) material_banded_stone {
    material_slabs slabs;
    material_banded rock;
    material_fractures cracks MEANING("Healed cracks that displace the layers");
    material_filling filling;
    material_figure tooling MEANING("Marks of the chisel, the hammer or the point, added to each other")[material_banded_tools];
    material_margin margin MEANING("Band along the edges the tooling leaves out");
    material_stone_finish finish;
    STAGE
} material_banded_stone;

#ifdef __METAL_VERSION__

#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/diffuse.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

struct Banded_section {
    Surface_state stone;
    Stone_cut cut;
};

struct Rock_texture {
    float4 parts;
    float segregation;
    float4 levels;
    Dual<2> rise;
    Dual<2> depth;
    Dual<2> pores;
    float wall_power;
    float obscured;

    auto taken(const uint mineral, const Dual<2> share) const -> Rock_texture {
        const float4 replacing = float4(uint4(0U, 1U, 2U, 3U) == mineral);
        return with<&Rock_texture::parts, &Rock_texture::rise>(*this, metal::mix(parts, replacing, share.value), mix(rise, metal::dot(levels, replacing), share));
    }

    auto dominant() const -> uint {
        return fold(Steps<material_banded_minerals>(), 0U, [&](const uint index, const uint most) { return parts[index] > parts[most] ? index : most; });
    }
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

static inline auto roughness_power(const float roughness) -> float {
    const float slope = roughness * roughness;
    return slope * slope;
}

static inline auto mix_minerals(const material_banded_mineral* const minerals, const Rock_texture rock, const float segregation) -> material_constituent {
    struct Mean {
        metal::float3x4 lanes;
        Band_spectrum absorption;
    };

    const float4 parts = rock.parts;
    const auto [lanes, absorption] = fold(Steps<material_banded_minerals>(), Mean{metal::float3x4(0.0F), 0.0F}, [&](const uint index, const Mean sum) {
        const material_constituent one = minerals[index].body;
        return Mean{
            sum.lanes + parts[index] * metal::float3x4(float4(one.color, one.scattering), float4(one.free_path, one.metalness), float4(roughness_power(one.roughness), one.ior, 0.0F, 0.0F)),
            sum.absorption + Pigment::from(float3(one.color)).absorption * parts[index]
        };
    });
    return {
        .color = metal::mix(Pigment{absorption, 1.0F}.opaque().color(), lanes[0].rgb, segregation),
        .free_path = lanes[1].xyz,
        .scattering = lanes[0].w,
        .roughness = metal::sqrt(metal::sqrt(lanes[2].x)),
        .ior = lanes[2].y,
        .metalness = lanes[1].w,
        .relief = rock.rise.value
    };
}

struct Mineral_fraction {
    Dual<3> share;
    float segregation;
};

static inline auto capped_lognormal_moments(const Dual<3> mean, const Dual<3> variance) -> Mineral_fraction {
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
        const auto cross = Dual<3>::outer(mean.slope, variance.slope * (-density * turning / mean.value));
        const Dual<3> amount = mean.mapped(share, rate, safe_div(2.0F * change, mean.value * mean.value));
        const Dual<3> spread = variance.mapped(0.0F, change, -change * (0.5F / variance.value + limit * turning));
        const Dual<3> fraction = amount + spread;
        return Mineral_fraction{with<&Dual<3>::curvature>(fraction, fraction.curvature + cross + metal::transpose(cross)), metal::saturate(safe_div(square - share * share, share * (1.0F - share)))};
    };
    return mean.value > 0.0F && variance.value > FLT_EPSILON ? capped() : Mineral_fraction{min(1.0F, mean), 0.0F};
}

static inline auto resolve_mineral_fractions(const Mineral_fraction a, const Mineral_fraction b, const Mineral_fraction c, const float4 levels, const metal::float2x3 pixel) -> Rock_texture {
    const Dual_vector<3, 3> found{{{a.share, b.share, c.share}}};
    const Dual<3> total = a.share + b.share + c.share;
    const Dual<3> volume = max(1.0F, total);
    return {
        .parts = float4(metal::max(0.0F, 1.0F - total.value), found.value() / volume.value),
        .segregation = safe_div(metal::dot(found.value(), float3(a.segregation, b.segregation, c.segregation)), total.value),
        .levels = levels,
        .rise = (levels.x + dot(found, levels.yzw - levels.x) / volume).pulled_back(pixel),
        .depth = 0.0F,
        .pores = 0.0F,
        .wall_power = 0.0F,
        .obscured = 0.0F
    };
}

// --- [PRECIPITATION_AND_PARTINGS]

static inline auto precipitated(const material_precipitation growth, const Strata_point at, const uint field) -> Strata_point {
    const float spacing = growth.rise + growth.leveling;
    const float cycle = metal::floor(at.position().y / spacing);
    const auto place = Place<2, 3, true>{{{{(at.along + at.origin.x) / growth.basin.x, (at.strike + at.origin.z) / growth.basin.y}}}, at.pixel, int2(0), 0U, 0U};
    const auto floor = [&](const float index) {
        const Dual<3> relief = gradient_noise(branch(field, uint(int(index))))(place);
        return metal::fma(index, spacing, -at.origin.y) + growth.rise * smootherstep(saturate(0.5F + relief));
    };
    const Dual<3> base = floor(cycle);
    const float side = at.depth.value < base.value ? -1.0F : 1.0F;
    const Dual<3> thickness = side * (floor(cycle + side) - base);
    return with<&Strata_point::depth>(at, metal::fma(cycle, spacing, -at.origin.y) + (at.depth - base) / thickness * spacing);
}

static inline auto crystallized(const Rock_texture rock, const Crystal lump, const Dual<2> coarse) -> Rock_texture {
    const float3 upper(rock.parts.y, rock.parts.y + rock.parts.z, rock.parts.y + rock.parts.z + rock.parts.w);
    const auto selected = [&](const float draw) { return metal::select(float4(0.0F), float4(1.0F), draw >= float4(upper.z, 0.0F, upper.xy) && draw < float4(INFINITY, upper)); };
    const float4 offset = (rock.levels - rock.rise.value) * coarse.value;
    const auto height = [&](const float draw) { return coarse * (metal::dot(selected(draw), rock.levels) - rock.rise.without_unresolved_variance()); };
    const Dual<2> relief = lump.relief(metal::dot(rock.parts, offset * offset), height);
    return with<&Rock_texture::parts, &Rock_texture::rise>(rock, metal::mix(rock.parts, selected(lump.draw.x), coarse.value * lump.deviation.value), rock.rise + relief);
}

static inline auto veneered(const Rock_texture rock, const material_parting film, const Stratigraphy_sample layers, const uint field) -> Rock_texture {
    const Layer host = film.contact == material_contact_bed ? layers.bed : layers.lamina;
    const float4 draw = unit_draws(int2(host.nearest, 0), branch(field, film.contact == material_contact_bed ? 0U : layers.bed.key));
    const auto covered = [&] {
        const auto place = layers.point.place();
        const auto toothed = [&] {
            const float2 pitch(safe_div(1.0F, film.tooth), 0.0F);
            return (gradient_noise(branch(field, 1U)).scaled(pitch.xyx).shaped(smooth_step(-noise_deviation, noise_deviation))(place) - 0.5F) * film.suture;
        };
        const Dual<3> above = host.nearest == host.index ? host.contact : -host.contact;
        const Dual<3> distance = film.suture > 0.0F ? above - toothed() : above;
        const Dual<3> swell = gradient_noise(field).scaled(safe_div(1.0F, film.reach))(place) * film.swelling;
        const Dual<3> reach = max(draw.y + swell, 0.0F) * film.thickness;
        const auto transition = smooth_step(-0.5F * film.gradation, 0.5F * film.gradation);
        const auto fraction = [&](const Dual<3> contact) { return place.averaged(transition, contact); };
        return (host.resolved * saturate(fraction(distance + reach) - fraction(distance - reach))).pulled_back(layers.point.pixel);
    };
    return draw.x < film.occupancy ? rock.taken(film.mineral, covered()) : rock;
}

static inline auto ringed(const Rock_texture rock, const material_rings rings, const Strata_point at, const uint field) -> Rock_texture {
    constexpr float lacunarity = 2.0F;
    const Steps<material_mottling_octaves> steps(rings.octaves);
    const auto concentration = [&] {
        const Dual<3> wave = fbm(field, {.detail = float(steps.count) - 1.0F, .roughness = rings.roughness, .lacunarity = lacunarity}).scaled(float3(1.0F / rings.wavelength))(at.place())
                             * octave_weight(steps, rings.roughness);
        const Dual<3> soaked = wave * metal::copysign(rings.wavelength / (math_tau * noise_deviation * rings.spacing), wave.value);
        const float ratio = 1.0F + rings.growth;
        const Dual<3> order = ratio > 1.0F ? log(soaked * rings.growth + 1.0F) / metal::log(ratio) : soaked;
        const auto spread = at.place().filter(order);
        const Dual<3> width = max(spread.width, metal::sqrt(FLT_EPSILON));
        const float power = rings.gathering + 1.0F;
        const auto settled = [&](const Dual<3> end) {
            const float whole = metal::floor(end.value);
            return whole + powr(end - whole, power);
        };
        const auto interval = [&](const Dual<3> reach) {
            const bool joint = order.value < reach.value;
            const Dual<3> cycle = joint ? order : order - metal::floor(order.value);
            const Dual<3> start = cycle - reach;
            return settled(cycle + reach) - (joint ? -settled(-start) : settled(start));
        };
        const Dual<3> deposit = mix(interval(0.5F * width), interval(1.5F * width) / 3.0F, 3.0F * spread.shoulder);
        return saturate(deposit / (power * width)).pulled_back(at.pixel);
    };
    const auto stained = [&] { return rock.taken(rings.mineral, rings.share * (rings.gathering > 0.0F ? concentration() : Dual<2>(1.0F))); };
    return steps.count > 0U && rings.spacing > 0.0F && rings.wavelength > 0.0F && rings.share > 0.0F ? stained() : rock;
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
        const float limit = near.radius();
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
    const Dual<2> seen = noise_visibility(pixel / (kind.size * height));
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
            metal::mix(host.wall_power, kind.openness * roughness_power(kind.roughness), covered.value),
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
                const Dual<3> contrast = noise_visibility(at.blur(angle) * float(kind.ribs));
                const Dual<3> flank = saturate(length(found.local[0], found.local[2]) / (radius * kind.elongation));
                return squared(flank) * (0.5F + 0.5F * contrast * cospi(angle * (2.0F * float(kind.ribs)))) * (kind.rib_depth * radius);
            };
            const Dual<3> body = found.level(kind.elongation) + ragged - radius - (kind.ribs > 0U && kind.rib_depth > 0.0F ? ribbed() : Dual<3>());
            const Dual<3> inside = body + kind.shell * radius;
            const Dual<3> fracture = kind.opening > 0.0F ? found.local[1] - radius * (1.0F - 2.0F * kind.opening) : Dual<3>(-INFINITY);
            const auto section = [&](const float rim) {
                const Dual<2> outside = coverage(max(body - rim, fracture).pulled_back(at.pixel));
                const Dual<2> hollow = kind.shell > 0.0F ? coverage(max(inside + rim, fracture).pulled_back(at.pixel)) : Dual<2>();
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

// --- [BANDED_SURFACE]

inline auto material_banded::sectioned(const Surface_state held, const float open, const Stone_tool& tool) const -> Banded_section {
    const auto stream = [&](const uint index) { return branch(layering.seed, uint(material_fold_generations) + index); };
    const bool split = cleft.amplitude > 0.0F;
    const Surface_location block = held.stock;
    const Dual<3> relief = split ? broken_face(cleft, block, stream(0U), float3(quarry)) : Dual<3>();
    const Dual<2> rise = along(relief, block);
    const float3 outward = block.normal();
    const Strata_point blank = undeformed(layering, block, float3(quarry));
    const Strata_point solid = split ? blank.raised(relief, outward) : blank;
    const Strata_point folded = restored(layering, solid);
    const auto kind_stream = [&](const uint index) { return stream(3U + uint(material_banded_partings) + index); };
    const bool growing = metal::min(precipitation.basin.x, precipitation.basin.y) * precipitation.rise * precipitation.leveling > 0.0F;
    const Strata_point point = growing ? precipitated(precipitation, folded, kind_stream(material_banded_inclusions + 1U)) : folded;
    const auto present = [&](const material_inclusion kind) { return kind.scales > 0U && kind.spacing * kind.size * kind.elongation * kind.occupancy > 0.0F; };
    const auto draping = [&](const uint index, const Strata_point at) {
        const auto kind = inclusions[index];
        const auto formed = [&] {
            const Inclusion_population population = gathered(kind, at, 1.0F, kind_stream(index));
            return with<&Inclusion_population::first>(population, embedded(population, kind.spacing, at, 0U));
        };
        return kind.draping > 0.0F && present(kind) ? formed() : Inclusion_population{};
    };
    const auto bodies = collected([&](const uint index) { return draping(index, point); }, metal::make_integer_sequence<uint, material_banded_inclusions>{});
    const Strata_point laid = fold(Steps<material_banded_inclusions>(), point, [&](const uint index, const Strata_point at) {
        const auto body = at.depth.value == point.depth.value ? bodies[index].first : draping(index, at).first;
        return draped(inclusions[index], at, body);
    });
    const Layer_grading bedded = Layer_grading::of(minerals[1].beds, minerals[2].beds, minerals[3].beds, porosity.beds);
    const Layer_grading laminated = Layer_grading::of(minerals[1].laminae, minerals[2].laminae, minerals[3].laminae, porosity.laminae);
    const float3 shares(minerals[1].share, minerals[2].share, minerals[3].share);
    const float4 levels = lanes_of<material_banded_minerals, float>([&](const int index) { return minerals[index].body.relief; });
    const float4 stops = M_LN2_F * float4(minerals[1].swing, minerals[2].swing, minerals[3].swing, porosity.swing);
    const Steps<material_mottling_octaves> patches(mottling.wavelength > 0.0F ? mottling.octaves : 0U);
    const float patch_power = noise_deviation * noise_deviation * octave_weight(patches, mottling.roughness * mottling.roughness);
    const auto mottled = [&](const Strata_point at) {
        constexpr float lacunarity = 2.0F;
        const float3 lengths = mottling.wavelength * float3(mottling.elongation.x, 1.0F, mottling.elongation.y);
        const auto field = fbm(stream(2U), {.detail = float(patches.count) - 1.0F, .roughness = mottling.roughness, .lacunarity = lacunarity}).scaled(1.0F / lengths);
        const Dual<3> patch = field(at.place()) * octave_weight(patches, mottling.roughness);
        return with<&Dual<3>::variance>(patch, metal::min(patch.variance, patch_power));
    };

    struct Rock_section {
        Stratigraphy_sample layers;
        Rock_texture texture;
        Crystal lump;
        Dual<3> porous;
        float coarse;
    };

    const auto body_of = [&](const Rock_section section, const Rock_texture rock) {
        const float unmixed = 1.0F - (1.0F - rock.segregation) * (1.0F - section.coarse * (1.0F - section.lump.deviation.value * section.lump.deviation.value));
        return grained(grain, section.lump, mix_minerals(minerals, rock, unmixed));
    };
    const auto section_at = [&](const float3 travel) -> Rock_section {
        const bool buried = metal::any(travel != 0.0F);
        const Strata_point block_at = buried ? solid.displaced(travel) : solid;
        const Crystal lump = crystal(grain, block_at, stream(1U));
        const Strata_point at = buried ? laid.displaced(travel) : laid;
        const Strata_point sampled = purity > 0.0F ? at.displaced(lump.travel * (lump.deviation * purity)) : at;
        const float span = metal::dot(travel, sampled.depth.slope);
        const auto depth = with<&Dual<3>::variance>(sampled.depth, sampled.depth.variance + span * span / 12.0F);
        const Stratigraphy_sample section = layering(with<&Strata_point::depth>(sampled, depth), bedded, laminated);
        const Dual<3> patch = patches.count > 0U ? mottled(at) : Dual<3>();
        const auto amount = [&](const int axis) { return section.grade[axis] * exp(stops[axis] * (patch - 0.5F * stops[axis] * (patch_power - patch.variance))); };
        const auto unseen = [&](const int axis) { return section.unseen[axis] + stops[axis] * stops[axis] * patch.variance; };
        const auto mineral = [&](const int axis) { return capped_lognormal_moments(shares[axis] * amount(axis), unseen(axis)); };
        const Rock_texture layered = resolve_mineral_fractions(mineral(0), mineral(1), mineral(2), levels, at.pixel);
        const Dual<3> porous = amount(3);
        const Dual<2> coarse = purity * capped_lognormal_moments(porous, unseen(3)).share.pulled_back(at.pixel);
        const auto sorted = [&](const Rock_texture rock) { return crystallized(rock, lump, coarse); };
        const Rock_texture joined = fold(Steps<material_banded_partings>(), growing ? layered : sorted(layered), [&](const uint index, const Rock_texture rock) {
            return veneered(rock, partings[index], section, stream(3U + index));
        });
        const Rock_texture stained = ringed(growing ? sorted(joined) : joined, rings, block_at, kind_stream(material_banded_inclusions));
        return {section, stained, lump, porous, coarse.value};
    };
    const Rock_section cut = section_at(float3(0.0F));
    const auto sown = [&](const uint index) {
        const material_inclusion kind = inclusions[index];
        return kind.draping > 0.0F ? bodies[index] : present(kind) ? gathered(kind, point, cut.porous, kind_stream(index)) : Inclusion_population{};
    };
    const auto projected = [&] {
        const auto slope = gradient(rise.without_unresolved_variance());
        const Dual<2> a = metal::length_squared(block.dx) + squared(slope[0]);
        const Dual<2> b = metal::dot(block.dx, block.dy) + slope[0] * slope[1];
        const Dual<2> c = metal::length_squared(block.dy) + squared(slope[1]);
        return sqrt(0.5F * (a + c + length(a - c, 2.0F * b)));
    };
    const Dual<2> pixel = split ? projected() : Dual<2>(block.footprint());
    const Rock_texture texture =
        fold_groups(Steps<material_banded_bodies>(), material_banded_inclusions, cut.texture, sown, [&](const Inclusion_population population, const uint scale, const Rock_texture rock) {
            return included(rock, population, scale, point, pixel, open);
        });

    const material_constituent mean = body_of(cut, texture);
    const auto seen_through = [&] {
        const float reach = thickness > 0.0F ? metal::min(clarity, thickness) : clarity;
        const Rock_section buried = section_at(-outward * reach);
        const material_constituent ground = body_of(buried, buried.texture);
        const Band_spectrum extinction = Band_spectrum::reflecting((0.5F * reach) / metal::max(float3(mean.free_path), FLT_EPSILON));
        const Band_spectrum scattering = extinction / (1.0F + Pigment::from(float3(mean.color)).absorption);
        return Pigment{extinction - scattering, scattering}.over(Band_spectrum::reflecting(float3(ground.color))).color();
    };
    const float power = (1.0F - texture.pores.value) * roughness_power(mean.roughness) + texture.wall_power;
    const auto made = with<&material_constituent::color, &material_constituent::roughness>(mean, clarity > 0.0F ? seen_through() : float3(mean.color), metal::sqrt(metal::sqrt(power)));
    const Stratigraphy_sample layers = purity > 0.0F ? layering(laid, Layer_grading::of(), Layer_grading::of()) : cut.layers;
    const Layer lamina = layers.lamina;
    const Layer bed = layers.bed;
    const bool bedding = layering.beds.thickness > 0.0F && bed.resolved.value > 0.0F;
    const bool lamination = layering.laminae.thickness > 0.0F && lamina.resolved.value > 0.0F;
    const uint element = lamination ? branch(held.element, lamina.key) : bedding ? branch(held.element, bed.key) : held.element;
    const auto tread = [&] {
        const float run = 1.0F - riser;
        const Dual<3> step = laid.place().averaged(wave_form(run, 0.0F, riser), lamina.place);
        return along(step * (-run * lamina.thickness), block);
    };
    const auto weathered = [&] {
        const Dual<3> inside = bed.thickness.value > 0.0F ? saturate(2.0F * bed.contact / bed.thickness) : Dual<3>();
        return along((squared(1.0F - inside) - 1.0F) * (recession * bed.resolved * unit_draws(int2(1, 0), bed.key).x), block);
    };
    const Dual<2> hollow = recession > 0.0F && bedding ? weathered() : Dual<2>();
    const float walls = metal::sqrt(metal::sqrt(safe_div(texture.wall_power, texture.pores.value)));
    const auto face_surface = with<&metal_surface_properties::diffuse_roughness>(made.surface(held.surface), metal::mix(held.surface.diffuse_roughness, walls, texture.pores.value * open));
    const auto transmitted = [&] {
        const float3 extinction = 1.0F / metal::max(float3(made.free_path), FLT_EPSILON);
        const float3 albedo = shading::scattering_albedo(float3(made.color), 0.0F);
        const material_medium body{extinction * (1.0F - albedo), extinction * albedo, 0.0F, made.ior, 0.0F};
        return body.filling(face_surface, thickness);
    };
    const auto stone = held.replaced(thickness > 0.0F ? transmitted() : face_surface, 1.0F, texture.dominant())
                           .with<&Surface_state::pores, &Surface_state::local_visibility, &Surface_state::element>(texture.pores, held.local_visibility * (1.0F - open * texture.obscured), element)
                           .raised(rise + (split && lamination ? tread() : Dual<2>()) + hollow - texture.depth + texture.rise);
    return {stone, tool.grain(grain, cut.lump, block)};
}

inline auto material_banded::operator()(const Surface_state held) const -> Surface_state { return sectioned(held, 1.0F, Stone_tool{}).stone; }

inline auto material_filling::operator()(const Surface_state held) const -> Surface_state {
    const Dual<2> share = held.pores * opacity;
    const material_constituent filler{
        .color = color, .free_path = held.surface.subsurface_radius.rgb, .scattering = held.surface.subsurface.a, .roughness = roughness, .ior = held.surface.ior, .metalness = 0.0F, .relief = 0.0F
    };
    const auto level = [&] {
        const Surface_state filled = held.replaced(filler.surface(held.surface), share, held.constituent).with<&Surface_state::pores>(held.pores * (1.0F - opacity));
        return held.height.value < -sag ? planed(filled, 1.0F - opacity, -sag * opacity) : filled;
    };
    return share.value > 0.0F ? level() : held;
}

inline auto material_banded_stone::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state sawn = slabs(held);
    const Stone_tool abrasive = Stone_tool::on(finish, sawn);
    const bool cracked = cracks.network.active();
    const Fractured found = cracked ? fractures(cracks, sawn.stock) : Fractured{};
    const auto older = [&] { return sawn.with<&Surface_state::stock, &Surface_state::element>(found.stock, cracks.network.divides() ? found.piece : sawn.element); };
    const Banded_section section = rock.sectioned(cracked ? older() : sawn, 1.0F - filling.opacity, abrasive);
    const Filled vein = cracked ? filled(cracks, found) : Filled{};
    const auto healed = [&] { return mineralized(section.stone.with<&Surface_state::stock>(sawn.stock), vein, uint2(1U, 2U)); };
    const Surface_state level = (cracked ? healed() : section.stone) >> filling;
    const Dual<2> panel = margin.width > 0.0F ? coverage(sawn.edge + (margin.width + 0.5F * margin.shoulder), margin.shoulder) : Dual<2>(1.0F);
    const auto marked = [&](const Surface_state worked, const material_figure tool, const Dual<2> area, const uint index) {
        const auto cut = [&] {
            const Figure_relief marks = tool(worked.stock, branch(finish.seed, index));
            return worked.with<&Surface_state::surface>(roughened(worked.surface, marks.spread * (area.value * area.value), worked.stock)).raised(marks.height * area);
        };
        return tool.depth != 0.0F && area.value > 0.0F ? cut() : worked;
    };
    const Surface_state dressed = marked(level.raised((panel - 1.0F) * margin.depth), margin.marks, 1.0F - panel, material_banded_tools);
    const auto face = fold(Steps<material_banded_tools>(), dressed, [&](const uint index, const Surface_state worked) { return marked(worked, tooling[index], panel, index); });
    const Dual<2> intact = vein.body.stated() ? (1.0F - vein.share) * (1.0F - vein.margin) : Dual<2>(1.0F);
    const Dual<2> shown = filling.opacity > 0.0F ? intact * safe_div(1.0F - section.stone.pores, 1.0F - level.pores) : intact;
    const Stone_cut cut = Stone_cut{}.over(section.cut, shown).over(abrasive.plain(), 1.0F - shown);
    return abrasive.applied(finish, face, cut);
}

#endif
