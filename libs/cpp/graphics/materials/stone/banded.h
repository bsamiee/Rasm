#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/fractures.h"
#include "../structure/grain.h"
#include "../structure/layering.h"
#include "../structure/relief.h"
#include "../structure/solids.h"
#include "finish.h"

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

#include "../../shading/cells.h"
#include "../../shading/diffuse.h"

struct Rock_texture {
    float4 parts;
    float segregation;
    Dual<2> depth;
    float pores;
    float wall_power;

    auto taken(const uint mineral, const float share) const -> Rock_texture { return with<&Rock_texture::parts>(*this, metal::mix(parts, float4(uint4(0U, 1U, 2U, 3U) == mineral), share)); }

    auto dominant() const -> uint {
        return fold(Steps<material_banded_minerals>(), 0U, [&](const uint index, const uint most) { return parts[index] > parts[most] ? index : most; });
    }
};

struct Inclusion_population {
    material_inclusion kind;
    float porosity;
    float share;
    uint field;
    uint count;
};

struct Inclusion_sample {
    Dual_vector<3, 3> local;
    float radius;
    float fade;
    uint stream;

    auto level(const float elongation) const -> Dual<3> { return length(local * (1.0F / float3(elongation, 1.0F, elongation))); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MIXTURES]

static inline auto roughness_power(const float roughness) -> float {
    const float slope = roughness * roughness;
    return slope * slope;
}

static inline auto mix_minerals(const material_banded_mineral* const minerals, const float4 parts, const float segregation) -> material_constituent {
    struct Mean {
        metal::float3x4 lanes;
        float3 absorption;
    };

    const auto [lanes, absorption] = fold(Steps<material_banded_minerals>(), Mean{metal::float3x4(0.0F), float3(0.0F)}, [&](const uint index, const Mean sum) {
        const material_constituent one = minerals[index].body;
        return Mean{
            sum.lanes + parts[index] * metal::float3x4(float4(one.color, one.scattering), float4(one.free_path, one.metalness), float4(roughness_power(one.roughness), one.ior, one.relief, 0.0F)),
            sum.absorption + parts[index] * absorption_ratio(float3(one.color))
        };
    });
    return {
        .color = metal::mix(deep_reflectance(absorption, float3(1.0F)), lanes[0].rgb, segregation),
        .free_path = lanes[1].xyz,
        .scattering = lanes[0].w,
        .roughness = metal::sqrt(metal::sqrt(lanes[2].x)),
        .ior = lanes[2].y,
        .metalness = lanes[1].w,
        .relief = lanes[2].z
    };
}

static inline auto capped_lognormal_moments(const float mean, const float variance) -> float2 {
    const auto capped = [&] {
        const float deviation = metal::sqrt(variance);
        const float limit = (0.5F * variance - metal::log(mean)) / deviation;
        const float full = normal_survival(limit);
        const float share = mean * normal_survival(deviation - limit) + full;
        const float square = mean * mean * metal::exp(variance) * normal_survival(2.0F * deviation - limit) + full;
        return float2(share, metal::saturate(safe_div(square - share * share, share * (1.0F - share))));
    };
    return mean > 0.0F && variance > FLT_EPSILON ? capped() : float2(mean, 0.0F);
}

static inline auto resolve_mineral_fractions(const float4 amounts, const float4 unseen) -> Rock_texture {
    const metal::float3x2 each(capped_lognormal_moments(amounts.y, unseen.y), capped_lognormal_moments(amounts.z, unseen.z), capped_lognormal_moments(amounts.w, unseen.w));
    const metal::float2x3 found = metal::transpose(each);
    const float total = found[0].x + found[0].y + found[0].z;
    return {
        .parts = float4(metal::max(0.0F, 1.0F - total), found[0] / metal::max(1.0F, total)),
        .segregation = safe_div(metal::dot(found[0], found[1]), total),
        .depth = 0.0F,
        .pores = 0.0F,
        .wall_power = 0.0F
    };
}

// --- [PRECIPITATION_AND_PARTINGS]

static inline auto precipitated(const material_precipitation growth, const Strata_point at, const uint field) -> Strata_point {
    const float spacing = growth.rise + growth.leveling;
    const float cycle = metal::floor(at.depth.value / spacing);
    const auto place = Place<2, 3, true>{{{{at.along / growth.basin.x, at.strike / growth.basin.y}}}, at.pixel, int2(0), 0U, 0U};
    const auto floor = [&](const float index) {
        const Dual<3> relief = gradient_noise(branch(field, uint(int(index))))(place);
        return index * spacing + growth.rise * smootherstep(saturate(0.5F + relief));
    };
    const Dual<3> base = floor(cycle);
    const float side = at.depth.value < base.value ? -1.0F : 1.0F;
    const Dual<3> thickness = side * (floor(cycle + side) - base);
    return with<&Strata_point::depth>(at, (cycle + (at.depth - base) / thickness) * spacing);
}

static inline auto crystallized(const Rock_texture rock, const float draw, const float share) -> Rock_texture {
    const float3 upper(rock.parts.y, rock.parts.y + rock.parts.z, rock.parts.y + rock.parts.z + rock.parts.w);
    const float4 held = metal::select(float4(0.0F), float4(1.0F), draw >= float4(upper.z, 0.0F, upper.xy) && draw < float4(INFINITY, upper));
    return with<&Rock_texture::parts>(rock, metal::mix(rock.parts, held, share));
}

static inline auto mottling_field(const material_mottling mottling, const Strata_point at, const uint field) -> Dual<3> {
    constexpr float lacunarity = 2.0F;
    const Steps<material_mottling_octaves> steps(mottling.octaves);
    const auto patches = [&] {
        const float3 lengths = mottling.wavelength * float3(mottling.elongation.x, 1.0F, mottling.elongation.y);
        return fbm(field, {.detail = float(steps.count) - 1.0F, .roughness = mottling.roughness, .lacunarity = lacunarity}).scaled(1.0F / lengths)(at.place())
               * octave_weight(steps, mottling.roughness);
    };
    return steps.count > 0U && mottling.wavelength > 0.0F ? patches() : Dual<3>(0.0F);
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
        const auto fraction = [&](const Dual<3> contact) { return place.averaged(transition, contact).value; };
        return host.resolved * metal::saturate(fraction(distance + reach) - fraction(distance - reach));
    };
    return draw.x < film.occupancy ? rock.taken(film.mineral, covered()) : rock;
}

static inline auto ringed(const Rock_texture rock, const material_rings rings, const Strata_point at, const uint field) -> Rock_texture {
    constexpr float lacunarity = 2.0F;
    const Steps<material_mottling_octaves> steps(rings.octaves);
    const auto stained = [&] {
        const Dual<3> wave = fbm(field, {.detail = float(steps.count) - 1.0F, .roughness = rings.roughness, .lacunarity = lacunarity}).scaled(float3(1.0F / rings.wavelength))(at.place())
                             * octave_weight(steps, rings.roughness);
        const Dual<3> soaked = abs(wave) * (rings.wavelength / (math_tau * noise_deviation * rings.spacing));
        const Dual<3> order = rings.growth > 0.0F ? log(soaked * rings.growth + 1.0F) * (1.0F / metal::log(1.0F + rings.growth)) : soaked;
        const float width = metal::max(at.blur(order), metal::sqrt(FLT_EPSILON));
        const auto settled = [&](const float end) { return metal::floor(end) + metal::powr(metal::fract(end), rings.gathering + 1.0F); };
        const float cycle = metal::fract(order.value);
        const float mean = (settled(cycle + 0.5F * width) - settled(cycle - 0.5F * width)) / width;
        return rock.taken(rings.mineral, rings.share * metal::saturate(mean));
    };
    return steps.count > 0U && rings.spacing > 0.0F && rings.wavelength > 0.0F ? stained() : rock;
}

// --- [INCLUSIONS]

static inline auto embedded(const material_inclusion kind, const float height, const Strata_point at, const float porosity, const uint field, const uint stream) -> Inclusion_sample {
    const Dual<3> axes[] = {at.along, at.depth, at.strike};
    const float2 lean = metal::abs(bearing(metal::min(kind.tilt, M_PI_2_F)));
    const float3 cell = height * float3(kind.elongation, lean.x + kind.elongation * lean.y, kind.elongation);
    const auto near = Cells<>{{}, 1.0F, 0.0F}(placed(at.position() / cell).branched(stream));
    const float4 draw = unit_draws(near.first.cell, branch(stream, 1U));
    const float sites = metal::max(kind.cluster, 1.0F);
    const auto common = [&](const uint lane, const float3 lengths) {
        return gradient_noise(branch(field, lane)).scaled(1.0F / lengths)(at.position() / cell + near.first.from).value / noise_deviation;
    };
    const float shared = kind.alignment > 0.0F ? common(0U, float3(sites)) : 0.0F;
    const float crowd = kind.gathering > 0.0F ? metal::exp2(kind.gathering * (common(1U, float3(sites, 1.0F, sites)) - 0.5F * M_LN2_F * kind.gathering)) : 1.0F;
    const float turn = kind.tilt * metal::mix(2.0F * draw.z - 1.0F, metal::clamp(shared, -1.0F, 1.0F), kind.alignment);
    const float heading = math_tau * draw.y * (1.0F - kind.alignment);
    const float grown = 0.5F * kind.size * metal::sqrt(metal::saturate(1.0F - safe_div(draw.x, kind.occupancy * porosity * crowd, 1.0F)));
    return {
        .local = turned(float3(metal::sin(heading), 0.0F, metal::cos(heading)), turn)
                 * Dual_vector<3, 3>::made([&](const int axis) { return axes[axis].mapped(-near.first.from[axis] * cell[axis], 1.0F); }),
        .radius = grown > 0.0F ? height * metal::min(grown, near.radius()) : 0.0F,
        .fade = metal::saturate(2.0F * near.wall(near.other, INFINITY).value),
        .stream = stream
    };
}

static inline auto draped(const material_inclusion kind, const Strata_point at, const uint field) -> Strata_point {
    const auto parted = [&] {
        const Inclusion_sample body = embedded(kind, kind.spacing, at, 1.0F, field, branch(field, 0U));
        const Dual<3> level = body.level(kind.elongation) / metal::max(body.radius, FLT_MIN);
        const Dual<3> squeeze = body.local[1] / max(squared(level), 1.0F) * (-kind.draping * body.fade);
        return body.radius > 0.0F ? with<&Strata_point::depth>(at, at.depth + squeeze) : at;
    };
    return kind.draping > 0.0F && kind.scales > 0U && kind.spacing > 0.0F ? parted() : at;
}

static inline auto filled_share(const material_inclusion kind, const float porosity) -> float {
    const float taken = kind.occupancy * porosity;
    const float spared = metal::saturate(1.0F - safe_div(1.0F, taken));
    const float grown = 0.4F * taken * (1.0F - spared * spared * metal::sqrt(spared));
    const float hollow = kind.shell > 0.0F ? 1.0F - kind.shell : 0.0F;
    const float2 lean = metal::abs(bearing(metal::min(kind.tilt, M_PI_2_F)));
    const float whole = 1.0F - kind.opening * kind.opening * (3.0F - 2.0F * kind.opening);
    return metal::saturate(grown * (M_PI_F / 6.0F) * kind.size * kind.size * kind.size * (1.0F - hollow * hollow * hollow) * whole / (lean.x + kind.elongation * lean.y));
}

static inline auto included(const Rock_texture host, const Inclusion_population population, const uint scale, const Strata_point at, const Surface_location stock) -> Rock_texture {
    const material_inclusion kind = population.kind;
    const auto held = [&](const float covered, const float crusted, const Dual<2> hole) {
        const float solid = covered * (1.0F - kind.openness);
        return with<&Rock_texture::depth, &Rock_texture::pores, &Rock_texture::wall_power>(host.taken(kind.mineral, crusted * kind.concentration),
            max(host.depth * (1.0F - solid), hole),
            metal::mix(host.pores, kind.openness, covered),
            metal::mix(host.wall_power, kind.openness * roughness_power(kind.roughness), covered));
    };
    const float height = kind.spacing * metal::exp2(-float(scale));
    const float seen = noise_visibility(stock.footprint() / (kind.size * height));
    const float beyond = population.share * (1.0F - seen);
    const auto resolved = [&] {
        const Inclusion_sample found = embedded(kind, height, at, population.porosity, population.field, branch(population.field, scale));
        const auto opened = [&] {
            const Dual<3> ragged = gradient_noise(branch(found.stream, 2U)).scaled(1.0F / found.radius)(at.place()) * (kind.raggedness * found.radius);
            const auto ribbed = [&] {
                const Dual<3> angle = turn(found.local[0], found.local[2]);
                const float contrast = noise_visibility(at.blur(angle) * float(kind.ribs));
                const Dual<3> flank = saturate(length(found.local[0], found.local[2]) / (found.radius * kind.elongation));
                return squared(flank) * (0.5F + 0.5F * contrast * cospi(angle * (2.0F * float(kind.ribs)))) * (kind.rib_depth * found.radius);
            };
            const Dual<3> body = found.level(kind.elongation) + ragged - found.radius - (kind.ribs > 0U && kind.rib_depth > 0.0F ? ribbed() : Dual<3>());
            const Dual<3> inside = body + kind.shell * found.radius;
            const Dual<3> fracture = kind.opening > 0.0F ? found.local[1] - found.radius * (1.0F - 2.0F * kind.opening) : Dual<3>(-INFINITY);
            const auto section = [&](const float rim) {
                const float outside = coverage(along(max(body - rim, fracture), stock)).value;
                const float hollow = kind.shell > 0.0F ? coverage(along(max(inside + rim, fracture), stock)).value : 0.0F;
                return beyond + seen * metal::max(outside - hollow, 0.0F);
            };
            const Dual<2> wall = along(max(kind.shell > 0.0F ? max(body, -inside) : body, fracture), stock);
            const float covered = section(0.0F);
            const float crusted = kind.rim > 0.0F ? section(kind.rim) : covered;
            return held(covered, crusted, max(-wall, 0.0F) * (2.0F * kind.openness * seen));
        };
        return found.radius > 0.0F ? opened() : held(beyond, beyond, 0.0F);
    };
    return seen > 0.0F ? resolved() : held(population.share, population.share, 0.0F);
}

// --- [BANDED_SURFACE]

inline auto material_banded::operator()(const Surface_state held) const -> Surface_state {
    const auto stream = [&](const uint index) { return branch(layering.seed, uint(material_fold_generations) + index); };
    const bool split = cleft.amplitude > 0.0F;
    const Surface_location block{held.stock.point + float3(quarry), held.stock.dx, held.stock.dy};
    const Dual<2> rise = split ? along(broken_face(cleft, block, stream(0U)), block) : Dual<2>(0.0F);
    const float3 outward = safe_normalize(metal::cross(block.dx, block.dy));
    const Surface_location face{block.point + outward * rise.value, block.dx + outward * rise.slope.x, block.dy + outward * rise.slope.y};

    const Strata_point folded = restored(layering, face);
    const auto kind_stream = [&](const uint index) { return stream(3U + uint(material_banded_partings) + index); };
    const bool growing = metal::min(precipitation.basin.x, precipitation.basin.y) * precipitation.rise * precipitation.leveling > 0.0F;
    const Strata_point point = growing ? precipitated(precipitation, folded, kind_stream(material_banded_inclusions + 1U)) : folded;
    const Strata_point laid = fold(Steps<material_banded_inclusions>(), point, [&](const uint index, const Strata_point at) { return draped(inclusions[index], at, kind_stream(index)); });
    const Strata_point solid = undeformed(layering, face);
    const Layer_grading bedded = Layer_grading::of(minerals[1].beds, minerals[2].beds, minerals[3].beds, porosity.beds);
    const Layer_grading laminated = Layer_grading::of(minerals[1].laminae, minerals[2].laminae, minerals[3].laminae, porosity.laminae);
    const float4 shares(0.0F, minerals[1].share, minerals[2].share, minerals[3].share);
    const float4 stops = M_LN2_F * float4(minerals[1].swing, minerals[2].swing, minerals[3].swing, porosity.swing);

    struct Rock_section {
        Stratigraphy_sample layers;
        Rock_texture texture;
        Crystal lump;
        float porous;
        float coarse;
    };

    const auto body_of = [&](const Rock_section section, const Rock_texture rock) {
        const float unmixed = 1.0F - (1.0F - rock.segregation) * (1.0F - section.coarse * (1.0F - section.lump.deviation * section.lump.deviation));
        return grained(grain, section.lump, mix_minerals(minerals, rock.parts, unmixed));
    };
    const auto section_at = [&](const float3 travel) -> Rock_section {
        const Crystal lump = crystal(grain, solid.displaced(travel), stream(1U));
        const Strata_point at = laid.displaced(travel);
        const Strata_point sampled = at.displaced(lump.travel * (lump.deviation * purity));
        const float span = metal::dot(travel, sampled.depth.slope);
        const auto depth = with<&Dual<3>::variance>(sampled.depth, sampled.depth.variance + span * span / 12.0F);
        const Stratigraphy_sample section = layering(with<&Strata_point::depth>(sampled, depth), bedded, laminated);
        const Dual<3> patch = mottling_field(mottling, at, stream(2U));
        const float4 amounts = section.grade * metal::exp(stops * patch.value);
        const Rock_texture layered = resolve_mineral_fractions(shares * float4(0.0F, amounts.xyz), float4(0.0F, (section.unseen + stops * stops * patch.variance).xyz));
        const float coarse = purity * metal::min(amounts.w, 1.0F);
        const auto sorted = [&](const Rock_texture rock) { return crystallized(rock, lump.draw.x, coarse * lump.deviation); };
        const Rock_texture joined = fold(Steps<material_banded_partings>(), growing ? layered : sorted(layered), [&](const uint index, const Rock_texture rock) {
            return veneered(rock, partings[index], section, stream(3U + index));
        });
        return {section, growing ? sorted(joined) : joined, lump, amounts.w, coarse};
    };
    const Rock_section cut = section_at(float3(0.0F));
    const Rock_texture stained = ringed(cut.texture, rings, solid, kind_stream(material_banded_inclusions));
    const auto sown = [&](const uint index) {
        const material_inclusion kind = inclusions[index];
        const float available = kind.draping > 0.0F ? 1.0F : cut.porous;
        const bool present = kind.spacing * kind.size * kind.elongation * kind.occupancy > 0.0F;
        return Inclusion_population{
            .kind = kind, .porosity = available, .share = filled_share(kind, available), .field = kind_stream(index), .count = present ? Steps<material_inclusion_scales>(kind.scales).count : 0U
        };
    };
    const Rock_texture texture =
        fold_groups(Steps<material_banded_bodies>(), material_banded_inclusions, stained, sown, [&](const Inclusion_population population, const uint scale, const Rock_texture rock) {
            return included(rock, population, scale, point, face);
        });

    const material_constituent mean = body_of(cut, texture);
    const auto seen_through = [&] {
        const float reach = thickness > 0.0F ? metal::min(clarity, thickness) : clarity;
        const Rock_section buried = section_at(-outward * reach);
        const material_constituent ground = body_of(buried, buried.texture);
        const float3 extinction = (0.5F * reach) / metal::max(float3(mean.free_path), FLT_EPSILON);
        const float3 scattering = extinction / (1.0F + absorption_ratio(float3(mean.color)));
        return layer_reflectance(extinction - scattering, scattering, float3(ground.color));
    };
    const float power = (1.0F - texture.pores) * roughness_power(mean.roughness) + texture.wall_power;
    const auto made = with<&material_constituent::color, &material_constituent::roughness>(mean, clarity > 0.0F ? seen_through() : float3(mean.color), metal::sqrt(metal::sqrt(power)));
    const Layer lamina = cut.layers.lamina;
    const auto tread = [&] { return rise + along((saturate((lamina.place - 1.0F) / metal::max(riser, FLT_EPSILON) + 1.0F) - lamina.place) * lamina.thickness, face); };
    const auto weathered = [&] {
        const Dual<3> inside = saturate(cut.layers.bed.contact * safe_div(2.0F, cut.layers.bed.thickness));
        return along(squared(1.0F - inside) - 1.0F, face) * (recession * cut.layers.bed.resolved * unit_draws(int2(1, 0), cut.layers.bed.key).x);
    };
    const Dual<2> hollow = recession > 0.0F && layering.beds.thickness > 0.0F ? weathered() : Dual<2>(0.0F);
    const auto face_surface = surfaced(made, held.surface);
    const auto transmitted = [&] {
        const float3 extinction = 1.0F / metal::max(float3(made.free_path), FLT_EPSILON);
        const float3 albedo = shading::scattering_albedo(float3(made.color), 0.0F);
        const material_medium body{extinction * (1.0F - albedo), extinction * albedo, 0.0F, made.ior, 0.0F};
        return filled(face_surface, body, thickness);
    };
    return held.replaced(thickness > 0.0F ? transmitted() : face_surface, 1.0F, texture.dominant())
        .with<&Surface_state::pores, &Surface_state::element>(texture.pores, branch(held.element, lamina.key))
        .raised((split ? tread() : Dual<2>(0.0F)) + hollow - texture.depth + Dual<2>(mean.relief));
}

inline auto material_filling::operator()(const Surface_state held) const -> Surface_state {
    const float share = held.pores * opacity;
    const material_constituent filler{
        .color = color, .free_path = held.surface.subsurface_radius.rgb, .scattering = held.surface.subsurface.a, .roughness = roughness, .ior = held.surface.ior, .metalness = 0.0F, .relief = 0.0F
    };
    const auto level = [&] {
        return held.replaced(surfaced(filler, held.surface), share, held.constituent).with<&Surface_state::pores>(held.pores - share).raised(max(Dual<2>(-sag) - held.height, 0.0F));
    };
    return share > 0.0F ? level() : held;
}

inline auto material_banded_stone::operator()(const Surface_state held) const -> Surface_state {
    const material_fractures healed = cracks;
    const auto older = [&](const Surface_state host) { return rock(host); };
    const Surface_state sawn = slabs(held);
    const Surface_state filled = (healed.aperture > 0.0F ? fractured(healed, sawn, older) : older(sawn)) >> filling;
    const Dual<2> panel = margin.width > 0.0F ? coverage(held.edge + (margin.width + 0.5F * margin.shoulder), margin.shoulder) : Dual<2>(1.0F);
    const auto marked = [&](const Surface_state worked, const material_figure tool, const Dual<2> area, const uint index) {
        const auto cut = [&] {
            const Figure_relief marks = tool(worked.stock, branch(finish.seed, index));
            return worked.with<&Surface_state::surface>(roughened(worked.surface, marks.spread * (area.value * area.value), worked.stock)).raised(marks.height * area);
        };
        return tool.depth != 0.0F && area.value > 0.0F ? cut() : worked;
    };
    const Surface_state dressed = marked(filled.raised((panel - 1.0F) * margin.depth), margin.marks, 1.0F - panel, material_banded_tools);
    const Surface_state struck = fold(Steps<material_banded_tools>(), dressed, [&](const uint index, const Surface_state worked) { return marked(worked, tooling[index], panel, index); });
    const float reached = 1.0F - struck.pores;
    return with<&material_stone_finish::roughness>(finish, finish.roughness * metal::sqrt(metal::sqrt(reached)))(struck);
}

#endif
