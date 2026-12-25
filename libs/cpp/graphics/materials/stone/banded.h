#pragma once

#include "../structure/layering.h"
#include "../structure/solids.h"
#include "finish.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_banded_minerals = 4, material_banded_partings = 2, material_banded_inclusions = 3, material_banded_tools = 2, material_mottling_octaves = 12, material_inclusion_scales = 8 };

typedef enum material_contact : uint32_t { material_contact_lamina, material_contact_bed } material_contact;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_grain {
    float size PARAMETER(parameter_unit_meter, 0.000001F, 0.1F, "Mean width of a crystal across the pole of the undeformed layers, crystals growing anew after the folds") USUAL(0.0001F, 0.003F);
    float elongation PARAMETER(parameter_unit_one, 0.05F, 50.0F, "Length of a crystal along that pole over its width");
    float purity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the crystals holding one mineral, the rest being too fine to tell apart");
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of tone between crystals of one mineral");
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Spread of height between crystals");
} material_grain;

typedef struct material_parting {
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Mean thickness of the film on a contact");
    float occupancy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the contacts that hold one");
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance along a contact over which its film swells and dies");
    float swelling PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Rise and fall of the film along its reach over its thickness") USUAL(0.0F, 3.0F);
    float suture PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the teeth that pressure dissolved into the contact, 0 for a plain film") USUAL(0.0F, 0.02F);
    float tooth PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Width of a tooth");
    material_contact contact MEANING("Contacts it lies on");
    uint32_t mineral PARAMETER(parameter_unit_one, 0, material_banded_minerals - 1, "Mineral of the film");
} material_parting;

typedef struct material_mottling {
    simd_float4 strength PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Stops each constituent's concentration swings by inside a layer, constituents of one sign gathering together");
    float wavelength PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance between the largest patches through the layers") USUAL(0.002F, 0.05F);
    simd_float2 elongation PARAMETER(parameter_unit_one, 0.1F, 50.0F, "Length of a patch along the layers and along their hinges over its height");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength each halving of the patches keeps");
    uint32_t octaves PARAMETER(parameter_unit_one, 0, material_mottling_octaves, "Halvings of the patches");
} material_mottling;

typedef struct material_inclusion {
    float spacing PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between the largest sites through the layers") USUAL(0.002F, 0.05F);
    float elongation PARAMETER(parameter_unit_one, 0.1F, 30.0F, "Length of an inclusion along the layers over its height");
    float size PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of the largest inclusion over the spacing");
    float occupancy PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Share of the sites taken in a layer of mean porosity");
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Depth of the irregular outline over the height");
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn out of the layers");
    float shell PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Thickness of a hollow body's wall over its half height, 0 for a solid one") USUAL(0.0F, 0.4F);
    float opening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the body broken off across its height, half of a shell leaving a valve");
    float openness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth left empty, 1 being a pore and 0 a solid clast");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a wall no abrasive reaches");
    float concentration PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of an inclusion its mineral takes, the layers showing through the rest");
    uint32_t scales PARAMETER(parameter_unit_one, 0, material_inclusion_scales, "Generations, each half the size of the last");
    uint32_t mineral PARAMETER(parameter_unit_one, 0, material_banded_minerals - 1, "Mineral that lines a pore or makes a clast");
} material_inclusion;

typedef struct material_banded {
    material_layering layering;
    material_constituent minerals[material_banded_minerals];
    simd_float4 shares PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share of the volume each mineral takes, the first taking what the others leave");
    material_grain grain;
    material_parting partings[material_banded_partings];
    material_mottling mottling;
    material_inclusion inclusions[material_banded_inclusions];
    material_fracture_walls cleft MEANING("Shape of the break where the block is split along its layers, of no amplitude where it is sawn");
    float riser PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a layer its broken edge slopes over");
    packed_float3 quarry PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Place of the block in its quarry");
    STAGE
} material_banded;

typedef struct material_filling {
    simd_float4 color MEANING("Color of the filler, linear Rec.709, and its opacity, 0 leaving the voids open");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the filler");
    float sag PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of the filler below the face");
    STAGE
} material_filling;

typedef struct material_banded_stone {
    material_slabs slabs;
    material_banded rock;
    material_fractures cracks MEANING("Healed cracks that displace the layers");
    material_filling filling;
    material_figure tooling[material_banded_tools] MEANING("Marks of the chisel, the hammer or the point, added to each other");
    material_stone_finish finish;
    STAGE
} material_banded_stone;

#ifdef __METAL_VERSION__

#include "../../shading/voronoi.h"

struct Crystal {
    float3 travel;
    float4 draw;
    float deviation;
};

struct Rock_texture {
    float4 parts;
    float segregation;
    Dual<2> depth;
    float pores;
    float roughness;

    auto taken(const uint mineral, const float share) const -> Rock_texture {
        return {metal::mix(parts, float4(uint4(0U, 1U, 2U, 3U) == mineral), share), segregation, depth, pores, roughness};
    }

    auto dominant() const -> uint {
        return fold(Steps<material_banded_minerals>(), 0U, [&](const uint index, const uint most) { return parts[index] > parts[most] ? index : most; });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MIXTURES]

static inline auto aggregated(const material_constituent* const minerals, const float4 parts, const float segregation) -> material_constituent {
    struct Mean {
        metal::float3x4 lanes;
        float3 absorption;
    };

    const auto [lanes, absorption] = fold(Steps<material_banded_minerals>(), Mean{metal::float3x4(0.0F), float3(0.0F)}, [&](const uint index, const Mean sum) {
        const material_constituent one = minerals[index];
        return Mean{sum.lanes + parts[index] * metal::float3x4(one.color, one.radius, float4(one.roughness, one.ior, one.metalness, one.relief)), sum.absorption + parts[index] * absorption_ratio(float3(one.color.rgb))};
    });
    const float3 color = metal::mix(deep_reflectance(absorption, float3(1.0F)), lanes[0].rgb, segregation);
    return {float4(color, 1.0F), lanes[1], lanes[2].x, lanes[2].y, lanes[2].z, lanes[2].w};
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
    return {float4(metal::max(0.0F, 1.0F - total), found[0] / metal::max(1.0F, total)), safe_div(metal::dot(found[0], found[1]), total), 0.0F, 0.0F, 0.0F};
}

// --- [TEXTURE]

static inline auto crystal(const material_grain grain, const Strata_point block, const uint field) -> Crystal {
    constexpr float sampled = 2.0F;
    const float3 habit = grain.size * float3(1.0F, grain.elongation, 1.0F);
    const metal::float3x3 axes(block.along.slope, block.depth.slope, block.strike.slope);
    const metal::float2x3 steps(block.pixel[0] * axes / habit, block.pixel[1] * axes / habit);
    const float3 reach = metal::sqrt(steps[0] * steps[0] + steps[1] * steps[1]);
    const float span = metal::max(metal::max3(reach.x, reach.y, reach.z), FLT_MIN);
    const float cluster = metal::exp2(metal::max(0.0F, metal::ceil(metal::log2(sampled * span))));
    const Cell_lattice lattice{Noise_point(block.position() / (cluster * habit)), 1.0F, field};
    const Voronoi_neighbors near = voronoi_ranked(lattice, 2.0F);
    const float edge = 0.5F * (near.second.order - near.first.order) / metal::distance(near.first.site, near.second.site);
    return {axes * ((near.first.site - lattice.point.local).xyz * cluster * habit), unit_draws(near.first.cell, branch(field, 1U)), metal::saturate(0.5F + edge * cluster / span) / cluster};
}

static inline auto crystallized(const Rock_texture rock, const float draw, const float share) -> Rock_texture {
    const float3 upper(rock.parts.y, rock.parts.y + rock.parts.z, rock.parts.y + rock.parts.z + rock.parts.w);
    const float4 drawn_part(draw >= float4(upper.z, 0.0F, upper.xy) && draw < float4(INFINITY, upper));
    return {metal::mix(rock.parts, drawn_part, share), rock.segregation, rock.depth, rock.pores, rock.roughness};
}

static inline auto swing(const material_mottling mottling, const Strata_point at, const uint field) -> Dual<3> {
    constexpr float lacunarity = 2.0F;
    const Steps<material_mottling_octaves> steps(mottling.octaves);
    const auto patches = [&] {
        const float3 lengths = mottling.wavelength * float3(mottling.elongation.x, 1.0F, mottling.elongation.y);
        return fbm(field, {float(steps.count) - 1.0F, mottling.roughness, lacunarity}).scaled(1.0F / lengths)(at.place()) * octave_weight(steps, mottling.roughness);
    };
    return steps.count > 0U ? patches() : Dual<3>(0.0F);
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
        const float swell = film.swelling * gradient_noise(field).scaled(1.0F / film.reach)(place).value;
        const Dual<2> reach(metal::max(0.0F, draw.y + swell) * film.thickness);
        const float pixel = metal::length(distance.slope);
        return host.resolved * metal::max(coverage(distance - reach, pixel).value - coverage(distance + reach, pixel).value, 0.0F);
    };
    return draw.x < film.occupancy ? rock.taken(film.mineral, covered()) : rock;
}

static inline auto included(const Rock_texture rock, const material_inclusion kind, const Strata_point at, const Surface_location stock, const float porosity, const uint field) -> Rock_texture {
    constexpr float lobes = 2.0F;
    const float2 leaning = metal::abs(bearing(metal::min(kind.tilt, M_PI_2_F)));
    const float upright = leaning.x + kind.elongation * leaning.y;
    const Dual<3> axes[] = {at.along, at.depth, at.strike};
    return fold(Steps<material_inclusion_scales>(kind.scales), rock, [&](const uint scale, const Rock_texture host) {
        const float height = kind.spacing * metal::exp2(-float(scale));
        const float3 cell = height * float3(kind.elongation, upright, kind.elongation);
        const uint stream = branch(field, scale);
        const Cell_lattice lattice{Noise_point(at.position() / cell), 1.0F, stream};
        const Voronoi_site site = voronoi_nearest(lattice, 2.0F);
        const float3 apart = (lattice.point.local - site.site).xyz * cell;
        const float4 draw = unit_draws(site.cell, branch(stream, 1U));
        const float radius = 0.5F * kind.size * height * metal::sqrt(metal::saturate(1.0F - safe_div(draw.x, kind.occupancy * porosity, 1.0F)));
        const float seen = metal::saturate(radius / stock.footprint());
        const auto opened = [&] {
            const auto turn = turned(float3(bearing(math_tau * draw.y), 0.0F).xzy, kind.tilt * (2.0F * draw.z - 1.0F));
            const auto local = turn * Dual_vector<3, 3>::made([&](const int axis) { return axes[axis].mapped(apart[axis], 1.0F); });
            const Dual<3> ragged = gradient_noise(branch(stream, 2U)).scaled(lobes / height)(at.place()) * kind.raggedness;
            const Dual<3> body = (length(local * (1.0F / float3(kind.elongation, 1.0F, kind.elongation))) + ragged * radius) - radius;
            const Dual<3> hollow = kind.shell > 0.0F ? max(body, -(body + kind.shell * radius)) : body;
            const Dual<2> wall = along(kind.opening > 0.0F ? max(hollow, local[1] - radius * (1.0F - 2.0F * kind.opening)) : hollow, stock);
            const float covered = seen * coverage(wall).value;
            const float solid = covered * (1.0F - kind.openness);
            const Rock_texture filled = host.taken(kind.mineral, covered * kind.concentration);
            return Rock_texture{filled.parts,
                host.segregation,
                max(host.depth * (1.0F - solid), max(-wall, 0.0F) * (2.0F * kind.openness * seen)),
                metal::mix(host.pores, kind.openness, covered),
                metal::mix(host.roughness, kind.openness * kind.roughness, covered)};
        };
        return radius > 0.0F ? opened() : host;
    });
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
    const Crystal lump = crystal(grain, undeformed(layering, face), stream(1U));
    const Layered layers = layering(point.displaced(lump.travel * (lump.deviation * grain.purity)));
    const Dual<3> patch = swing(mottling, point, stream(2U));
    const float4 stops = M_LN2_F * mottling.strength;
    const float4 grade = layers.grade * metal::exp(stops * patch.value);
    const Rock_texture layered = apportioned(this->shares * float4(0.0F, grade.xyz), float4(0.0F, (layers.unseen + stops * stops * patch.variance).xyz));
    const Rock_texture crystalline = crystallized(layered, lump.draw.x, grain.purity * lump.deviation);
    const Rock_texture filmed = fold(Steps<material_banded_partings>(), crystalline, [&](const uint index, const Rock_texture rock) {
        return veneered(rock, partings[index], layers, face, stream(3U + index));
    });
    const Rock_texture texture = fold(Steps<material_banded_inclusions>(), filmed, [&](const uint index, const Rock_texture rock) {
        return included(rock, inclusions[index], point, face, grade.w, stream(3U + uint(material_banded_partings) + index));
    });

    const float unmixed = 1.0F - (1.0F - texture.segregation) * (1.0F - grain.purity * (1.0F - lump.deviation * lump.deviation));
    const material_constituent mean = aggregated(minerals, texture.parts, unmixed);
    const float2 varied_crystal = lump.deviation * (2.0F * lump.draw.yz - 1.0F);
    const material_constituent made{metal::saturate(mean.color * (1.0F + grain.shade * varied_crystal.x)), mean.radius, metal::mix(mean.roughness, 1.0F, texture.roughness), mean.ior, mean.metalness, mean.relief};
    const Layer lamina = layers.lamina;
    const auto tread = [&] { return rise + along((saturate((lamina.place - 1.0F) / riser + 1.0F) - lamina.place) * lamina.thickness, face); };
    return held.replaced(surfaced(made, held.surface), 1.0F, texture.dominant())
        .with<&Surface_state::pores, &Surface_state::element>(texture.pores, branch(held.element, lamina.key))
        .raised((split ? tread() : Dual<2>(0.0F)) - texture.depth + Dual<2>(mean.relief + 0.5F * grain.relief * varied_crystal.y));
}

inline auto material_filling::operator()(const Surface_state held) const -> Surface_state {
    const float share = held.pores * color.a;
    const material_constituent filler{color, float4(held.surface.subsurface_radius.rgb, held.surface.subsurface.a), roughness, held.surface.ior, 0.0F, 0.0F};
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
    const Surface_state struck = fold(Steps<material_banded_tools>(), filled, [&](const uint index, const Surface_state worked) {
        const auto marked = [&] {
            const Figure_relief marks = tooling[index](worked.stock, branch(finish.seed, index));
            return worked.with<&Surface_state::surface>(roughened(worked.surface, marks.spread, worked.stock)).raised(marks.height);
        };
        return tooling[index].depth != 0.0F ? marked() : worked;
    });
    return finish(struck);
}

#endif

// --- [PRESETS] --------------------------------------------------------------------------

PRESET material_banded_stone material_banded_stone_cipollino = {
    .slabs = {.kerf = 0.024F},
    .rock = {
        .layering = {
            .folds = {
                {.amplitude = 0.007F, .wavelength = 0.030F, .hinge = 0.20F, .persistence = 0.05F, .vergence = 0.5F, .roughness = 0.45F, .octaves = 4U},
                {.amplitude = 0.13F, .wavelength = 0.16F, .hinge = 0.6F, .persistence = 0.24F, .vergence = 0.35F, .cuspation = 0.2F, .roughness = 0.35F, .octaves = 2U},
                {.amplitude = 0.08F, .wavelength = 0.45F, .hinge = 1.5F, .persistence = 0.6F, .bearing = 0.6F, .octaves = 1U},
            },
            .beds = {.thickness = 1.0F},
            .laminae = {.contrast = {1.4F, 3.0F, 1.4F, 0.0F}, .coherence = {0.16F, 0.16F, 0.3F, 0.3F}, .thickness = 0.0012F, .variation = 1.0F, .correlation = 0.25F, .extent = 26.0F, .pinching = 0.9F, .gradation = 0.05F, .doublings = 7U, .seed = 1U},
            .inclination = 1.45F, .azimuth = 1.5708F, .seed = 4U,
        },
        .minerals = {
            {.color = {0.72F, 0.74F, 0.69F, 1.0F}, .radius = {4.6e-4F, 3.8e-4F, 3.3e-4F, 1.0F}, .roughness = 0.10F, .ior = 1.6F},
            {.color = {0.065F, 0.115F, 0.080F, 1.0F}, .radius = {5.0e-5F, 7.0e-5F, 5.0e-5F, 1.0F}, .roughness = 0.17F, .ior = 1.6F},
            {.color = {0.27F, 0.25F, 0.055F, 1.0F}, .radius = {8.0e-5F, 8.0e-5F, 3.0e-5F, 1.0F}, .roughness = 0.12F, .ior = 1.72F},
            {.color = {0.37F, 0.47F, 0.42F, 1.0F}, .radius = {2.0e-4F, 2.0e-4F, 2.0e-4F, 1.0F}, .roughness = 0.12F, .ior = 1.6F},
        },
        .shares = {0.0F, 0.27F, 0.10F, 0.28F},
        .grain = {.size = 0.0009F, .elongation = 0.7F, .purity = 1.0F, .shade = 0.30F},
        .mottling = {.strength = {1.4F, -1.8F, -1.2F, 0.0F}, .wavelength = 0.012F, .elongation = {5.0F, 5.0F}, .roughness = 0.75F, .octaves = 4U},
    },
    .finish = {.relief = 1.0F, .swell_pitch = 0.02F, .easing = 0.0002F},
};

PRESET material_banded_stone material_banded_stone_palissandro = {
    .slabs = {.kerf = 0.024F},
    .rock = {
        .layering = {
            .folds = {
                {.amplitude = 0.004F, .wavelength = 0.045F, .hinge = 0.20F, .persistence = 0.02F, .vergence = 0.6F, .roughness = 0.5F, .octaves = 3U},
                {.amplitude = 0.065F, .wavelength = 0.20F, .hinge = 0.7F, .persistence = 0.24F, .vergence = 0.6F, .cuspation = 0.15F, .roughness = 0.3F, .octaves = 2U},
                {.amplitude = 0.05F, .wavelength = 0.6F, .hinge = 1.5F, .persistence = 0.9F, .bearing = 0.4F, .octaves = 1U},
            },
            .beds = {.thickness = 1.0F},
            .laminae = {.contrast = {2.8F, 2.0F, 0.0F, 0.0F}, .coherence = {0.30F, 0.3F, 0.3F, 0.3F}, .thickness = 0.0012F, .variation = 1.1F, .correlation = 0.3F, .extent = 40.0F, .pinching = 1.0F, .gradation = 0.22F, .doublings = 7U, .seed = 2U},
            .inclination = 1.4F, .azimuth = 0.9F, .seed = 9U,
        },
        .minerals = {
            {.color = {0.64F, 0.47F, 0.40F, 1.0F}, .radius = {4.6e-4F, 3.8e-4F, 3.3e-4F, 1.0F}, .roughness = 0.12F, .ior = 1.6F},
            {.color = {0.036F, 0.023F, 0.026F, 1.0F}, .radius = {5.0e-5F, 5.0e-5F, 5.0e-5F, 1.0F}, .roughness = 0.09F, .ior = 1.6F},
            {.color = {0.42F, 0.24F, 0.17F, 1.0F}, .radius = {2.0e-4F, 1.0e-4F, 5.0e-5F, 1.0F}, .roughness = 0.13F, .ior = 1.6F},
            {.color = {0.66F, 0.38F, 0.10F, 1.0F}, .radius = {2.0e-4F, 1.0e-4F, 5.0e-5F, 1.0F}, .roughness = 0.24F, .ior = 1.6F, .metalness = 0.7F},
        },
        .shares = {0.0F, 0.42F, 0.16F, 0.0F},
        .grain = {.size = 0.0005F, .elongation = 0.35F, .purity = 0.4F, .shade = 0.16F},
        .partings = {{.thickness = 0.0004F, .occupancy = 0.30F, .reach = 0.06F, .swelling = 2.0F, .mineral = 1U}, {.thickness = 0.0022F, .occupancy = 0.03F, .reach = 0.035F, .swelling = 3.0F, .mineral = 3U}},
        .mottling = {.strength = {2.2F, -2.4F, 0.0F, 0.0F}, .wavelength = 0.010F, .elongation = {14.0F, 14.0F}, .roughness = 0.7F, .octaves = 5U},
    },
    .cracks = {.filling = {.body = {.color = {0.62F, 0.40F, 0.30F, 1.0F}, .radius = {4.0e-4F, 2.0e-4F, 1.0e-4F, 1.0F}, .roughness = 0.12F, .ior = 1.6F}, .margin = {.color = {0.30F, 0.12F, 0.05F, 1.0F}, .roughness = 0.14F, .ior = 1.6F}, .opacity = 0.75F, .band = 0.001F, .batter = 0.2F, .margin_width = 0.0003F, .margin_spread = 1.0F},
        .walls = {.amplitude = 0.012F, .reach = 0.2F, .hurst = 0.8F}, .spacing = {0.35F, 0.5F, 0.5F}, .orientation = {1.45F, 0.2F, 0.0F}, .spread = 0.8F, .turn = 0.25F, .share = 0.49F, .aperture = 0.0014F, .aperture_spread = 0.6F, .ratio = 0.5F, .sheets = 1U, .segment = 0.2F, .zone = 1.0F, .scaling = 0.5F, .taper = 0.5F, .slip = 2.0F, .seed = 5U},
    .finish = {.relief = 1.0F, .swell_pitch = 0.02F, .easing = 0.0002F},
};

PRESET material_banded_stone material_banded_stone_travertine_noce = {
    .slabs = {.kerf = 0.024F},
    .rock = {
        .layering = {
            .folds = {
                {.amplitude = 0.0022F, .wavelength = 0.011F, .hinge = 0.02F, .persistence = 0.012F, .cuspation = 0.5F, .roughness = 0.5F, .octaves = 4U},
                {.amplitude = 0.05F, .wavelength = 0.12F, .hinge = 0.2F, .persistence = 0.05F, .cuspation = 0.3F, .roughness = 0.5F, .calm = 0.6F, .octaves = 2U},
                {.amplitude = 0.03F, .wavelength = 0.9F, .hinge = 1.0F, .persistence = 0.5F, .octaves = 1U},
            },
            .beds = {.thickness = 1.0F},
            .laminae = {.contrast = {1.0F, 1.2F, 0.6F, 3.0F}, .coherence = {0.32F, 0.3F, 0.2F, 0.35F}, .thickness = 0.0018F, .variation = 1.1F, .correlation = 0.42F, .extent = 26.0F, .pinching = 1.2F, .gradation = 0.3F, .doublings = 6U, .seed = 3U},
            .inclination = 1.5F, .azimuth = 1.5708F, .seed = 21U,
        },
        .minerals = {
            {.color = {0.62F, 0.42F, 0.36F, 1.0F}, .radius = {5.0e-4F, 3.0e-4F, 2.0e-4F, 1.0F}, .roughness = 0.42F, .ior = 1.55F},
            {.color = {0.105F, 0.040F, 0.033F, 1.0F}, .radius = {1.0e-4F, 5.0e-5F, 5.0e-5F, 1.0F}, .roughness = 0.48F, .ior = 1.55F},
            {.color = {0.24F, 0.17F, 0.16F, 1.0F}, .radius = {1.0e-4F, 1.0e-4F, 1.0e-4F, 1.0F}, .roughness = 0.45F, .ior = 1.55F},
            {.color = {0.75F, 0.58F, 0.50F, 1.0F}, .radius = {6.0e-4F, 5.0e-4F, 4.0e-4F, 1.0F}, .roughness = 0.38F, .ior = 1.55F},
        },
        .shares = {0.0F, 0.42F, 0.20F, 0.06F},
        .grain = {.size = 0.0006F, .elongation = 1.0F, .purity = 0.35F, .shade = 0.3F},
        .inclusions = {{.spacing = 0.012F, .elongation = 2.4F, .size = 0.5F, .occupancy = 0.20F, .raggedness = 1.4F, .openness = 1.0F, .roughness = 0.8F, .scales = 4U, .concentration = 0.25F, .mineral = 3U},
            {.spacing = 0.080F, .elongation = 1.8F, .size = 0.75F, .occupancy = 0.24F, .raggedness = 0.7F, .scales = 7U, .concentration = 0.8F, .mineral = 3U}},
        .mottling = {.strength = {2.6F, -2.4F, 1.0F, 2.0F}, .wavelength = 0.030F, .elongation = {3.0F, 3.0F}, .roughness = 0.72F, .octaves = 8U},
    },
    .finish = {.roughness = 0.42F, .relief = 1.0F, .swell_pitch = 0.02F, .easing = 0.0002F},
};

PRESET material_banded_stone material_banded_stone_travertine_giallo = {
    .slabs = {.kerf = 0.024F},
    .rock = {
        .layering = {
            .folds = {
                {.amplitude = 0.0035F, .wavelength = 0.016F, .hinge = 0.03F, .persistence = 0.02F, .cuspation = 0.35F, .roughness = 0.5F, .octaves = 4U},
                {.amplitude = 0.04F, .wavelength = 0.14F, .hinge = 0.2F, .persistence = 0.05F, .cuspation = 0.3F, .roughness = 0.5F, .calm = 0.65F, .octaves = 2U},
                {.amplitude = 0.02F, .wavelength = 0.9F, .hinge = 1.0F, .persistence = 0.5F, .octaves = 1U},
            },
            .beds = {.thickness = 1.0F},
            .laminae = {.contrast = {0.7F, 1.0F, 0.8F, 2.0F}, .coherence = {0.2F, 0.35F, 0.25F, 0.35F}, .thickness = 0.0026F, .variation = 1.0F, .correlation = 0.42F, .extent = 26.0F, .pinching = 1.3F, .gradation = 0.5F, .doublings = 6U, .seed = 3U},
            .inclination = 1.5F, .azimuth = 1.5708F, .seed = 33U,
        },
        .minerals = {
            {.color = {0.78F, 0.50F, 0.27F, 1.0F}, .radius = {6.0e-4F, 3.0e-4F, 1.0e-4F, 1.0F}, .roughness = 0.42F, .ior = 1.55F},
            {.color = {0.47F, 0.20F, 0.065F, 1.0F}, .radius = {2.0e-4F, 1.0e-4F, 5.0e-5F, 1.0F}, .roughness = 0.46F, .ior = 1.55F},
            {.color = {0.58F, 0.29F, 0.10F, 1.0F}, .radius = {2.0e-4F, 1.0e-4F, 5.0e-5F, 1.0F}, .roughness = 0.45F, .ior = 1.55F},
            {.color = {0.80F, 0.58F, 0.40F, 1.0F}, .radius = {6.0e-4F, 5.0e-4F, 4.0e-4F, 1.0F}, .roughness = 0.38F, .ior = 1.55F},
        },
        .shares = {0.0F, 0.28F, 0.28F, 0.08F},
        .grain = {.size = 0.0006F, .elongation = 1.0F, .purity = 0.35F, .shade = 0.2F},
        .inclusions = {{.spacing = 0.016F, .elongation = 3.0F, .size = 0.45F, .occupancy = 0.24F, .raggedness = 1.4F, .openness = 1.0F, .roughness = 0.8F, .scales = 4U, .concentration = 0.25F, .mineral = 3U},
            {.spacing = 0.010F, .elongation = 2.0F, .size = 0.5F, .occupancy = 0.10F, .raggedness = 1.0F, .openness = 0.0F, .scales = 3U, .concentration = 1.0F, .mineral = 3U}},
        .mottling = {.strength = {3.0F, -3.0F, 1.0F, 2.0F}, .wavelength = 0.030F, .elongation = {5.0F, 5.0F}, .roughness = 0.72F, .octaves = 8U},
    },
    .finish = {.roughness = 0.40F, .relief = 1.0F, .swell_pitch = 0.02F, .easing = 0.0002F},
};

PRESET material_banded_stone material_banded_stone_travertine_classico = {
    .slabs = {.kerf = 0.024F},
    .rock = {
        .layering = {
            .folds = {
                {.amplitude = 0.0030F, .wavelength = 0.010F, .hinge = 0.014F, .persistence = 0.008F, .cuspation = 0.4F, .roughness = 0.6F, .octaves = 4U},
                {.amplitude = 0.03F, .wavelength = 0.12F, .hinge = 0.2F, .persistence = 0.05F, .cuspation = 0.2F, .roughness = 0.5F, .calm = 0.6F, .octaves = 2U},
                {.amplitude = 0.02F, .wavelength = 0.9F, .hinge = 1.0F, .persistence = 0.5F, .octaves = 1U},
            },
            .beds = {.thickness = 1.0F},
            .laminae = {.contrast = {1.0F, 1.0F, 0.8F, 2.2F}, .coherence = {0.2F, 0.3F, 0.25F, 0.35F}, .thickness = 0.0024F, .variation = 1.0F, .correlation = 0.4F, .extent = 22.0F, .pinching = 1.2F, .gradation = 0.5F, .doublings = 6U, .seed = 3U},
            .inclination = 1.5F, .azimuth = 1.5708F, .seed = 47U,
        },
        .minerals = {
            {.color = {0.60F, 0.53F, 0.44F, 1.0F}, .radius = {6.0e-4F, 5.0e-4F, 4.0e-4F, 1.0F}, .roughness = 0.45F, .ior = 1.55F},
            {.color = {0.30F, 0.235F, 0.17F, 1.0F}, .radius = {2.0e-4F, 1.0e-4F, 5.0e-5F, 1.0F}, .roughness = 0.5F, .ior = 1.55F},
            {.color = {0.34F, 0.31F, 0.27F, 1.0F}, .radius = {2.0e-4F, 2.0e-4F, 2.0e-4F, 1.0F}, .roughness = 0.5F, .ior = 1.55F},
            {.color = {0.72F, 0.66F, 0.58F, 1.0F}, .radius = {8.0e-4F, 7.0e-4F, 6.0e-4F, 1.0F}, .roughness = 0.4F, .ior = 1.55F},
        },
        .shares = {0.0F, 0.20F, 0.22F, 0.08F},
        .grain = {.size = 0.0006F, .elongation = 1.0F, .purity = 0.35F, .shade = 0.2F, .relief = 2.0e-5F},
        .inclusions = {{.spacing = 0.011F, .elongation = 3.0F, .size = 0.62F, .occupancy = 0.90F, .raggedness = 1.4F, .openness = 1.0F, .roughness = 0.8F, .scales = 4U, .concentration = 0.25F, .mineral = 3U},
            {.spacing = 0.040F, .elongation = 2.0F, .size = 0.6F, .occupancy = 0.04F, .raggedness = 1.2F, .openness = 0.0F, .scales = 2U, .concentration = 1.0F, .mineral = 3U}},
        .mottling = {.strength = {2.6F, -2.0F, 1.0F, 2.0F}, .wavelength = 0.024F, .elongation = {3.0F, 3.0F}, .roughness = 0.75F, .octaves = 8U},
    },
    .finish = {.roughness = 0.60F, .relief = 1.0F, .swell_pitch = 0.02F, .easing = 0.0002F},
};

PRESET material_banded_stone material_banded_stone_onyx = {
    .slabs = {.kerf = 0.024F},
    .rock = {
        .layering = {
            .folds = {
                {.amplitude = 0.0008F, .wavelength = 0.012F, .hinge = 0.02F, .persistence = 0.03F, .cuspation = 0.4F, .roughness = 0.5F, .octaves = 3U},
                {.amplitude = 0.035F, .wavelength = 0.16F, .hinge = 0.3F, .persistence = 0.25F, .cuspation = 0.25F, .roughness = 0.3F, .octaves = 2U},
                {.amplitude = 0.30F, .wavelength = 0.8F, .hinge = 1.5F, .persistence = 1.4F, .octaves = 1U},
            },
            .beds = {.thickness = 1.0F},
            .laminae = {.contrast = {2.0F, 2.4F, 2.6F, 0.0F}, .coherence = {0.34F, 0.3F, 0.32F, 0.3F}, .thickness = 0.0028F, .variation = 1.0F, .correlation = 0.3F, .extent = 40.0F, .pinching = 1.0F, .gradation = 0.35F, .doublings = 6U, .seed = 5U},
            .inclination = 1.4F, .azimuth = 1.25F, .seed = 52U,
        },
        .minerals = {
            {.color = {0.70F, 0.69F, 0.67F, 1.0F}, .radius = {6.0e-3F, 5.5e-3F, 5.0e-3F, 1.0F}, .roughness = 0.05F, .ior = 1.6F},
            {.color = {0.40F, 0.375F, 0.36F, 1.0F}, .radius = {1.6e-2F, 1.4e-2F, 1.2e-2F, 1.0F}, .roughness = 0.04F, .ior = 1.6F},
            {.color = {0.42F, 0.47F, 0.52F, 1.0F}, .radius = {1.2e-2F, 1.2e-2F, 1.3e-2F, 1.0F}, .roughness = 0.04F, .ior = 1.6F},
            {.color = {0.90F, 0.89F, 0.88F, 1.0F}, .radius = {2.0e-3F, 2.0e-3F, 1.9e-3F, 1.0F}, .roughness = 0.06F, .ior = 1.6F},
        },
        .shares = {0.0F, 0.42F, 0.08F, 0.28F},
        .grain = {.size = 0.0010F, .elongation = 2.5F, .purity = 0.22F, .shade = 0.12F},
        .partings = {{.thickness = 0.0004F, .occupancy = 0.05F, .reach = 0.2F, .swelling = 2.0F, .mineral = 3U}},
        .mottling = {.strength = {1.4F, -0.6F, -2.4F, 0.0F}, .wavelength = 0.02F, .elongation = {10.0F, 10.0F}, .roughness = 0.75F, .octaves = 5U},
    },
    .finish = {.relief = 1.0F, .swell_pitch = 0.02F, .easing = 0.0002F},
};

PRESET material_banded_stone material_banded_stone_onyx_amber = {
    .slabs = {.kerf = 0.024F},
    .rock = {
        .layering = {
            .folds = {
                {.amplitude = 0.0014F, .wavelength = 0.012F, .hinge = 0.02F, .persistence = 0.05F, .cuspation = 0.9F, .roughness = 0.4F, .calm = 0.25F, .octaves = 3U},
                {.amplitude = 0.07F, .wavelength = 0.13F, .hinge = 0.12F, .persistence = 0.25F, .cuspation = 0.6F, .roughness = 0.35F, .octaves = 2U},
                {.amplitude = 0.15F, .wavelength = 0.5F, .hinge = 0.6F, .persistence = 0.8F, .octaves = 1U},
            },
            .beds = {.thickness = 1.0F},
            .laminae = {.contrast = {1.3F, 1.8F, 1.6F, 0.0F}, .coherence = {0.34F, 0.24F, 0.34F, 0.3F}, .thickness = 0.0022F, .variation = 1.0F, .correlation = 0.35F, .extent = 90.0F, .pinching = 0.7F, .gradation = 0.6F, .doublings = 6U, .seed = 5U},
            .inclination = 1.3F, .azimuth = 0.55F, .seed = 61U,
        },
        .minerals = {
            {.color = {0.66F, 0.47F, 0.35F, 1.0F}, .radius = {1.4e-2F, 7.0e-3F, 2.6e-3F, 1.0F}, .roughness = 0.05F, .ior = 1.6F},
            {.color = {0.38F, 0.085F, 0.010F, 1.0F}, .radius = {1.5e-2F, 5.0e-3F, 1.2e-3F, 1.0F}, .roughness = 0.04F, .ior = 1.6F},
            {.color = {0.15F, 0.024F, 0.005F, 1.0F}, .radius = {6.0e-3F, 1.4e-3F, 4.0e-4F, 1.0F}, .roughness = 0.05F, .ior = 1.6F},
            {.color = {0.44F, 0.25F, 0.16F, 1.0F}, .radius = {2.4e-3F, 2.0e-3F, 1.4e-3F, 1.0F}, .roughness = 0.07F, .ior = 1.6F},
        },
        .shares = {0.0F, 0.52F, 0.16F, 0.20F},
        .grain = {.size = 0.0009F, .elongation = 6.0F, .purity = 0.12F, .shade = 0.14F},
        .partings = {{.thickness = 0.0004F, .occupancy = 0.05F, .reach = 0.2F, .swelling = 2.0F, .mineral = 2U}},
        .mottling = {.strength = {1.0F, 1.6F, -1.4F, 0.0F}, .wavelength = 0.03F, .elongation = {5.0F, 5.0F}, .roughness = 0.65F, .octaves = 5U},
    },
    .cracks = {.filling = {.body = {.color = {0.74F, 0.46F, 0.24F, 1.0F}, .radius = {2.0e-3F, 1.0e-3F, 5.0e-4F, 1.0F}, .roughness = 0.07F, .ior = 1.6F}, .margin = {.color = {0.40F, 0.13F, 0.03F, 1.0F}, .roughness = 0.07F, .ior = 1.6F}, .opacity = 0.7F, .band = 0.001F, .batter = 0.2F, .margin_width = 0.0003F, .margin_spread = 1.0F},
        .walls = {.amplitude = 0.01F, .reach = 0.15F, .hurst = 0.8F}, .spacing = {0.16F, 0.5F, 0.5F}, .orientation = {0.45F, 0.3F, 0.0F}, .spread = 0.8F, .turn = 0.3F, .share = 0.49F, .aperture = 0.0014F, .aperture_spread = 0.6F, .ratio = 0.5F, .sheets = 1U, .segment = 0.2F, .zone = 0.8F, .scaling = 0.5F, .taper = 0.5F, .slip = 5.0F, .seed = 6U},
    .finish = {.relief = 1.0F, .swell_pitch = 0.02F, .easing = 0.0002F},
};

PRESET material_banded_stone material_banded_stone_travertine_navona = {
    .slabs = {.orientation = {0.0F, 1.54F, 0.6F}, .kerf = 0.024F},
    .rock = {
        .layering = {
            .folds = {
                {.amplitude = 0.0035F, .wavelength = 0.014F, .hinge = 0.014F, .persistence = 0.02F, .cuspation = 0.3F, .roughness = 0.6F, .octaves = 5U},
                {.amplitude = 0.010F, .wavelength = 0.08F, .hinge = 0.07F, .persistence = 0.06F, .cuspation = 0.3F, .roughness = 0.5F, .octaves = 2U},
                {.amplitude = 0.02F, .wavelength = 0.5F, .hinge = 0.4F, .persistence = 0.5F, .octaves = 1U},
            },
            .beds = {.thickness = 1.0F},
            .laminae = {.contrast = {1.2F, 1.4F, 1.0F, 1.6F}, .coherence = {0.25F, 0.3F, 0.25F, 0.4F}, .thickness = 0.0030F, .variation = 1.0F, .correlation = 0.3F, .extent = 40.0F, .pinching = 1.0F, .gradation = 0.7F, .doublings = 5U, .seed = 3U},
            .inclination = 1.5F, .azimuth = 1.5708F, .seed = 71U,
        },
        .minerals = {
            {.color = {0.72F, 0.63F, 0.50F, 1.0F}, .radius = {8.0e-4F, 6.0e-4F, 4.0e-4F, 1.0F}, .roughness = 0.12F, .ior = 1.6F},
            {.color = {0.44F, 0.31F, 0.19F, 1.0F}, .radius = {2.0e-4F, 1.0e-4F, 5.0e-5F, 1.0F}, .roughness = 0.16F, .ior = 1.6F},
            {.color = {0.52F, 0.46F, 0.38F, 1.0F}, .radius = {2.0e-4F, 2.0e-4F, 2.0e-4F, 1.0F}, .roughness = 0.15F, .ior = 1.6F},
            {.color = {0.82F, 0.76F, 0.66F, 1.0F}, .radius = {1.2e-3F, 1.0e-3F, 8.0e-4F, 1.0F}, .roughness = 0.10F, .ior = 1.6F},
        },
        .shares = {0.0F, 0.16F, 0.18F, 0.10F},
        .grain = {.size = 0.0006F, .elongation = 1.0F, .purity = 0.4F, .shade = 0.14F},
        .mottling = {.strength = {1.8F, -1.4F, 1.0F, 1.5F}, .wavelength = 0.020F, .elongation = {1.4F, 1.4F}, .roughness = 0.75F, .octaves = 8U},
        .inclusions = {{.spacing = 0.011F, .elongation = 1.6F, .size = 0.7F, .occupancy = 0.22F, .raggedness = 1.6F, .openness = 1.0F, .roughness = 0.8F, .scales = 4U, .concentration = 0.25F, .mineral = 3U},
            {.spacing = 0.030F, .elongation = 1.5F, .size = 0.7F, .occupancy = 0.08F, .raggedness = 1.2F, .scales = 3U, .concentration = 1.0F, .mineral = 3U}},
    },
    .filling = {.color = {0.64F, 0.53F, 0.40F, 1.0F}, .roughness = 0.35F, .sag = 1.5e-4F},
    .finish = {.relief = 1.0F, .swell_pitch = 0.02F, .easing = 0.0002F},
};

PRESET material_banded_stone material_banded_stone_sandstone = {
    .slabs = {.kerf = 0.024F},
    .rock = {
        .layering = {
            .folds = {
                {.amplitude = 0.0008F, .wavelength = 0.03F, .hinge = 0.06F, .persistence = 0.03F, .roughness = 0.5F, .calm = 0.4F, .octaves = 3U},
                {.amplitude = 0.02F, .wavelength = 0.45F, .hinge = 0.6F, .persistence = 0.18F, .roughness = 0.3F, .octaves = 2U},
            },
            .beds = {.contrast = {0.5F, 0.5F, 0.4F, 0.0F}, .coherence = {0.3F, 0.3F, 0.3F, 0.3F}, .thickness = 0.10F, .variation = 0.88F, .correlation = 0.2F, .extent = 5.0F, .pinching = 1.2F, .gradation = 0.0F, .doublings = 4U, .seed = 1U},
            .laminae = {.contrast = {0.8F, 0.9F, 0.8F, 0.0F}, .coherence = {0.2F, 0.3F, 0.3F, 0.3F}, .thickness = 0.0040F, .variation = 0.8F, .correlation = 0.25F, .extent = 60.0F, .pinching = 0.6F, .gradation = 0.4F, .doublings = 5U, .seed = 5U},
            .inclination = 1.5F, .azimuth = 1.5708F, .foreset = 0.44F, .tangency = 0.45F, .wander = 0.8F, .seed = 83U,
        },
        .minerals = {
            {.color = {0.56F, 0.44F, 0.31F, 1.0F}, .radius = {3.0e-4F, 2.0e-4F, 1.0e-4F, 1.0F}, .roughness = 0.72F, .ior = 1.54F},
            {.color = {0.27F, 0.135F, 0.070F, 1.0F}, .radius = {1.0e-4F, 5.0e-5F, 3.0e-5F, 1.0F}, .roughness = 0.8F, .ior = 1.55F},
            {.color = {0.20F, 0.15F, 0.11F, 1.0F}, .radius = {1.0e-4F, 5.0e-5F, 3.0e-5F, 1.0F}, .roughness = 0.75F, .ior = 1.55F},
            {.color = {0.74F, 0.68F, 0.57F, 1.0F}, .radius = {6.0e-4F, 5.0e-4F, 4.0e-4F, 1.0F}, .roughness = 0.6F, .ior = 1.54F},
        },
        .shares = {0.0F, 0.24F, 0.07F, 0.18F},
        .grain = {.size = 0.0005F, .elongation = 0.9F, .purity = 0.7F, .shade = 0.35F, .relief = 1.2e-4F},
        .mottling = {.strength = {0.7F, 0.5F, -0.4F, 0.0F}, .wavelength = 0.05F, .elongation = {6.0F, 6.0F}, .roughness = 0.65F, .octaves = 6U},
        .inclusions = {{.spacing = 0.006F, .elongation = 1.4F, .size = 0.5F, .occupancy = 0.04F, .raggedness = 1.0F, .openness = 0.6F, .roughness = 0.8F, .scales = 2U, .concentration = 1.0F, .mineral = 1U}},
    },
    .finish = {.roughness = 0.7F, .relief = 1.0F, .swell_pitch = 0.02F, .easing = 0.0002F},
};

PRESET material_banded_stone material_banded_stone_slate = {
    .slabs = {.kerf = 0.024F},
    .rock = {
        .layering = {
            .folds = {
                {.amplitude = 0.0004F, .wavelength = 0.02F, .hinge = 0.05F, .persistence = 0.02F, .roughness = 0.6F, .octaves = 4U},
                {.amplitude = 0.003F, .wavelength = 0.30F, .hinge = 0.4F, .persistence = 0.5F, .roughness = 0.3F, .octaves = 2U},
            },
            .beds = {.thickness = 1.0F},
            .laminae = {.contrast = {0.6F, 1.4F, 0.5F, 0.0F}, .coherence = {0.2F, 0.2F, 0.2F, 0.2F}, .thickness = 0.0009F, .variation = 1.0F, .correlation = 0.3F, .extent = 160.0F, .pinching = 1.2F, .gradation = 0.0F, .doublings = 5U, .seed = 5U},
            .inclination = 0.012F, .azimuth = 0.6F, .seed = 91U,
        },
        .minerals = {
            {.color = {0.108F, 0.100F, 0.093F, 1.0F}, .radius = {5.0e-5F, 5.0e-5F, 5.0e-5F, 1.0F}, .roughness = 0.46F, .ior = 1.58F},
            {.color = {0.060F, 0.056F, 0.054F, 1.0F}, .radius = {5.0e-5F, 5.0e-5F, 5.0e-5F, 1.0F}, .roughness = 0.42F, .ior = 1.58F},
            {.color = {0.24F, 0.125F, 0.055F, 1.0F}, .radius = {5.0e-5F, 5.0e-5F, 5.0e-5F, 1.0F}, .roughness = 0.7F, .ior = 1.58F},
            {.color = {0.21F, 0.20F, 0.19F, 1.0F}, .radius = {5.0e-5F, 5.0e-5F, 5.0e-5F, 1.0F}, .roughness = 0.36F, .ior = 1.58F},
        },
        .shares = {0.0F, 0.45F, 0.03F, 0.12F},
        .grain = {.size = 0.0004F, .elongation = 0.2F, .purity = 0.8F, .shade = 0.35F, .relief = 3.0e-5F},
        .mottling = {.strength = {-1.4F, 3.0F, 2.0F, 0.0F}, .wavelength = 0.05F, .elongation = {9.0F, 1.0F}, .roughness = 0.75F, .octaves = 6U},
        .inclusions = {{.spacing = 0.020F, .elongation = 3.0F, .size = 0.35F, .occupancy = 0.05F, .raggedness = 1.2F, .scales = 4U, .concentration = 0.8F, .mineral = 3U}},
        .cleft = {.face = {.amplitude = 0.010F, .reach = 0.30F, .hurst = 0.85F, .ductility = 0.2F}, .riser = 0.3F},
    },
    .cracks = {.filling = {.body = {.color = {0.42F, 0.39F, 0.33F, 1.0F}, .radius = {4.0e-4F, 3.0e-4F, 2.0e-4F, 1.0F}, .roughness = 0.45F, .ior = 1.55F}, .margin = {.color = {0.24F, 0.13F, 0.045F, 1.0F}, .roughness = 0.7F, .ior = 1.55F}, .opacity = 0.9F, .band = 0.001F, .margin_width = 0.0012F, .margin_spread = 1.2F},
        .walls = {.amplitude = 0.015F, .reach = 0.25F, .hurst = 0.75F}, .spacing = {0.5F, 0.8F, 0.6F}, .orientation = {1.2F, 0.2F, 0.0F}, .spread = 0.8F, .turn = 0.5F, .share = 0.64F, .aperture = 0.0015F, .aperture_spread = 0.8F, .scaling = 0.5F, .slip = 2.0F, .sheets = 2U, .ratio = 0.5F, .taper = 0.5F, .segment = 0.2F, .zone = 1.0F, .seed = 15U},
    .finish = {.relief = 1.0F, .swell_pitch = 0.02F, .easing = 0.0002F},
};

PRESET material_banded material_banded_quartzite = {
    .layering = {
        .folds = {
            {.amplitude = 0.0025F, .wavelength = 0.03F, .hinge = 0.08F, .persistence = 0.02F, .roughness = 0.55F, .calm = 0.2F, .octaves = 4U},
            {.amplitude = 0.012F, .wavelength = 0.35F, .hinge = 0.6F, .persistence = 0.15F, .roughness = 0.3F, .octaves = 2U},
        },
        .beds = {.thickness = 1.0F},
        .laminae = {.contrast = {1.4F, 0.9F, 1.0F, 1.5F}, .coherence = {0.2F, 0.3F, 0.3F, 0.3F}, .thickness = 0.0024F, .variation = 1.0F, .correlation = 0.3F, .extent = 30.0F, .pinching = 1.4F, .gradation = 0.5F, .doublings = 7U, .seed = 6U},
        .inclination = 1.5F, .azimuth = 1.5708F, .seed = 103U,
    },
    .minerals = {
        {.color = {0.56F, 0.48F, 0.38F, 1.0F}, .radius = {1.2e-3F, 1.0e-3F, 8.0e-4F, 1.0F}, .roughness = 0.30F, .ior = 1.55F},
        {.color = {0.18F, 0.165F, 0.115F, 1.0F}, .radius = {1.0e-4F, 1.0e-4F, 1.0e-4F, 1.0F}, .roughness = 0.38F, .ior = 1.58F},
        {.color = {0.44F, 0.31F, 0.19F, 1.0F}, .radius = {2.0e-4F, 1.0e-4F, 5.0e-5F, 1.0F}, .roughness = 0.34F, .ior = 1.55F},
        {.color = {0.68F, 0.64F, 0.57F, 1.0F}, .radius = {2.0e-3F, 1.8e-3F, 1.6e-3F, 1.0F}, .roughness = 0.26F, .ior = 1.55F},
    },
    .shares = {0.0F, 0.10F, 0.16F, 0.20F},
    .grain = {.size = 0.0008F, .elongation = 0.7F, .purity = 0.6F, .shade = 0.2F},
    .mottling = {.strength = {3.4F, -1.0F, 1.0F, 0.0F}, .wavelength = 0.02F, .elongation = {6.0F, 6.0F}, .roughness = 0.7F, .octaves = 6U},
    .inclusions = {{.spacing = 0.03F, .elongation = 3.0F, .size = 0.4F, .occupancy = 0.06F, .raggedness = 1.2F, .scales = 4U, .concentration = 0.5F, .mineral = 1U}},
};

PRESET material_filling material_filling_cement = {.color = {0.64F, 0.53F, 0.40F, 1.0F}, .roughness = 0.55F, .sag = 3.0e-4F};
PRESET material_filling material_filling_resin = {.color = {0.58F, 0.46F, 0.33F, 0.8F}, .roughness = 0.12F, .sag = 5.0e-5F};
