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

enum { material_banded_minerals = 4, material_banded_partings = 2, material_banded_inclusions = 3, material_banded_tools = 2, material_mottling_octaves = 12, material_inclusion_scales = 8, material_banded_bodies = 16 };

typedef enum material_contact : uint32_t { material_contact_lamina, material_contact_bed } material_contact;

// --- [TYPES] ---------------------------------------------------------------------------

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

typedef struct ROLE(substance, 1.0F) material_banded {
    material_layering layering;
    material_banded_mineral minerals[material_banded_minerals];
    material_porosity porosity;
    float purity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the crystals holding one mineral, the rest being too fine to tell apart");
    material_grain grain;
    material_parting partings[material_banded_partings];
    material_mottling mottling;
    material_rings rings MEANING("Rings a mineral settled in as water soaked the rock from its joints, across the layers");
    material_inclusion inclusions[material_banded_inclusions];
    material_fracture_walls cleft MEANING("Shape of the break where the block is split along its layers, of no amplitude where it is sawn");
    float riser PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a layer its broken edge slopes over");
    float recession PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth weather hollows the softest bed out between its neighbors, 0 for a fresh face") USUAL(0.0F, 0.05F);
    float clarity PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth under the face from which the layers still show, 0 for an opaque body");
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

struct Rock_texture {
    float4 parts;
    float segregation;
    Dual<2> depth;
    float pores;
    float roughness;

    auto taken(const uint mineral, const float share) const -> Rock_texture { return with<&Rock_texture::parts>(*this, metal::mix(parts, float4(uint4(0U, 1U, 2U, 3U) == mineral), share)); }

    auto dominant() const -> uint {
        return fold(Steps<material_banded_minerals>(), 0U, [&](const uint index, const uint most) { return parts[index] > parts[most] ? index : most; });
    }
};

struct Inclusion_brood {
    material_inclusion kind;
    float porosity;
    float share;
    uint field;
    uint count;
};

struct Embedded {
    Dual_vector<3, 3> local;
    float radius;
    float fade;
    uint stream;

    auto level(const float elongation) const -> Dual<3> { return length(local * (1.0F / float3(elongation, 1.0F, elongation))); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MIXTURES]

static inline auto aggregated(const material_banded_mineral* const minerals, const float4 parts, const float segregation) -> material_constituent {
    struct Mean {
        metal::float3x4 lanes;
        float3 absorption;
    };

    const auto [lanes, absorption] = fold(Steps<material_banded_minerals>(), Mean{metal::float3x4(0.0F), float3(0.0F)}, [&](const uint index, const Mean sum) {
        const material_constituent one = minerals[index].body;
        return Mean{sum.lanes + parts[index] * metal::float3x4(float4(one.color, one.scattering), float4(one.free_path, one.metalness), float4(one.roughness, one.ior, one.relief, 0.0F)), sum.absorption + parts[index] * absorption_ratio(float3(one.color))};
    });
    return {.color = metal::mix(deep_reflectance(absorption, float3(1.0F)), lanes[0].rgb, segregation),
        .free_path = lanes[1].xyz,
        .scattering = lanes[0].w,
        .roughness = lanes[2].x,
        .ior = lanes[2].y,
        .metalness = lanes[1].w,
        .relief = lanes[2].z};
}

static inline auto censored(const float mean, const float variance) -> float2 {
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

static inline auto apportioned(const float4 amounts, const float4 unseen) -> Rock_texture {
    const metal::float3x2 each(censored(amounts.y, unseen.y), censored(amounts.z, unseen.z), censored(amounts.w, unseen.w));
    const metal::float2x3 found = metal::transpose(each);
    const float total = found[0].x + found[0].y + found[0].z;
    return {.parts = float4(metal::max(0.0F, 1.0F - total), found[0] / metal::max(1.0F, total)), .segregation = safe_div(metal::dot(found[0], found[1]), total), .depth = 0.0F, .pores = 0.0F, .roughness = 0.0F};
}

// --- [TEXTURE]

template <typename Layers>
static inline auto glimpsed(const Layers layers, const Strata_point at, const float3 inward) -> Layered {
    const Layered near = layers(at.displaced(inward * laguerre_nodes.x));
    const Layered far = layers(at.displaced(inward * laguerre_nodes.y));
    return with<&Layered::point, &Layered::grade>(near, at, near.grade * laguerre_weights.x + far.grade * laguerre_weights.y);
}

static inline auto crystallized(const Rock_texture rock, const float draw, const float share) -> Rock_texture {
    const float3 upper(rock.parts.y, rock.parts.y + rock.parts.z, rock.parts.y + rock.parts.z + rock.parts.w);
    const float4 held = metal::select(float4(0.0F), float4(1.0F), draw >= float4(upper.z, 0.0F, upper.xy) && draw < float4(INFINITY, upper));
    return with<&Rock_texture::parts>(rock, metal::mix(rock.parts, held, share));
}

static inline auto swing(const material_mottling mottling, const Strata_point at, const uint field) -> Dual<3> {
    constexpr float lacunarity = 2.0F;
    const Steps<material_mottling_octaves> steps(mottling.octaves);
    const auto patches = [&] {
        const float3 lengths = mottling.wavelength * float3(mottling.elongation.x, 1.0F, mottling.elongation.y);
        return fbm(field, {float(steps.count) - 1.0F, mottling.roughness, lacunarity}).scaled(1.0F / lengths)(at.place()) * octave_weight(steps, mottling.roughness);
    };
    return steps.count > 0U && mottling.wavelength > 0.0F ? patches() : Dual<3>(0.0F);
}

static inline auto veneered(const Rock_texture rock, const material_parting film, const Layered layers, const Surface_location stock, const uint field) -> Rock_texture {
    const Layer host = film.contact == material_contact_bed ? layers.bed : layers.lamina;
    const float4 draw = unit_draws(int2(host.nearest, 0), branch(field, film.contact == material_contact_bed ? 0U : layers.bed.key));
    const auto covered = [&] {
        const auto place = layers.point.place();
        const auto toothed = [&] {
            const float2 pitch(safe_div(1.0F, film.tooth), 0.0F);
            return (gradient_noise(branch(field, 1U)).scaled(pitch.xyx).shaped(smooth_step(-noise_deviation, noise_deviation))(place) - 0.5F) * film.suture;
        };
        const Dual<3> above = host.nearest == host.index ? host.contact : -host.contact;
        const Dual<2> distance = along(film.suture > 0.0F ? above - toothed() : above, stock);
        const float swell = film.swelling * gradient_noise(field).scaled(safe_div(1.0F, film.reach))(place).value;
        const Dual<2> reach(metal::max(0.0F, draw.y + swell) * film.thickness);
        const float pixel = metal::length(distance.slope);
        return host.resolved * metal::max(coverage(distance - reach, pixel).value - coverage(distance + reach, pixel).value, 0.0F);
    };
    return draw.x < film.occupancy ? rock.taken(film.mineral, covered()) : rock;
}

static inline auto ringed(const Rock_texture rock, const material_rings rings, const Strata_point at, const uint field) -> Rock_texture {
    constexpr float lacunarity = 2.0F;
    const Steps<material_mottling_octaves> steps(rings.octaves);
    const auto stained = [&] {
        const Dual<3> wave = fbm(field, {float(steps.count) - 1.0F, rings.roughness, lacunarity}).scaled(float3(1.0F / rings.wavelength))(at.place()) * octave_weight(steps, rings.roughness);
        const Dual<3> soaked = abs(wave) * (rings.wavelength / (math_tau * noise_deviation * rings.spacing));
        const Dual<3> order = rings.growth > 0.0F ? log(soaked * rings.growth + 1.0F) * (1.0F / metal::log(1.0F + rings.growth)) : soaked;
        const float width = metal::max(at.blur(order), metal::sqrt(FLT_EPSILON));
        const auto settled = [&](const float end) { return metal::floor(end) + metal::powr(metal::fract(end), rings.gathering + 1.0F); };
        const float mean = (settled(order.value + 0.5F * width) - settled(order.value - 0.5F * width)) / width;
        return rock.taken(rings.mineral, rings.share * metal::saturate(mean));
    };
    return steps.count > 0U && rings.spacing > 0.0F && rings.wavelength > 0.0F ? stained() : rock;
}

static inline auto embedded(const material_inclusion kind, const float height, const Strata_point at, const float porosity, const uint field, const uint stream) -> Embedded {
    const Dual<3> axes[] = {at.along, at.depth, at.strike};
    const float2 lean = metal::abs(bearing(metal::min(kind.tilt, M_PI_2_F)));
    const float3 cell = height * float3(kind.elongation, lean.x + kind.elongation * lean.y, kind.elongation);
    const auto near = Cells<>{{}, 1.0F, 0.0F}(placed(at.position() / cell).branched(stream));
    const float4 draw = unit_draws(near.first.cell, branch(stream, 1U));
    const float sites = metal::max(kind.cluster, 1.0F);
    const auto common = [&](const uint lane, const float3 lengths) { return gradient_noise(branch(field, lane)).scaled(1.0F / lengths)(at.position() / cell + near.first.from).value / noise_deviation; };
    const float shared = kind.alignment > 0.0F ? common(0U, float3(sites)) : 0.0F;
    const float crowd = kind.gathering > 0.0F ? metal::exp2(kind.gathering * (common(1U, float3(sites, 1.0F, sites)) - 0.5F * M_LN2_F * kind.gathering)) : 1.0F;
    const float turn = kind.tilt * metal::mix(2.0F * draw.z - 1.0F, metal::clamp(shared, -1.0F, 1.0F), kind.alignment);
    const float heading = math_tau * draw.y * (1.0F - kind.alignment);
    const float grown = 0.5F * kind.size * metal::sqrt(metal::saturate(1.0F - safe_div(draw.x, kind.occupancy * porosity * crowd, 1.0F)));
    return {.local = turned(float3(metal::sin(heading), 0.0F, metal::cos(heading)), turn) * Dual_vector<3, 3>::made([&](const int axis) { return axes[axis].mapped(-near.first.from[axis] * cell[axis], 1.0F); }),
        .radius = grown > 0.0F ? height * metal::min(grown, near.radius()) : 0.0F,
        .fade = metal::saturate(2.0F * near.wall(near.other, INFINITY).value),
        .stream = stream};
}

static inline auto draped(const material_inclusion kind, const Strata_point at, const uint field) -> Strata_point {
    const auto parted = [&] {
        const Embedded body = embedded(kind, kind.spacing, at, 1.0F, field, branch(field, 0U));
        const Dual<3> level = body.level(kind.elongation) / metal::max(body.radius, FLT_MIN);
        const Dual<3> squeeze = body.local[1] / max(level * level, 1.0F) * (-kind.draping * body.fade);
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

static inline auto included(const Rock_texture host, const Inclusion_brood brood, const uint scale, const Strata_point at, const Surface_location stock) -> Rock_texture {
    const material_inclusion kind = brood.kind;
    const auto held = [&](const float covered, const float crusted, const Dual<2> hole) {
        const float solid = covered * (1.0F - kind.openness);
        return with<&Rock_texture::depth, &Rock_texture::pores, &Rock_texture::roughness>(host.taken(kind.mineral, crusted * kind.concentration),
            max(host.depth * (1.0F - solid), hole),
            metal::mix(host.pores, kind.openness, covered),
            metal::mix(host.roughness, kind.openness * kind.roughness, covered));
    };
    const float height = kind.spacing * metal::exp2(-float(scale));
    const float seen = metal::saturate(0.5F * kind.size * height / stock.footprint());
    const float beyond = brood.share * (1.0F - seen);
    const auto resolved = [&] {
        const Embedded found = embedded(kind, height, at, brood.porosity, brood.field, branch(brood.field, scale));
        const auto opened = [&] {
            const Dual<3> ragged = gradient_noise(branch(found.stream, 2U)).scaled(1.0F / found.radius)(at.place()) * (kind.raggedness * found.radius);
            const Dual<3> body = found.level(kind.elongation) + ragged - found.radius;
            const Dual<3> hollow = kind.shell > 0.0F ? max(body, -(body + kind.shell * found.radius)) : body;
            const Dual<2> wall = along(kind.opening > 0.0F ? max(hollow, found.local[1] - found.radius * (1.0F - 2.0F * kind.opening)) : hollow, stock);
            const float covered = beyond + seen * coverage(wall).value;
            const float crusted = kind.rim > 0.0F ? beyond + seen * coverage(wall - Dual<2>(kind.rim)).value : covered;
            return held(covered, crusted, max(-wall, 0.0F) * (2.0F * kind.openness * seen));
        };
        return found.radius > 0.0F ? opened() : held(beyond, beyond, 0.0F);
    };
    return seen > 0.0F ? resolved() : held(brood.share, brood.share, 0.0F);
}

// --- [STAGES]

inline auto material_banded::operator()(const Surface_state held) const -> Surface_state {
    const auto stream = [&](const uint index) { return branch(layering.seed, uint(material_fold_generations) + index); };
    const bool split = cleft.amplitude > 0.0F;
    const Surface_location block{held.stock.point + float3(quarry), held.stock.dx, held.stock.dy};
    const Dual<2> rise = split ? along(broken_face(cleft, block, stream(0U)), block) : Dual<2>(0.0F);
    const float3 outward = safe_normalize(metal::cross(block.dx, block.dy));
    const Surface_location face{block.point + outward * rise.value, block.dx + outward * rise.slope.x, block.dy + outward * rise.slope.y};

    const Strata_point point = restored(layering, face);
    const auto kind_stream = [&](const uint index) { return stream(3U + uint(material_banded_partings) + index); };
    const Strata_point laid = fold(Steps<material_banded_inclusions>(), point, [&](const uint index, const Strata_point at) { return draped(inclusions[index], at, kind_stream(index)); });
    const Strata_point solid = undeformed(layering, face);
    const Crystal lump = crystal(grain, solid, stream(1U));
    const Strata_point sampled = laid.displaced(lump.travel * (lump.deviation * purity));
    const Gradings bedded = Gradings::of(minerals[1].beds, minerals[2].beds, minerals[3].beds, porosity.beds);
    const Gradings laminated = Gradings::of(minerals[1].laminae, minerals[2].laminae, minerals[3].laminae, porosity.laminae);
    const auto layered_at = [&](const Strata_point at) { return layering(at, bedded, laminated); };
    const Layered layers = clarity > 0.0F ? glimpsed(layered_at, sampled, outward * -clarity) : layered_at(sampled);
    const Dual<3> patch = swing(mottling, laid, stream(2U));
    const float4 shares(0.0F, minerals[1].share, minerals[2].share, minerals[3].share);
    const float4 stops = M_LN2_F * float4(minerals[1].swing, minerals[2].swing, minerals[3].swing, porosity.swing);
    const float4 grade = layers.grade * metal::exp(stops * patch.value);
    const Rock_texture layered = apportioned(shares * float4(0.0F, grade.xyz), float4(0.0F, (layers.unseen + stops * stops * patch.variance).xyz));
    const float coarse = purity * metal::min(grade.w, 1.0F);
    const Rock_texture crystalline = crystallized(layered, lump.draw.x, coarse * lump.deviation);
    const Rock_texture filmed = fold(Steps<material_banded_partings>(), crystalline, [&](const uint index, const Rock_texture rock) {
        return veneered(rock, partings[index], layers, face, stream(3U + index));
    });
    const Rock_texture stained = ringed(filmed, rings, solid, kind_stream(material_banded_inclusions));
    const auto sown = [&](const uint index) {
        const material_inclusion kind = inclusions[index];
        const float porous = kind.draping > 0.0F ? 1.0F : grade.w;
        const bool present = kind.spacing > 0.0F && kind.occupancy > 0.0F;
        return Inclusion_brood{.kind = kind, .porosity = porous, .share = filled_share(kind, porous), .field = kind_stream(index), .count = present ? Steps<material_inclusion_scales>(kind.scales).count : 0U};
    };
    const Rock_texture texture = fold_groups(Steps<material_banded_bodies>(), material_banded_inclusions, stained, sown, [&](const Inclusion_brood brood, const uint scale, const Rock_texture rock) {
        return included(rock, brood, scale, point, face);
    });

    const float unmixed = 1.0F - (1.0F - texture.segregation) * (1.0F - coarse * (1.0F - lump.deviation * lump.deviation));
    const material_constituent mean = grained(grain, lump, aggregated(minerals, texture.parts, unmixed));
    const auto made = with<&material_constituent::roughness>(mean, metal::max(mean.roughness, texture.roughness));
    const Layer lamina = layers.lamina;
    const auto tread = [&] { return rise + along((saturate((lamina.place - 1.0F) / metal::max(riser, FLT_EPSILON) + 1.0F) - lamina.place) * lamina.thickness, face); };
    const auto weathered = [&] {
        const Dual<3> inside = saturate(layers.bed.contact * safe_div(2.0F, layers.bed.thickness));
        return along(inside * (inside - 2.0F), face) * (recession * layers.bed.resolved * unit_draws(int2(1, 0), layers.bed.key).x);
    };
    const Dual<2> hollow = recession > 0.0F && layering.beds.thickness > 0.0F ? weathered() : Dual<2>(0.0F);
    return held.replaced(surfaced(made, held.surface), 1.0F, texture.dominant())
        .with<&Surface_state::pores, &Surface_state::element>(texture.pores, branch(held.element, lamina.key))
        .raised((split ? tread() : Dual<2>(0.0F)) + hollow - texture.depth + Dual<2>(mean.relief));
}

inline auto material_filling::operator()(const Surface_state held) const -> Surface_state {
    const float share = held.pores * opacity;
    const material_constituent filler{.color = color, .free_path = held.surface.subsurface_radius.rgb, .scattering = held.surface.subsurface.a, .roughness = roughness, .ior = held.surface.ior, .metalness = 0.0F, .relief = 0.0F};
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
    return finish(struck);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

#define EVEN .variation = 1.0F, .pinching = 1.0F
#define MINED(red, green, blue, path, shine) {.color = {red, green, blue}, .free_path = {path, 0.8F * (path), 0.7F * (path)}, .scattering = 1.0F, .roughness = shine, .ior = 1.6F}
#define FINISHED(shine) .finish = {.roughness = shine, .relief = 1.0F, .swell_pitch = 0.02F, .easing = 0.0002F}
#define SEALED(opening, red, green, blue) .filling = {.body = MINED(red, green, blue, 4.0e-4F, 0.1F), .margin = MINED(0.4F * (red), 0.3F * (green), 0.2F * (blue), 1.0e-4F, 0.14F), .alteration = {0.86F, 0.66F, 0.42F}, .alteration_strength = 0.5F, .alteration_reach = 0.004F, .alteration_spread = 1.0F, .opacity = 0.8F, .band = 0.001F, .batter = 0.2F, .margin_width = 0.2F * (opening), .margin_spread = 1.0F}, .aperture = opening, .aperture_spread = 0.7F, .scaling = 0.5F, .spread = 0.8F, .share = 0.7F, .sheets = 2U, .ratio = 0.5F, .taper = 0.5F, .segment = 0.2F, .zone = 1.0F, .curl_reach = 0.01F

// --- [LAYERS]

PRESET material_layering material_layering_schist = {
    .folds = {{.amplitude = 0.006F, .wavelength = 0.03F, .hinge = 0.2F, .persistence = 0.03F, .vergence = 0.5F, .roughness = 0.45F, .calm = 0.3F, .octaves = 4U},
        {.amplitude = 0.10F, .wavelength = 0.17F, .hinge = 0.6F, .persistence = 0.2F, .vergence = 0.35F, .cuspation = 0.2F, .roughness = 0.35F, .octaves = 2U},
        {.amplitude = 0.08F, .wavelength = 0.45F, .hinge = 1.5F, .persistence = 0.6F, .bearing = 0.6F, .octaves = 1U}},
    .beds = {.thickness = 1.0F, .extent = 10.0F},
    .laminae = {EVEN, .thickness = 0.0012F, .correlation = 0.25F, .extent = 26.0F, .gradation = 0.4F, .fading = 0.7F, .doublings = 7U, .seed = 1U},
    .inclination = 1.45F, .azimuth = 1.5708F, .seed = 4U
};

PRESET material_layering material_layering_gneiss = {
    .folds = {{.amplitude = 0.006F, .wavelength = 0.07F, .hinge = 0.4F, .persistence = 0.03F, .vergence = 0.6F, .roughness = 0.5F, .calm = 0.6F, .octaves = 3U},
        {.amplitude = 0.10F, .wavelength = 0.45F, .hinge = 1.5F, .persistence = 0.14F, .vergence = 0.6F, .cuspation = 0.25F, .roughness = 0.35F, .calm = 0.45F, .octaves = 3U},
        {.amplitude = 0.09F, .wavelength = 1.3F, .hinge = 3.0F, .persistence = 1.8F, .bearing = 0.4F, .octaves = 1U}},
    .beds = {.thickness = 2.0F, .extent = 10.0F},
    .laminae = {EVEN, .thickness = 0.0016F, .correlation = 0.3F, .extent = 40.0F, .gradation = 0.9F, .fading = 0.8F, .doublings = 8U, .seed = 2U},
    .inclination = 1.4F, .azimuth = 2.24F, .seed = 9U
};

PRESET material_layering material_layering_crust = {
    .folds = {{.amplitude = 0.003F, .wavelength = 0.018F, .hinge = 0.03F, .persistence = 0.012F, .cuspation = 0.5F, .roughness = 0.5F, .calm = 0.4F, .octaves = 4U},
        {.amplitude = 0.03F, .wavelength = 0.2F, .hinge = 0.3F, .persistence = 0.07F, .cuspation = 0.3F, .roughness = 0.5F, .calm = 0.55F, .octaves = 3U},
        {.amplitude = 0.04F, .wavelength = 1.4F, .hinge = 1.5F, .persistence = 0.8F, .octaves = 1U}},
    .beds = {.thickness = 1.0F, .extent = 10.0F},
    .laminae = {EVEN, .thickness = 0.0026F, .correlation = 0.42F, .extent = 12.0F, .gradation = 0.9F, .fading = 0.8F, .doublings = 6U, .seed = 3U},
    .inclination = 1.5F, .azimuth = 1.5708F, .seed = 21U
};

PRESET material_layering material_layering_agate = {
    .folds = {{.amplitude = 0.002F, .wavelength = 0.03F, .hinge = 0.04F, .persistence = 0.09F, .cuspation = 0.7F, .roughness = 0.35F, .calm = 0.4F, .octaves = 2U},
        {.amplitude = 0.09F, .wavelength = 0.3F, .hinge = 0.35F, .persistence = 0.3F, .cuspation = 0.35F, .roughness = 0.4F, .calm = 0.2F, .octaves = 3U},
        {.amplitude = 0.3F, .wavelength = 1.2F, .hinge = 1.4F, .persistence = 1.4F, .octaves = 1U}},
    .beds = {.thickness = 1.0F, .extent = 10.0F},
    .laminae = {EVEN, .thickness = 0.0034F, .correlation = 0.4F, .extent = 22.0F, .gradation = 0.9F, .fading = 0.7F, .doublings = 6U, .seed = 5U},
    .inclination = 1.35F, .azimuth = 2.4F, .seed = 61U
};

PRESET material_layering material_layering_botryoidal = {
    .folds = {{.amplitude = 0.003F, .wavelength = 0.014F, .hinge = 0.014F, .persistence = 0.02F, .cuspation = 0.9F, .roughness = 0.4F, .calm = 0.3F, .octaves = 2U},
        {.amplitude = 0.022F, .wavelength = 0.06F, .hinge = 0.06F, .persistence = 0.09F, .cuspation = 0.8F, .roughness = 0.4F, .octaves = 2U},
        {.amplitude = 0.08F, .wavelength = 0.4F, .hinge = 0.4F, .persistence = 0.5F, .octaves = 1U}},
    .beds = {.thickness = 1.0F, .extent = 10.0F},
    .laminae = {EVEN, .thickness = 0.0007F, .correlation = 0.3F, .extent = 40.0F, .gradation = 0.9F, .fading = 0.6F, .doublings = 6U, .seed = 11U},
    .inclination = 0.5F, .azimuth = 0.9F, .seed = 71U
};

PRESET material_layering material_layering_nodular = {
    .folds = {{.amplitude = 0.0008F, .wavelength = 0.012F, .hinge = 0.012F, .persistence = 0.02F, .cuspation = 0.6F, .roughness = 0.4F, .calm = 0.5F, .octaves = 2U},
        {.amplitude = 0.07F, .wavelength = 0.16F, .hinge = 0.16F, .persistence = 0.16F, .cuspation = 0.3F, .roughness = 0.35F, .octaves = 3U}},
    .beds = {.thickness = 1.0F, .extent = 10.0F},
    .laminae = {.thickness = 0.0008F, .variation = 1.0F, .correlation = 0.35F, .extent = 50.0F, .pinching = 0.5F, .gradation = 0.8F, .fading = 0.4F, .doublings = 6U, .seed = 13U},
    .inclination = 0.6F, .azimuth = 0.4F, .seed = 37U
};

PRESET material_layering material_layering_dune = {
    .folds = {{.amplitude = 0.0008F, .wavelength = 0.03F, .hinge = 0.06F, .persistence = 0.03F, .roughness = 0.5F, .calm = 0.4F, .octaves = 3U}, {.amplitude = 0.02F, .wavelength = 0.45F, .hinge = 0.6F, .persistence = 0.18F, .roughness = 0.3F, .octaves = 2U}},
    .beds = {.thickness = 0.10F, .variation = 0.88F, .correlation = 0.2F, .extent = 5.0F, .pinching = 1.2F, .doublings = 4U, .seed = 1U},
    .laminae = {.thickness = 0.004F, .variation = 0.8F, .correlation = 0.25F, .extent = 60.0F, .pinching = 0.6F, .gradation = 0.9F, .fading = 0.9F, .doublings = 5U, .seed = 5U},
    .inclination = 1.5F, .azimuth = 1.5708F, .foreset = 0.44F, .tangency = 0.45F, .wander = 0.8F, .seed = 83U
};

PRESET material_layering material_layering_marl = {
    .folds = {{.amplitude = 0.003F, .wavelength = 0.06F, .hinge = 0.08F, .persistence = 0.04F, .roughness = 0.5F, .octaves = 3U}},
    .beds = {EVEN, .thickness = 0.06F, .correlation = 0.3F, .extent = 9.0F, .doublings = 4U, .seed = 7U},
    .laminae = {EVEN, .thickness = 0.006F, .correlation = 0.3F, .extent = 14.0F, .gradation = 1.0F, .fading = 0.5F, .doublings = 5U, .seed = 8U},
    .inclination = 1.5F, .azimuth = 1.5708F, .seed = 57U
};

PRESET material_layering material_layering_cleavage = {
    .folds = {{.amplitude = 0.0004F, .wavelength = 0.02F, .hinge = 0.05F, .persistence = 0.02F, .roughness = 0.6F, .octaves = 4U}, {.amplitude = 0.003F, .wavelength = 0.3F, .hinge = 0.4F, .persistence = 0.5F, .roughness = 0.3F, .octaves = 2U}},
    .beds = {.thickness = 1.0F, .extent = 10.0F},
    .laminae = {EVEN, .thickness = 0.0014F, .correlation = 0.3F, .extent = 200.0F, .doublings = 5U, .seed = 5U},
    .inclination = 0.012F, .azimuth = 0.6F, .seed = 91U
};

// --- [BODIES]

#define VOIDS(pitch, taken) {.spacing = pitch, .elongation = 2.6F, .size = 0.42F, .occupancy = taken, .gathering = 1.0F, .cluster = 8.0F, .raggedness = 0.7F, .tilt = 0.6F, .alignment = 0.85F, .rim = 0.0004F, .openness = 1.0F, .roughness = 0.8F, .concentration = 0.3F, .scales = 4U, .mineral = 3U}

PRESET material_inclusion material_inclusion_pisoid = {.spacing = 0.09F, .elongation = 1.8F, .size = 0.6F, .occupancy = 0.10F, .gathering = 2.0F, .cluster = 8.0F, .raggedness = 0.5F, .tilt = 0.4F, .draping = 0.9F, .rim = 0.001F, .concentration = 0.6F, .scales = 1U, .mineral = 3U};
PRESET material_inclusion material_inclusion_reed = {.spacing = 0.03F, .elongation = 0.16F, .size = 0.8F, .occupancy = 0.45F, .gathering = 1.0F, .cluster = 8.0F, .raggedness = 0.25F, .tilt = 0.35F, .alignment = 0.7F, .rim = 0.0012F, .openness = 1.0F, .roughness = 0.9F, .concentration = 0.5F, .scales = 2U, .mineral = 3U};
PRESET material_inclusion material_inclusion_valve = {.spacing = 0.012F, .elongation = 2.2F, .size = 0.5F, .occupancy = 0.35F, .gathering = 1.5F, .cluster = 8.0F, .raggedness = 0.15F, .tilt = 1.2F, .shell = 0.25F, .opening = 0.5F, .concentration = 0.85F, .scales = 3U, .mineral = 3U};
PRESET material_inclusion material_inclusion_crinoid = {.spacing = 0.02F, .elongation = 1.0F, .size = 0.32F, .occupancy = 0.2F, .gathering = 1.0F, .cluster = 8.0F, .raggedness = 0.08F, .tilt = 1.5F, .shell = 0.3F, .concentration = 0.8F, .scales = 2U, .mineral = 3U};
PRESET material_inclusion material_inclusion_hash = {.spacing = 0.006F, .elongation = 1.7F, .size = 0.5F, .occupancy = 0.5F, .raggedness = 0.8F, .tilt = 1.2F, .concentration = 0.6F, .scales = 2U, .mineral = 1U};
PRESET material_inclusion material_inclusion_ooid = {.spacing = 0.0011F, .elongation = 1.0F, .size = 0.95F, .occupancy = 4.0F, .raggedness = 0.06F, .tilt = 0.6F, .concentration = 0.8F, .scales = 1U, .mineral = 1U};
PRESET material_inclusion material_inclusion_lens = {.spacing = 0.03F, .elongation = 2.8F, .size = 0.4F, .occupancy = 0.10F, .gathering = 2.0F, .cluster = 8.0F, .raggedness = 0.4F, .draping = 1.0F, .rim = 0.0004F, .concentration = 0.8F, .scales = 1U, .mineral = 1U};

// --- [MARBLES]

PRESET material_banded_stone material_banded_stone_cipollino = {
    .rock = {.layering = material_layering_schist, .minerals = {{.body = MINED(0.72F, 0.74F, 0.69F, 4.6e-4F, 0.1F)}, {.body = MINED(0.065F, 0.115F, 0.08F, 7.0e-5F, 0.17F), .share = 0.27F, .swing = 1.4F, .laminae = {.contrast = 1.6F, .coherence = 0.16F}}, {.body = MINED(0.27F, 0.25F, 0.055F, 8.0e-5F, 0.12F), .share = 0.09F, .swing = -1.8F, .laminae = {.contrast = 3.0F, .coherence = 0.2F}}, {.body = MINED(0.34F, 0.45F, 0.47F, 2.0e-4F, 0.12F), .share = 0.30F, .swing = -1.2F, .laminae = {.contrast = 1.6F, .coherence = 0.3F}}}, .porosity = {.laminae = {.contrast = 0.5F, .coherence = 0.3F}},
        .purity = 1.0F, .grain = {.size = 0.0011F, .elongation = 0.9F, .shade = 0.3F}, .mottling = {.wavelength = 0.012F, .elongation = {5.0F, 5.0F}, .roughness = 0.75F, .octaves = 4U}},
    FINISHED(0.0F)
};

PRESET material_banded_stone material_banded_stone_palissandro = {
    .rock = {.layering = material_layering_gneiss, .minerals = {{.body = MINED(0.64F, 0.47F, 0.4F, 4.6e-4F, 0.12F)}, {.body = MINED(0.036F, 0.023F, 0.026F, 5.0e-5F, 0.09F), .share = 0.42F, .swing = 3.0F, .laminae = {.contrast = 2.8F, .coherence = 0.3F}}, {.body = MINED(0.42F, 0.24F, 0.17F, 2.0e-4F, 0.13F), .share = 0.16F, .swing = -3.0F, .laminae = {.contrast = 2.0F, .coherence = 0.3F}}, {.body = {.color = {0.66F, 0.38F, 0.1F}, .free_path = {2.0e-4F, 1.0e-4F, 5.0e-5F}, .scattering = 1.0F, .roughness = 0.24F, .ior = 1.6F, .metalness = 0.7F}}},
        .purity = 0.5F, .grain = {.size = 0.0006F, .elongation = 0.5F, .shade = 0.2F},
        .partings = {{.thickness = 0.0007F, .occupancy = 0.22F, .reach = 0.1F, .swelling = 3.0F, .mineral = 1U}, {.thickness = 0.005F, .occupancy = 0.02F, .reach = 0.03F, .swelling = 4.0F, .mineral = 3U}},
        .mottling = {.wavelength = 0.025F, .elongation = {10.0F, 10.0F}, .roughness = 0.75F, .octaves = 7U}},
    .cracks = {SEALED(0.0018F, 0.62F, 0.4F, 0.3F), .walls = {.amplitude = 0.02F, .reach = 0.4F, .hurst = 0.8F}, .across = 0.6F, .along = 0.9F, .down = 0.9F, .attitude = {.strike = 1.7F, .lean = 0.2F}, .turn = 0.3F, .slip = 3.0F, .seed = 5U},
    FINISHED(0.0F)
};

PRESET material_banded material_banded_quartzite = {
    .layering = material_layering_marl, .minerals = {{.body = MINED(0.52F, 0.45F, 0.35F, 1.2e-3F, 0.3F)}, {.body = MINED(0.15F, 0.15F, 0.11F, 1.0e-4F, 0.38F), .share = 0.08F, .swing = 2.6F, .beds = {.contrast = 0.4F, .coherence = 0.3F}, .laminae = {.contrast = 0.5F, .coherence = 0.3F}}, {.body = MINED(0.42F, 0.31F, 0.19F, 2.0e-4F, 0.34F), .share = 0.2F, .swing = -1.0F, .beds = {.contrast = 0.4F, .coherence = 0.3F}, .laminae = {.contrast = 0.5F, .coherence = 0.3F}}, {.body = MINED(0.66F, 0.63F, 0.56F, 2.0e-3F, 0.26F), .share = 0.25F, .swing = 1.6F, .beds = {.contrast = 0.3F, .coherence = 0.3F}, .laminae = {.contrast = 0.5F, .coherence = 0.3F}}}, .porosity = {.beds = {.contrast = 0.8F, .coherence = 0.3F}, .laminae = {.contrast = 0.6F, .coherence = 0.3F}},
    .purity = 0.4F, .grain = {.size = 0.001F, .elongation = 0.9F, .shade = 0.12F}, .mottling = {.wavelength = 0.016F, .elongation = {2.5F, 2.5F}, .roughness = 0.75F, .octaves = 6U}, .inclusions = {material_inclusion_lens}, .clarity = 0.0015F
};

// --- [TRAVERTINES]

#define TRAVERTINE(pitch, taken, crust, shrub, silt, spar) .layering = material_layering_crust, .minerals = {{.body = crust}, {.body = shrub, .share = 0.34F, .swing = 2.4F, .laminae = {.contrast = 1.3F, .coherence = 0.32F}}, {.body = silt, .share = 0.22F, .swing = -2.0F, .laminae = {.contrast = 1.8F, .coherence = 0.4F}}, {.body = spar, .share = 0.10F, .swing = 1.2F, .laminae = {.contrast = 1.4F, .coherence = 0.35F}}}, .porosity = {.swing = 1.5F, .laminae = {.contrast = 3.0F, .coherence = 0.5F}}, .purity = 0.35F, .grain = {.size = 0.0006F, .elongation = 1.3F, .shade = 0.2F}, .mottling = {.wavelength = 0.03F, .elongation = {3.0F, 3.0F}, .roughness = 0.74F, .octaves = 8U}, .inclusions = {VOIDS(pitch, taken), material_inclusion_pisoid}

PRESET material_banded_stone material_banded_stone_travertine_noce = {
    .rock = {TRAVERTINE(0.014F, 0.5F, MINED(0.62F, 0.42F, 0.36F, 5.0e-4F, 0.42F), MINED(0.105F, 0.04F, 0.033F, 1.0e-4F, 0.48F), MINED(0.26F, 0.2F, 0.2F, 1.0e-4F, 0.45F), MINED(0.75F, 0.6F, 0.48F, 6.0e-4F, 0.38F))},
    FINISHED(0.42F)
};
PRESET material_banded_stone material_banded_stone_travertine_giallo = {
    .rock = {TRAVERTINE(0.014F, 0.4F, MINED(0.77F, 0.49F, 0.27F, 6.0e-4F, 0.42F), MINED(0.46F, 0.17F, 0.09F, 2.0e-4F, 0.46F), MINED(0.5F, 0.32F, 0.07F, 2.0e-4F, 0.45F), MINED(0.8F, 0.58F, 0.44F, 6.0e-4F, 0.38F)), .quarry = {7.0F, 0.0F, 3.0F}},
    FINISHED(0.4F)
};
PRESET material_banded_stone material_banded_stone_travertine_classico = {
    .rock = {TRAVERTINE(0.0075F, 0.8F, MINED(0.58F, 0.51F, 0.43F, 6.0e-4F, 0.45F), MINED(0.3F, 0.235F, 0.17F, 2.0e-4F, 0.5F), MINED(0.34F, 0.32F, 0.29F, 2.0e-4F, 0.5F), MINED(0.68F, 0.62F, 0.54F, 8.0e-4F, 0.4F)), .quarry = {19.0F, 4.0F, 0.0F}},
    FINISHED(0.6F)
};
PRESET material_banded_stone material_banded_stone_travertine_navona = {
    .slabs = {.dip = 1.48F},
    .rock = {TRAVERTINE(0.011F, 0.9F, MINED(0.6F, 0.5F, 0.37F, 8.0e-4F, 0.12F), MINED(0.36F, 0.25F, 0.15F, 2.0e-4F, 0.16F), MINED(0.42F, 0.37F, 0.3F, 2.0e-4F, 0.15F), MINED(0.7F, 0.62F, 0.5F, 1.2e-3F, 0.1F)), .quarry = {31.0F, 9.0F, 5.0F}},
    .filling = {.color = {0.5F, 0.41F, 0.3F}, .opacity = 1.0F, .roughness = 0.35F, .sag = 2.0e-4F}, FINISHED(0.0F)
};
PRESET material_banded_stone material_banded_stone_tufa = {
    .rock = {.layering = material_layering_crust, .minerals = {{.body = MINED(0.52F, 0.43F, 0.31F, 3.0e-4F, 0.8F)}, {.body = MINED(0.27F, 0.18F, 0.1F, 1.0e-4F, 0.85F), .share = 0.3F, .swing = 2.0F, .laminae = {.contrast = 1.3F, .coherence = 0.32F}}, {.body = MINED(0.36F, 0.32F, 0.25F, 1.0e-4F, 0.85F), .share = 0.25F, .swing = 1.0F, .laminae = {.contrast = 1.8F, .coherence = 0.4F}}, {.body = MINED(0.62F, 0.55F, 0.44F, 5.0e-4F, 0.75F), .share = 0.1F, .swing = -1.0F, .laminae = {.contrast = 1.4F, .coherence = 0.35F}}}, .porosity = {.swing = 2.0F, .laminae = {.contrast = 3.0F, .coherence = 0.5F}},
        .purity = 0.5F, .grain = {.size = 0.0009F, .elongation = 1.0F, .shade = 0.25F, .relief = 2.5e-4F}, .mottling = {.wavelength = 0.03F, .elongation = {1.6F, 1.6F}, .roughness = 0.75F, .octaves = 7U},
        .inclusions = {VOIDS(0.024F, 1.6F), material_inclusion_reed, material_inclusion_pisoid}, .cleft = {.amplitude = 0.008F, .reach = 0.12F, .hurst = 0.7F}, .riser = 0.8F, .quarry = {43.0F, 2.0F, 8.0F}},
    FINISHED(0.8F)
};

// --- [LIMESTONES]

#define SHELLY(ground, clay, residue, spar) .layering = material_layering_marl, .minerals = {{.body = ground}, {.body = clay, .share = 0.22F, .swing = 1.6F, .beds = {.contrast = 0.4F, .coherence = 0.3F}, .laminae = {.contrast = 0.5F, .coherence = 0.3F}}, {.body = residue, .share = 0.1F, .swing = 1.0F, .beds = {.contrast = 0.4F, .coherence = 0.3F}, .laminae = {.contrast = 0.5F, .coherence = 0.3F}}, {.body = spar, .share = 0.06F, .swing = -0.8F, .beds = {.contrast = 0.3F, .coherence = 0.3F}, .laminae = {.contrast = 0.5F, .coherence = 0.3F}}}, .porosity = {.swing = 1.2F, .beds = {.contrast = 0.8F, .coherence = 0.3F}, .laminae = {.contrast = 0.6F, .coherence = 0.3F}}, .purity = 0.3F, .grain = {.size = 0.0005F, .elongation = 1.0F, .shade = 0.12F}, .mottling = {.wavelength = 0.05F, .elongation = {2.0F, 2.0F}, .roughness = 0.72F, .octaves = 7U}

PRESET material_banded_stone material_banded_stone_limestone_shell = {
    .rock = {SHELLY(MINED(0.45F, 0.4F, 0.35F, 5.0e-4F, 0.45F), MINED(0.29F, 0.25F, 0.21F, 2.0e-4F, 0.5F), MINED(0.2F, 0.18F, 0.16F, 1.0e-4F, 0.5F), MINED(0.62F, 0.58F, 0.52F, 9.0e-4F, 0.35F)), .inclusions = {material_inclusion_valve, material_inclusion_crinoid, material_inclusion_hash}},
    FINISHED(0.45F)
};
PRESET material_banded_stone material_banded_stone_limestone_stylolite = {
    .rock = {SHELLY(MINED(0.5F, 0.44F, 0.36F, 6.0e-4F, 0.1F), MINED(0.36F, 0.3F, 0.23F, 2.0e-4F, 0.12F), MINED(0.11F, 0.085F, 0.07F, 5.0e-5F, 0.2F), MINED(0.64F, 0.59F, 0.52F, 1.0e-3F, 0.08F)), .partings = {{.thickness = 0.0011F, .occupancy = 0.8F, .reach = 0.06F, .swelling = 1.2F, .suture = 0.007F, .tooth = 0.005F, .contact = material_contact_bed, .mineral = 2U}}, .inclusions = {material_inclusion_valve, material_inclusion_hash}, .quarry = {13.0F, 5.0F, 0.0F}},
    .cracks = {SEALED(0.0008F, 0.62F, 0.57F, 0.5F), .walls = {.amplitude = 0.006F, .reach = 0.15F, .hurst = 0.8F}, .across = 0.25F, .along = 0.3F, .down = 0.3F, .attitude = {.strike = 1.3F, .lean = 0.3F}, .turn = 0.7F, .seed = 8U},
    FINISHED(0.0F)
};
PRESET material_banded_stone material_banded_stone_limestone_oolitic = {
    .rock = {.layering = material_layering_marl,
        .minerals = {{.body = {.color = {0.52F, 0.475F, 0.4F}, .free_path = {9.0e-4F, 7.2e-4F, 6.3e-4F}, .scattering = 1.0F, .roughness = 0.5F, .ior = 1.6F}},
            {.body = {.color = {0.7F, 0.665F, 0.59F}, .free_path = {4.0e-4F, 3.2e-4F, 2.8e-4F}, .scattering = 1.0F, .roughness = 0.62F, .ior = 1.6F}, .share = 0.12F, .swing = 0.4F, .beds = {.contrast = 0.3F, .coherence = 0.3F}, .laminae = {.contrast = 0.3F, .coherence = 0.3F}},
            {.body = {.color = {0.4F, 0.33F, 0.24F}, .free_path = {2.0e-4F, 1.6e-4F, 1.4e-4F}, .scattering = 1.0F, .roughness = 0.6F, .ior = 1.6F}, .share = 0.08F, .swing = 1.2F, .beds = {.contrast = 0.5F, .coherence = 0.3F}, .laminae = {.contrast = 0.4F, .coherence = 0.3F}},
            {.body = {.color = {0.74F, 0.71F, 0.65F}, .free_path = {9.0e-4F, 7.2e-4F, 6.3e-4F}, .scattering = 1.0F, .roughness = 0.4F, .ior = 1.6F}, .share = 0.05F, .swing = -0.6F}},
        .porosity = {.swing = 0.8F, .beds = {.contrast = 0.6F, .coherence = 0.3F}, .laminae = {.contrast = 0.5F, .coherence = 0.3F}},
        .purity = 0.2F, .grain = {.size = 0.0004F, .elongation = 1.0F, .shade = 0.08F, .relief = 5.0e-5F},
        .mottling = {.wavelength = 0.08F, .elongation = {2.5F, 2.5F}, .roughness = 0.7F, .octaves = 6U},
        .inclusions = {material_inclusion_ooid, material_inclusion_valve}, .quarry = {17.0F, 3.0F, 9.0F}},
    .finish = {.roughness = 0.55F, .relief = 1.0F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

// --- [ONYXES]

#define CRUSTED(clear, second, third, milk, second_share, third_share, milk_share) .layering = material_layering_agate, .minerals = {{.body = clear}, {.body = second, .share = second_share, .swing = 1.4F, .laminae = {.contrast = 1.6F, .coherence = 0.34F}}, {.body = third, .share = third_share, .swing = -0.8F, .laminae = {.contrast = 2.2F, .coherence = 0.3F}}, {.body = milk, .share = milk_share, .swing = -2.4F, .laminae = {.contrast = 2.4F, .coherence = 0.34F}}}, .porosity = {.swing = 1.5F, .laminae = {.contrast = 1.0F, .coherence = 0.5F}}, .purity = 0.3F, .grain = {.size = 0.0016F, .elongation = 3.0F, .shade = 0.12F}, .partings = {{.thickness = 0.0006F, .occupancy = 0.06F, .reach = 0.2F, .swelling = 2.0F, .mineral = 3U}}, .mottling = {.wavelength = 0.04F, .elongation = {5.0F, 5.0F}, .roughness = 0.72F, .octaves = 6U}, .clarity = 0.004F

PRESET material_banded_stone material_banded_stone_onyx = {
    .rock = {CRUSTED(MINED(0.7F, 0.69F, 0.67F, 6.0e-3F, 0.05F), MINED(0.4F, 0.375F, 0.36F, 1.6e-2F, 0.04F), MINED(0.42F, 0.47F, 0.52F, 1.2e-2F, 0.04F), MINED(0.9F, 0.89F, 0.88F, 2.0e-3F, 0.06F), 0.42F, 0.08F, 0.28F)},
    FINISHED(0.0F)
};
PRESET material_banded_stone material_banded_stone_onyx_amber = {
    .rock = {CRUSTED(MINED(0.68F, 0.52F, 0.41F, 6.0e-3F, 0.05F), MINED(0.38F, 0.085F, 0.01F, 5.0e-3F, 0.04F), MINED(0.14F, 0.022F, 0.005F, 2.0e-3F, 0.05F), MINED(0.4F, 0.31F, 0.2F, 4.0e-3F, 0.07F), 0.5F, 0.16F, 0.18F), .quarry = {5.0F, 8.0F, 2.0F}},
    .cracks = {SEALED(0.0016F, 0.74F, 0.46F, 0.24F), .walls = {.amplitude = 0.03F, .reach = 0.3F, .hurst = 0.8F}, .across = 0.35F, .along = 0.9F, .down = 0.9F, .attitude = {.strike = 0.45F, .lean = 0.3F}, .turn = 0.35F, .slip = 5.0F, .seed = 6U},
    FINISHED(0.0F)
};

// --- [CHALCEDONIES]

PRESET material_banded_stone material_banded_stone_agate = {
    .rock = {.layering = material_layering_nodular,
        .minerals = {{.body = {.color = {0.36F, 0.345F, 0.34F}, .free_path = {6.0e-3F, 5.4e-3F, 5.0e-3F}, .scattering = 1.0F, .roughness = 0.04F, .ior = 1.54F}},
            {.body = {.color = {0.78F, 0.77F, 0.75F}, .free_path = {8.0e-4F, 7.6e-4F, 7.2e-4F}, .scattering = 1.0F, .roughness = 0.05F, .ior = 1.54F}, .share = 0.24F, .swing = -1.2F, .laminae = {.contrast = 2.0F, .coherence = 0.3F}},
            {.body = {.color = {0.3F, 0.07F, 0.02F}, .free_path = {2.4e-3F, 9.0e-4F, 4.0e-4F}, .scattering = 1.0F, .roughness = 0.04F, .ior = 1.54F}, .share = 0.2F, .swing = 1.8F, .laminae = {.contrast = 2.6F, .coherence = 0.36F}},
            {.body = {.color = {0.13F, 0.16F, 0.2F}, .free_path = {4.0e-3F, 4.4e-3F, 5.0e-3F}, .scattering = 1.0F, .roughness = 0.04F, .ior = 1.54F}, .share = 0.22F, .swing = 0.6F, .laminae = {.contrast = 1.8F, .coherence = 0.34F}}},
        .purity = 0.1F, .grain = {.size = 0.0006F, .elongation = 2.0F, .shade = 0.06F},
        .mottling = {.wavelength = 0.05F, .elongation = {3.0F, 3.0F}, .roughness = 0.6F, .octaves = 5U}, .clarity = 0.002F},
    .finish = {.relief = 1.0F, .swell_pitch = 0.02F, .easing = 0.0002F}
};
PRESET material_banded_stone material_banded_stone_malachite = {
    .rock = {.layering = material_layering_botryoidal,
        .minerals = {{.body = {.color = {0.052F, 0.27F, 0.14F}, .free_path = {9.0e-5F, 1.6e-4F, 1.2e-4F}, .scattering = 1.0F, .roughness = 0.07F, .ior = 1.78F}},
            {.body = {.color = {0.006F, 0.075F, 0.04F}, .free_path = {4.0e-5F, 7.0e-5F, 5.0e-5F}, .scattering = 1.0F, .roughness = 0.06F, .ior = 1.78F}, .share = 0.36F, .swing = 1.0F, .laminae = {.contrast = 1.8F, .coherence = 0.26F}},
            {.body = {.color = {0.24F, 0.55F, 0.36F}, .free_path = {2.0e-4F, 3.4e-4F, 2.6e-4F}, .scattering = 1.0F, .roughness = 0.1F, .ior = 1.72F}, .share = 0.22F, .swing = -1.2F, .laminae = {.contrast = 1.8F, .coherence = 0.28F}},
            {.body = {.color = {0.0025F, 0.016F, 0.011F}, .free_path = {3.0e-5F, 4.0e-5F, 4.0e-5F}, .scattering = 1.0F, .roughness = 0.06F, .ior = 1.8F}, .share = 0.06F, .swing = 1.6F, .laminae = {.contrast = 2.8F, .coherence = 0.2F}}},
        .purity = 0.15F, .grain = {.size = 0.0005F, .elongation = 4.0F, .shade = 0.18F},
        .mottling = {.wavelength = 0.03F, .elongation = {4.0F, 4.0F}, .roughness = 0.65F, .octaves = 5U}},
    .finish = {.relief = 1.0F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

// --- [SANDSTONES]

#define SANDY(quartz, iron, silt, feldspar) .layering = material_layering_dune, .minerals = {{.body = quartz}, {.body = iron, .share = 0.24F, .swing = 0.7F, .beds = {.contrast = 0.5F, .coherence = 0.3F}, .laminae = {.contrast = 0.8F, .coherence = 0.2F}}, {.body = silt, .share = 0.07F, .swing = 0.5F, .beds = {.contrast = 0.5F, .coherence = 0.3F}, .laminae = {.contrast = 0.9F, .coherence = 0.3F}}, {.body = feldspar, .share = 0.18F, .swing = -0.4F, .beds = {.contrast = 0.4F, .coherence = 0.3F}, .laminae = {.contrast = 0.8F, .coherence = 0.3F}}}, .purity = 0.8F, .grain = {.size = 0.0003F, .elongation = 0.9F, .shade = 0.4F, .relief = 1.6e-4F}, .mottling = {.wavelength = 0.05F, .elongation = {6.0F, 6.0F}, .roughness = 0.65F, .octaves = 6U}
#define BUFF SANDY(MINED(0.56F, 0.44F, 0.31F, 3.0e-4F, 0.72F), MINED(0.27F, 0.135F, 0.07F, 1.0e-4F, 0.8F), MINED(0.2F, 0.15F, 0.11F, 1.0e-4F, 0.75F), MINED(0.74F, 0.68F, 0.57F, 6.0e-4F, 0.6F))

PRESET material_banded_stone material_banded_stone_sandstone = {.rock = {BUFF}, FINISHED(0.7F)};
PRESET material_banded_stone material_banded_stone_sandstone_red = {
    .rock = {SANDY(MINED(0.375F, 0.142F, 0.074F, 2.0e-4F, 0.72F), MINED(0.15F, 0.044F, 0.026F, 5.0e-5F, 0.8F), MINED(0.16F, 0.08F, 0.055F, 1.0e-4F, 0.75F), MINED(0.56F, 0.38F, 0.27F, 5.0e-4F, 0.6F)), .quarry = {23.0F, 6.0F, 0.0F}},
    FINISHED(0.7F)
};
PRESET material_banded_stone material_banded_stone_sandstone_picture = {
    .rock = {BUFF, .rings = {.spacing = 0.006F, .growth = 0.16F, .wavelength = 0.5F, .roughness = 0.4F, .octaves = 4U, .gathering = 2.5F, .share = 0.75F, .mineral = 1U}, .quarry = {29.0F, 1.0F, 4.0F}},
    FINISHED(0.7F)
};
PRESET material_banded_stone material_banded_stone_sandstone_split = {
    .rock = {BUFF, .cleft = {.amplitude = 0.009F, .reach = 0.12F, .hurst = 0.75F, .ductility = 0.1F}, .riser = 0.5F, .quarry = {2.0F, 0.7F, 1.0F}},
    FINISHED(0.75F)
};
PRESET material_banded_stone material_banded_stone_sandstone_weathered = {
    .rock = {BUFF, .cleft = {.amplitude = 0.012F, .reach = 0.25F, .hurst = 0.75F, .ductility = 0.6F}, .riser = 1.0F, .recession = 0.035F, .quarry = {2.0F, 3.3F, 1.0F}},
    FINISHED(0.8F)
};
PRESET material_banded_stone material_banded_stone_sandstone_pecked = {
    .rock = {BUFF, .quarry = {2.0F, 1.4F, 1.0F}}, .tooling = {{.pitch = {0.025F, 0.025F}, .depth = -0.004F, .rounding = 0.5F, .scatter = 0.9F, .spread = 0.5F}, {.pitch = {0.006F, 0.006F}, .depth = -6.0e-4F, .rounding = 0.5F, .scatter = 1.0F, .spread = 0.8F}},
    .finish = {.roughness = 0.8F, .relief = 1.0F, .swell_pitch = 0.02F, .bruising = 0.6F, .easing = 0.0002F}
};
PRESET material_banded_stone material_banded_stone_sandstone_chiseled = {
    .rock = {BUFF, .quarry = {2.0F, 2.1F, 1.0F}}, .tooling = {{.pitch = {0.005F, 0.018F}, .depth = -0.0014F, .direction = 0.5F, .stagger = 0.5F, .flattening = -0.6F, .rounding = 0.2F, .scatter = 0.35F, .spread = 0.4F}},
    .finish = {.roughness = 0.78F, .relief = 1.0F, .swell_pitch = 0.02F, .bruising = 0.4F, .easing = 0.0002F}
};

// --- [SLATES]

#define CLEAVED(clay, carbon, rust, silt) .layering = material_layering_cleavage, .minerals = {{.body = clay}, {.body = carbon, .share = 0.45F, .swing = -1.2F, .laminae = {.contrast = 0.9F, .coherence = 0.2F}}, {.body = rust, .share = 0.02F, .swing = 2.6F, .laminae = {.contrast = 1.8F, .coherence = 0.2F}}, {.body = silt, .share = 0.12F, .swing = 1.6F, .laminae = {.contrast = 1.2F, .coherence = 0.2F}}}, .purity = 0.8F, .grain = {.size = 0.0004F, .elongation = 0.2F, .shade = 0.35F, .relief = 6.0e-5F}, .mottling = {.wavelength = 0.05F, .elongation = {9.0F, 1.0F}, .roughness = 0.75F, .octaves = 6U}, .inclusions = {{.spacing = 0.02F, .elongation = 3.0F, .size = 0.35F, .occupancy = 0.3F, .gathering = 1.0F, .cluster = 8.0F, .raggedness = 0.8F, .concentration = 0.8F, .scales = 3U, .mineral = 3U}}
#define BLUESTONE CLEAVED(MINED(0.108F, 0.1F, 0.093F, 5.0e-5F, 0.46F), MINED(0.058F, 0.06F, 0.064F, 5.0e-5F, 0.42F), MINED(0.24F, 0.125F, 0.055F, 5.0e-5F, 0.7F), MINED(0.23F, 0.215F, 0.19F, 5.0e-5F, 0.36F))
#define RUSTING .cracks = {SEALED(0.0013F, 0.42F, 0.39F, 0.33F), .walls = {.amplitude = 0.02F, .reach = 0.3F, .hurst = 0.75F}, .across = 0.5F, .along = 0.8F, .down = 0.6F, .attitude = {.strike = 1.2F, .lean = 0.2F}, .turn = 0.5F, .slip = 2.0F, .seed = 15U}

PRESET material_banded_stone material_banded_stone_slate = {.rock = {BLUESTONE, .cleft = {.amplitude = 0.007F, .reach = 0.35F, .hurst = 0.8F}, .riser = 0.1F}, RUSTING, FINISHED(0.0F)};
PRESET material_banded_stone material_banded_stone_slate_green = {
    .rock = {CLEAVED(MINED(0.128F, 0.14F, 0.115F, 5.0e-5F, 0.46F), MINED(0.07F, 0.085F, 0.074F, 5.0e-5F, 0.42F), MINED(0.2F, 0.13F, 0.06F, 5.0e-5F, 0.7F), MINED(0.24F, 0.26F, 0.21F, 5.0e-5F, 0.36F)), .cleft = {.amplitude = 0.006F, .reach = 0.35F, .hurst = 0.8F}, .riser = 0.1F, .quarry = {11.0F, 3.0F, 6.0F}},
    FINISHED(0.0F)
};
PRESET material_banded_stone material_banded_stone_slate_edge = {.slabs = {.dip = 1.5708F}, .rock = {BLUESTONE}, RUSTING, FINISHED(0.5F)};

// --- [FILLERS]

PRESET material_filling material_filling_cement = {.color = {0.64F, 0.53F, 0.4F}, .opacity = 1.0F, .roughness = 0.55F, .sag = 3.0e-4F};
PRESET material_filling material_filling_resin = {.color = {0.58F, 0.46F, 0.33F}, .opacity = 0.8F, .roughness = 0.12F, .sag = 5.0e-5F};

#undef BLUESTONE
#undef BUFF
#undef CLEAVED
#undef CRUSTED
#undef EVEN
#undef FINISHED
#undef MINED
#undef RUSTING
#undef SANDY
#undef SEALED
#undef SHELLY
#undef TRAVERTINE
#undef VOIDS
