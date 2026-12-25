#pragma once

#include "../structure/layering.h"
#include "../structure/solids.h"
#include "finish.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_banded_minerals = 4, material_banded_partings = 2, material_banded_inclusions = 3, material_banded_tools = 2, material_mottling_octaves = 12, material_inclusion_scales = 8 };

typedef enum material_contact : uint32_t { material_contact_lamina, material_contact_bed } material_contact;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_banded_grain {
    float size PARAMETER(parameter_unit_meter, 0.000001F, 0.1F, "Mean width of a crystal across the pole of the undeformed layers, crystals growing anew after the folds") USUAL(0.0001F, 0.003F);
    float elongation PARAMETER(parameter_unit_one, 0.05F, 50.0F, "Length of a crystal along that pole over its width");
    float purity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the crystals holding one mineral, the rest being too fine to tell apart");
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of tone between crystals of one mineral");
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Spread of height between crystals");
} material_banded_grain;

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
    float gathering PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Octaves the share of taken sites swings by between places, 0 sowing them evenly") USUAL(0.0F, 4.0F);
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
    uint32_t scales PARAMETER(parameter_unit_one, 0, material_inclusion_scales, "Generations, each half the size of the last");
    uint32_t mineral PARAMETER(parameter_unit_one, 0, material_banded_minerals - 1, "Mineral that lines a pore or makes a clast");
} material_inclusion;

typedef struct ROLE(substance, 1.0F) material_banded {
    material_layering layering;
    material_constituent minerals[material_banded_minerals];
    simd_float4 shares PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share of the volume each mineral takes, the first taking what the others leave");
    material_banded_grain grain;
    material_parting partings[material_banded_partings];
    material_mottling mottling;
    material_inclusion inclusions[material_banded_inclusions];
    material_fracture_walls cleft MEANING("Shape of the break where the block is split along its layers, of no amplitude where it is sawn");
    float riser PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a layer its broken edge slopes over");
    float clarity PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth under the face from which the layers still show, 0 for an opaque body");
    packed_float3 quarry PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Place of the block in its quarry");
    STAGE
} material_banded;

typedef struct ROLE(finish, 0.3F) material_filling {
    simd_float4 color COLOR("Color of the filler, linear Rec.709, and its opacity, 0 leaving the voids open");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the filler");
    float sag PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of the filler below the face");
    STAGE
} material_filling;

typedef struct ROLE(substance, 1.0F) material_banded_stone {
    material_slabs slabs;
    material_banded rock;
    material_fractures cracks MEANING("Healed cracks that displace the layers");
    material_filling filling;
    material_figure tooling MEANING("Marks of the chisel, the hammer or the point, added to each other")[material_banded_tools];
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

static inline auto glimpsed(const material_layering layering, const Strata_point at, const float3 inward) -> Layered {
    constexpr metal::float2x2 laguerre(float2(0.585786F, 0.853553F), float2(3.414214F, 0.146447F));
    const Layered near = layering(at.displaced(inward * laguerre[0].x));
    const Layered far = layering(at.displaced(inward * laguerre[1].x));
    return {at, near.bed, near.lamina, near.grade * laguerre[0].y + far.grade * laguerre[1].y, near.unseen};
}

static inline auto crystal(const material_banded_grain grain, const Strata_point block, const uint field) -> Crystal {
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
    const float4 held = metal::select(float4(0.0F), float4(1.0F), draw >= float4(upper.z, 0.0F, upper.xy) && draw < float4(INFINITY, upper));
    return {metal::mix(rock.parts, held, share), rock.segregation, rock.depth, rock.pores, rock.roughness};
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

struct Embedded {
    Dual_vector<3, 3> local;
    float height;
    float radius;
    float fade;
    uint stream;

    auto level(const float elongation) const -> Dual<3> { return length(local * (1.0F / float3(elongation, 1.0F, elongation))); }
};

static inline auto embedded(const material_inclusion kind, const uint scale, const Strata_point at, const float porosity, const uint field) -> Embedded {
    constexpr float company = 8.0F;
    const Dual<3> axes[] = {at.along, at.depth, at.strike};
    const float2 lean = metal::abs(bearing(metal::min(kind.tilt, M_PI_2_F)));
    const float height = kind.spacing * metal::exp2(-float(scale));
    const float3 cell = height * float3(kind.elongation, lean.x + kind.elongation * lean.y, kind.elongation);
    const uint stream = branch(field, scale);
    const Cell_lattice lattice{Noise_point(at.position() / cell), 1.0F, stream};
    const Voronoi_neighbors near = voronoi_ranked(lattice, 2.0F);
    const float3 apart = (lattice.point.local - near.first.site).xyz;
    const float4 draw = unit_draws(near.first.cell, branch(stream, 1U));
    const auto common = [&](const uint lane, const float3 lengths) { return gradient_noise(branch(field, uint(material_inclusion_scales) + lane)).scaled(1.0F / lengths)(at.position() / cell - apart).value / noise_deviation; };
    const float shared = kind.alignment > 0.0F ? common(0U, float3(company)) : 0.0F;
    const float crowd = kind.gathering > 0.0F ? metal::exp2(kind.gathering * (common(1U, float3(company, 1.0F, company)) - 0.5F * M_LN2_F * kind.gathering)) : 1.0F;
    const float turn = kind.tilt * metal::mix(2.0F * draw.z - 1.0F, metal::clamp(shared, -1.0F, 1.0F), kind.alignment);
    const float heading = math_tau * draw.y * (1.0F - kind.alignment);
    const float edge = 0.5F * (near.second.order - near.first.order) / metal::distance(near.first.site, near.second.site);
    return {turned(float3(metal::sin(heading), 0.0F, metal::cos(heading)), turn) * Dual_vector<3, 3>::made([&](const int axis) { return axes[axis].mapped(apart[axis] * cell[axis], 1.0F); }),
        height,
        0.5F * kind.size * height * metal::sqrt(metal::saturate(1.0F - safe_div(draw.x, kind.occupancy * porosity * crowd, 1.0F))),
        metal::saturate(2.0F * edge),
        stream};
}

static inline auto draped(const material_inclusion kind, const Strata_point at, const uint field) -> Strata_point {
    const auto parted = [&] {
        const Embedded body = embedded(kind, 0U, at, 1.0F, field);
        const Dual<3> level = body.level(kind.elongation) / metal::max(body.radius, FLT_MIN);
        const Dual<3> squeeze = body.local[1] / max(level * level, 1.0F) * (-kind.draping * body.fade);
        return body.radius > 0.0F ? Strata_point{at.along, at.depth + squeeze, at.strike, at.bulge, at.pixel} : at;
    };
    return kind.draping > 0.0F && kind.scales > 0U ? parted() : at;
}

static inline auto included(const Rock_texture rock, const material_inclusion kind, const Strata_point at, const Surface_location stock, const float porosity, const uint field) -> Rock_texture {
    constexpr float lobes = 2.0F;
    return fold(Steps<material_inclusion_scales>(kind.scales), rock, [&](const uint scale, const Rock_texture host) {
        const Embedded found = embedded(kind, scale, at, kind.draping > 0.0F ? 1.0F : porosity, field);
        const float seen = metal::saturate(found.radius / stock.footprint());
        const auto opened = [&] {
            const Dual<3> ragged = gradient_noise(branch(found.stream, 2U)).scaled(lobes / found.height)(at.place()) * (kind.raggedness * found.radius);
            const Dual<3> body = found.level(kind.elongation) + ragged - found.radius;
            const Dual<3> hollow = kind.shell > 0.0F ? max(body, -(body + kind.shell * found.radius)) : body;
            const Dual<2> wall = along(kind.opening > 0.0F ? max(hollow, found.local[1] - found.radius * (1.0F - 2.0F * kind.opening)) : hollow, stock);
            const float covered = seen * coverage(wall).value;
            const float crusted = kind.rim > 0.0F ? seen * coverage(wall - Dual<2>(kind.rim)).value : covered;
            const Rock_texture filled = host.taken(kind.mineral, crusted * kind.concentration);
            return Rock_texture{filled.parts,
                host.segregation,
                max(host.depth * (1.0F - covered * (1.0F - kind.openness)), max(-wall, 0.0F) * (2.0F * kind.openness * seen)),
                metal::mix(host.pores, kind.openness, covered),
                metal::mix(host.roughness, kind.openness * kind.roughness, covered)};
        };
        return seen > 0.0F ? opened() : host;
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
    const auto kind_stream = [&](const uint index) { return stream(3U + uint(material_banded_partings) + index); };
    const Strata_point laid = fold(Steps<material_banded_inclusions>(), point, [&](const uint index, const Strata_point at) { return draped(inclusions[index], at, kind_stream(index)); });
    const Crystal lump = crystal(grain, undeformed(layering, face), stream(1U));
    const Strata_point sampled = laid.displaced(lump.travel * (lump.deviation * grain.purity));
    const Layered layers = clarity > 0.0F ? glimpsed(layering, sampled, outward * -clarity) : layering(sampled);
    const Dual<3> patch = swing(mottling, laid, stream(2U));
    const float4 stops = M_LN2_F * mottling.strength;
    const float4 grade = layers.grade * metal::exp(stops * patch.value);
    const Rock_texture layered = apportioned(this->shares * float4(0.0F, grade.xyz), float4(0.0F, (layers.unseen + stops * stops * patch.variance).xyz));
    const float coarse = grain.purity * metal::min(grade.w, 1.0F);
    const Rock_texture crystalline = crystallized(layered, lump.draw.x, coarse * lump.deviation);
    const Rock_texture filmed = fold(Steps<material_banded_partings>(), crystalline, [&](const uint index, const Rock_texture rock) {
        return veneered(rock, partings[index], layers, face, stream(3U + index));
    });
    const Rock_texture texture = fold(Steps<material_banded_inclusions>(), filmed, [&](const uint index, const Rock_texture rock) {
        return included(rock, inclusions[index], point, face, grade.w, kind_stream(index));
    });

    const float unmixed = 1.0F - (1.0F - texture.segregation) * (1.0F - coarse * (1.0F - lump.deviation * lump.deviation));
    const material_constituent mean = aggregated(minerals, texture.parts, unmixed);
    const float2 varied_crystal = lump.deviation * (2.0F * lump.draw.yz - 1.0F);
    const material_constituent made{metal::saturate(mean.color * (1.0F + grain.shade * varied_crystal.x)), mean.radius, metal::max(mean.roughness, texture.roughness), mean.ior, mean.metalness, mean.relief};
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

// --- [PRESETS] -------------------------------------------------------------------------

#define EVEN .variation = 1.0F, .pinching = 1.0F
#define MINED(red, green, blue, path, shine) {.color = {red, green, blue, 1.0F}, .radius = {path, 0.8F * (path), 0.7F * (path), 1.0F}, .roughness = shine, .ior = 1.6F}
#define FINISHED(shine) .finish = {.roughness = shine, .relief = 1.0F, .swell_pitch = 0.02F, .easing = 0.0002F}
#define SEALED(opening, red, green, blue) .filling = {.body = MINED(red, green, blue, 4.0e-4F, 0.1F), .margin = MINED(0.4F * (red), 0.3F * (green), 0.2F * (blue), 1.0e-4F, 0.14F), .alteration = {0.86F, 0.66F, 0.42F, 0.5F}, .alteration_reach = 0.004F, .alteration_spread = 1.0F, .opacity = 0.8F, .band = 0.001F, .batter = 0.2F, .margin_width = 0.2F * (opening), .margin_spread = 1.0F}, .aperture = opening, .aperture_spread = 0.7F, .scaling = 0.5F, .spread = 0.8F, .share = 0.7F, .sheets = 2U, .ratio = 0.5F, .taper = 0.5F, .segment = 0.2F, .zone = 1.0F, .curl_reach = 0.01F

// --- [LAYERS]

PRESET material_layering material_layering_schist = {
    .folds = {{.amplitude = 0.006F, .wavelength = 0.03F, .hinge = 0.2F, .persistence = 0.03F, .vergence = 0.5F, .roughness = 0.45F, .calm = 0.3F, .octaves = 4U},
        {.amplitude = 0.10F, .wavelength = 0.17F, .hinge = 0.6F, .persistence = 0.2F, .vergence = 0.35F, .cuspation = 0.2F, .roughness = 0.35F, .octaves = 2U},
        {.amplitude = 0.08F, .wavelength = 0.45F, .hinge = 1.5F, .persistence = 0.6F, .bearing = 0.6F, .octaves = 1U}},
    .beds = {.thickness = 1.0F, .extent = 10.0F},
    .laminae = {EVEN, .contrast = {1.6F, 3.0F, 1.6F, 0.5F}, .coherence = {0.16F, 0.2F, 0.3F, 0.3F}, .thickness = 0.0012F, .correlation = 0.25F, .extent = 26.0F, .gradation = 0.4F, .fading = 0.7F, .doublings = 7U, .seed = 1U},
    .inclination = 1.45F, .azimuth = 1.5708F, .seed = 4U
};

PRESET material_layering material_layering_gneiss = {
    .folds = {{.amplitude = 0.006F, .wavelength = 0.07F, .hinge = 0.4F, .persistence = 0.03F, .vergence = 0.6F, .roughness = 0.5F, .calm = 0.6F, .octaves = 3U},
        {.amplitude = 0.10F, .wavelength = 0.45F, .hinge = 1.5F, .persistence = 0.14F, .vergence = 0.6F, .cuspation = 0.25F, .roughness = 0.35F, .calm = 0.45F, .octaves = 3U},
        {.amplitude = 0.09F, .wavelength = 1.3F, .hinge = 3.0F, .persistence = 1.8F, .bearing = 0.4F, .octaves = 1U}},
    .beds = {.thickness = 2.0F, .extent = 10.0F},
    .laminae = {EVEN, .contrast = {2.8F, 2.0F, 0.0F, 0.0F}, .coherence = {0.3F, 0.3F, 0.3F, 0.3F}, .thickness = 0.0016F, .correlation = 0.3F, .extent = 40.0F, .gradation = 0.9F, .fading = 0.8F, .doublings = 8U, .seed = 2U},
    .inclination = 1.4F, .azimuth = 2.24F, .seed = 9U
};

PRESET material_layering material_layering_crust = {
    .folds = {{.amplitude = 0.003F, .wavelength = 0.018F, .hinge = 0.03F, .persistence = 0.012F, .cuspation = 0.5F, .roughness = 0.5F, .calm = 0.4F, .octaves = 4U},
        {.amplitude = 0.03F, .wavelength = 0.2F, .hinge = 0.3F, .persistence = 0.07F, .cuspation = 0.3F, .roughness = 0.5F, .calm = 0.55F, .octaves = 3U},
        {.amplitude = 0.04F, .wavelength = 1.4F, .hinge = 1.5F, .persistence = 0.8F, .octaves = 1U}},
    .beds = {.thickness = 1.0F, .extent = 10.0F},
    .laminae = {EVEN, .contrast = {1.3F, 1.8F, 1.4F, 3.0F}, .coherence = {0.32F, 0.4F, 0.35F, 0.5F}, .thickness = 0.0026F, .correlation = 0.42F, .extent = 12.0F, .gradation = 0.9F, .fading = 0.8F, .doublings = 6U, .seed = 3U},
    .inclination = 1.5F, .azimuth = 1.5708F, .seed = 21U
};

PRESET material_layering material_layering_agate = {
    .folds = {{.amplitude = 0.002F, .wavelength = 0.03F, .hinge = 0.04F, .persistence = 0.09F, .cuspation = 0.7F, .roughness = 0.35F, .calm = 0.4F, .octaves = 2U},
        {.amplitude = 0.09F, .wavelength = 0.3F, .hinge = 0.35F, .persistence = 0.3F, .cuspation = 0.35F, .roughness = 0.4F, .calm = 0.2F, .octaves = 3U},
        {.amplitude = 0.3F, .wavelength = 1.2F, .hinge = 1.4F, .persistence = 1.4F, .octaves = 1U}},
    .beds = {.thickness = 1.0F, .extent = 10.0F},
    .laminae = {EVEN, .contrast = {1.6F, 2.2F, 2.4F, 1.0F}, .coherence = {0.34F, 0.3F, 0.34F, 0.5F}, .thickness = 0.0034F, .correlation = 0.4F, .extent = 22.0F, .gradation = 0.9F, .fading = 0.7F, .doublings = 6U, .seed = 5U},
    .inclination = 1.35F, .azimuth = 2.4F, .seed = 61U
};

PRESET material_layering material_layering_dune = {
    .folds = {{.amplitude = 0.0008F, .wavelength = 0.03F, .hinge = 0.06F, .persistence = 0.03F, .roughness = 0.5F, .calm = 0.4F, .octaves = 3U}, {.amplitude = 0.02F, .wavelength = 0.45F, .hinge = 0.6F, .persistence = 0.18F, .roughness = 0.3F, .octaves = 2U}},
    .beds = {.contrast = {0.5F, 0.5F, 0.4F, 0.0F}, .coherence = {0.3F, 0.3F, 0.3F, 0.3F}, .thickness = 0.10F, .variation = 0.88F, .correlation = 0.2F, .extent = 5.0F, .pinching = 1.2F, .doublings = 4U, .seed = 1U},
    .laminae = {.contrast = {0.8F, 0.9F, 0.8F, 0.0F}, .coherence = {0.2F, 0.3F, 0.3F, 0.3F}, .thickness = 0.004F, .variation = 0.8F, .correlation = 0.25F, .extent = 60.0F, .pinching = 0.6F, .gradation = 0.9F, .fading = 0.9F, .doublings = 5U, .seed = 5U},
    .inclination = 1.5F, .azimuth = 1.5708F, .foreset = 0.44F, .tangency = 0.45F, .wander = 0.8F, .seed = 83U
};

PRESET material_layering material_layering_marl = {
    .folds = {{.amplitude = 0.003F, .wavelength = 0.06F, .hinge = 0.08F, .persistence = 0.04F, .roughness = 0.5F, .octaves = 3U}},
    .beds = {EVEN, .contrast = {0.4F, 0.4F, 0.3F, 0.8F}, .coherence = {0.3F, 0.3F, 0.3F, 0.3F}, .thickness = 0.06F, .correlation = 0.3F, .extent = 9.0F, .doublings = 4U, .seed = 7U},
    .laminae = {EVEN, .contrast = {0.5F, 0.5F, 0.5F, 0.6F}, .coherence = {0.3F, 0.3F, 0.3F, 0.3F}, .thickness = 0.006F, .correlation = 0.3F, .extent = 14.0F, .gradation = 1.0F, .fading = 0.5F, .doublings = 5U, .seed = 8U},
    .inclination = 1.5F, .azimuth = 1.5708F, .seed = 57U
};

PRESET material_layering material_layering_cleavage = {
    .folds = {{.amplitude = 0.0004F, .wavelength = 0.02F, .hinge = 0.05F, .persistence = 0.02F, .roughness = 0.6F, .octaves = 4U}, {.amplitude = 0.003F, .wavelength = 0.3F, .hinge = 0.4F, .persistence = 0.5F, .roughness = 0.3F, .octaves = 2U}},
    .beds = {.thickness = 1.0F, .extent = 10.0F},
    .laminae = {EVEN, .contrast = {0.9F, 1.8F, 1.2F, 0.0F}, .coherence = {0.2F, 0.2F, 0.2F, 0.2F}, .thickness = 0.0014F, .correlation = 0.3F, .extent = 200.0F, .doublings = 5U, .seed = 5U},
    .inclination = 0.012F, .azimuth = 0.6F, .seed = 91U
};

// --- [BODIES]

#define VOIDS(pitch, taken) {.spacing = pitch, .elongation = 2.6F, .size = 0.42F, .occupancy = taken, .gathering = 1.0F, .raggedness = 0.7F, .tilt = 0.6F, .alignment = 0.85F, .rim = 0.0004F, .openness = 1.0F, .roughness = 0.8F, .concentration = 0.3F, .scales = 4U, .mineral = 3U}

PRESET material_inclusion material_inclusion_pisoid = {.spacing = 0.09F, .elongation = 1.8F, .size = 0.6F, .occupancy = 0.10F, .gathering = 2.0F, .raggedness = 0.5F, .tilt = 0.4F, .draping = 0.9F, .rim = 0.001F, .concentration = 0.6F, .scales = 1U, .mineral = 3U};
PRESET material_inclusion material_inclusion_reed = {.spacing = 0.03F, .elongation = 0.16F, .size = 0.8F, .occupancy = 0.45F, .gathering = 1.0F, .raggedness = 0.25F, .tilt = 0.35F, .alignment = 0.7F, .rim = 0.0012F, .openness = 1.0F, .roughness = 0.9F, .concentration = 0.5F, .scales = 2U, .mineral = 3U};
PRESET material_inclusion material_inclusion_valve = {.spacing = 0.012F, .elongation = 2.2F, .size = 0.5F, .occupancy = 0.35F, .gathering = 1.5F, .raggedness = 0.15F, .tilt = 1.2F, .shell = 0.25F, .opening = 0.5F, .concentration = 0.85F, .scales = 3U, .mineral = 3U};
PRESET material_inclusion material_inclusion_crinoid = {.spacing = 0.02F, .elongation = 1.0F, .size = 0.32F, .occupancy = 0.2F, .gathering = 1.0F, .raggedness = 0.08F, .tilt = 1.5F, .shell = 0.3F, .concentration = 0.8F, .scales = 2U, .mineral = 3U};
PRESET material_inclusion material_inclusion_hash = {.spacing = 0.006F, .elongation = 1.7F, .size = 0.5F, .occupancy = 0.5F, .raggedness = 0.8F, .tilt = 1.2F, .concentration = 0.6F, .scales = 2U, .mineral = 1U};
PRESET material_inclusion material_inclusion_lens = {.spacing = 0.03F, .elongation = 2.8F, .size = 0.4F, .occupancy = 0.10F, .gathering = 2.0F, .raggedness = 0.4F, .draping = 1.0F, .rim = 0.0004F, .concentration = 0.8F, .scales = 1U, .mineral = 1U};

// --- [MARBLES]

PRESET material_banded_stone material_banded_stone_cipollino = {
    .rock = {.layering = material_layering_schist, .minerals = {MINED(0.72F, 0.74F, 0.69F, 4.6e-4F, 0.1F), MINED(0.065F, 0.115F, 0.08F, 7.0e-5F, 0.17F), MINED(0.27F, 0.25F, 0.055F, 8.0e-5F, 0.12F), MINED(0.34F, 0.45F, 0.47F, 2.0e-4F, 0.12F)}, .shares = {0.0F, 0.27F, 0.09F, 0.30F},
        .grain = {.size = 0.0011F, .elongation = 0.9F, .purity = 1.0F, .shade = 0.3F}, .mottling = {.strength = {1.4F, -1.8F, -1.2F, 0.0F}, .wavelength = 0.012F, .elongation = {5.0F, 5.0F}, .roughness = 0.75F, .octaves = 4U}},
    FINISHED(0.0F)
};

PRESET material_banded_stone material_banded_stone_palissandro = {
    .rock = {.layering = material_layering_gneiss, .minerals = {MINED(0.64F, 0.47F, 0.4F, 4.6e-4F, 0.12F), MINED(0.036F, 0.023F, 0.026F, 5.0e-5F, 0.09F), MINED(0.42F, 0.24F, 0.17F, 2.0e-4F, 0.13F), {.color = {0.66F, 0.38F, 0.1F, 1.0F}, .radius = {2.0e-4F, 1.0e-4F, 5.0e-5F, 1.0F}, .roughness = 0.24F, .ior = 1.6F, .metalness = 0.7F}}, .shares = {0.0F, 0.42F, 0.16F, 0.0F},
        .grain = {.size = 0.0006F, .elongation = 0.5F, .purity = 0.5F, .shade = 0.2F},
        .partings = {{.thickness = 0.0007F, .occupancy = 0.22F, .reach = 0.1F, .swelling = 3.0F, .mineral = 1U}, {.thickness = 0.005F, .occupancy = 0.02F, .reach = 0.03F, .swelling = 4.0F, .mineral = 3U}},
        .mottling = {.strength = {3.0F, -3.0F, 0.0F, 0.0F}, .wavelength = 0.025F, .elongation = {10.0F, 10.0F}, .roughness = 0.75F, .octaves = 7U}},
    .cracks = {SEALED(0.0018F, 0.62F, 0.4F, 0.3F), .walls = {.amplitude = 0.02F, .reach = 0.4F, .hurst = 0.8F}, .spacing = {0.6F, 0.9F, 0.9F}, .orientation = {1.7F, 0.2F, 0.0F}, .turn = 0.3F, .slip = 3.0F, .seed = 5U},
    FINISHED(0.0F)
};

PRESET material_banded material_banded_quartzite = {
    .layering = material_layering_marl, .minerals = {MINED(0.52F, 0.45F, 0.35F, 1.2e-3F, 0.3F), MINED(0.15F, 0.15F, 0.11F, 1.0e-4F, 0.38F), MINED(0.42F, 0.31F, 0.19F, 2.0e-4F, 0.34F), MINED(0.66F, 0.63F, 0.56F, 2.0e-3F, 0.26F)}, .shares = {0.0F, 0.08F, 0.2F, 0.25F},
    .grain = {.size = 0.001F, .elongation = 0.9F, .purity = 0.4F, .shade = 0.12F}, .mottling = {.strength = {2.6F, -1.0F, 1.6F, 0.0F}, .wavelength = 0.016F, .elongation = {2.5F, 2.5F}, .roughness = 0.75F, .octaves = 6U}, .inclusions = {material_inclusion_lens}, .clarity = 0.0015F
};

// --- [TRAVERTINES]

#define TRAVERTINE(pitch, taken, crust, shrub, silt, spar) .layering = material_layering_crust, .minerals = {crust, shrub, silt, spar}, .shares = {0.0F, 0.34F, 0.22F, 0.10F}, .grain = {.size = 0.0006F, .elongation = 1.3F, .purity = 0.35F, .shade = 0.2F}, .mottling = {.strength = {2.4F, -2.0F, 1.2F, 1.5F}, .wavelength = 0.03F, .elongation = {3.0F, 3.0F}, .roughness = 0.74F, .octaves = 8U}, .inclusions = {VOIDS(pitch, taken), material_inclusion_pisoid}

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
    .slabs = {.orientation = {0.0F, 1.48F, 0.0F}},
    .rock = {TRAVERTINE(0.011F, 0.9F, MINED(0.6F, 0.5F, 0.37F, 8.0e-4F, 0.12F), MINED(0.36F, 0.25F, 0.15F, 2.0e-4F, 0.16F), MINED(0.42F, 0.37F, 0.3F, 2.0e-4F, 0.15F), MINED(0.7F, 0.62F, 0.5F, 1.2e-3F, 0.1F)), .quarry = {31.0F, 9.0F, 5.0F}},
    .filling = {.color = {0.5F, 0.41F, 0.3F, 1.0F}, .roughness = 0.35F, .sag = 2.0e-4F}, FINISHED(0.0F)
};
PRESET material_banded_stone material_banded_stone_tufa = {
    .rock = {.layering = material_layering_crust, .minerals = {MINED(0.52F, 0.43F, 0.31F, 3.0e-4F, 0.8F), MINED(0.27F, 0.18F, 0.1F, 1.0e-4F, 0.85F), MINED(0.36F, 0.32F, 0.25F, 1.0e-4F, 0.85F), MINED(0.62F, 0.55F, 0.44F, 5.0e-4F, 0.75F)}, .shares = {0.0F, 0.3F, 0.25F, 0.1F},
        .grain = {.size = 0.0009F, .elongation = 1.0F, .purity = 0.5F, .shade = 0.25F, .relief = 2.5e-4F}, .mottling = {.strength = {2.0F, 1.0F, -1.0F, 2.0F}, .wavelength = 0.03F, .elongation = {1.6F, 1.6F}, .roughness = 0.75F, .octaves = 7U},
        .inclusions = {VOIDS(0.024F, 1.6F), material_inclusion_reed, material_inclusion_pisoid}, .cleft = {.amplitude = 0.008F, .reach = 0.12F, .hurst = 0.7F}, .riser = 0.8F, .quarry = {43.0F, 2.0F, 8.0F}},
    FINISHED(0.8F)
};

// --- [LIMESTONES]

#define SHELLY(ground, clay, residue, spar) .layering = material_layering_marl, .minerals = {ground, clay, residue, spar}, .shares = {0.0F, 0.22F, 0.1F, 0.06F}, .grain = {.size = 0.0005F, .elongation = 1.0F, .purity = 0.3F, .shade = 0.12F}, .mottling = {.strength = {1.6F, 1.0F, -0.8F, 1.2F}, .wavelength = 0.05F, .elongation = {2.0F, 2.0F}, .roughness = 0.72F, .octaves = 7U}

PRESET material_banded_stone material_banded_stone_limestone_shell = {
    .rock = {SHELLY(MINED(0.45F, 0.4F, 0.35F, 5.0e-4F, 0.45F), MINED(0.29F, 0.25F, 0.21F, 2.0e-4F, 0.5F), MINED(0.2F, 0.18F, 0.16F, 1.0e-4F, 0.5F), MINED(0.62F, 0.58F, 0.52F, 9.0e-4F, 0.35F)), .inclusions = {material_inclusion_valve, material_inclusion_crinoid, material_inclusion_hash}},
    FINISHED(0.45F)
};
PRESET material_banded_stone material_banded_stone_limestone_stylolite = {
    .rock = {SHELLY(MINED(0.5F, 0.44F, 0.36F, 6.0e-4F, 0.1F), MINED(0.36F, 0.3F, 0.23F, 2.0e-4F, 0.12F), MINED(0.11F, 0.085F, 0.07F, 5.0e-5F, 0.2F), MINED(0.64F, 0.59F, 0.52F, 1.0e-3F, 0.08F)), .partings = {{.thickness = 0.0011F, .occupancy = 0.8F, .reach = 0.06F, .swelling = 1.2F, .suture = 0.007F, .tooth = 0.005F, .contact = material_contact_bed, .mineral = 2U}}, .inclusions = {material_inclusion_valve, material_inclusion_hash}, .quarry = {13.0F, 5.0F, 0.0F}},
    .cracks = {SEALED(0.0008F, 0.62F, 0.57F, 0.5F), .walls = {.amplitude = 0.006F, .reach = 0.15F, .hurst = 0.8F}, .spacing = {0.25F, 0.3F, 0.3F}, .orientation = {1.3F, 0.3F, 0.0F}, .turn = 0.7F, .seed = 8U},
    FINISHED(0.0F)
};

// --- [ONYXES]

#define CRUSTED(clear, second, third, milk) .layering = material_layering_agate, .minerals = {clear, second, third, milk}, .grain = {.size = 0.0016F, .elongation = 3.0F, .purity = 0.3F, .shade = 0.12F}, .partings = {{.thickness = 0.0006F, .occupancy = 0.06F, .reach = 0.2F, .swelling = 2.0F, .mineral = 3U}}, .mottling = {.strength = {1.4F, -0.8F, -2.4F, 1.5F}, .wavelength = 0.04F, .elongation = {5.0F, 5.0F}, .roughness = 0.72F, .octaves = 6U}, .clarity = 0.004F

PRESET material_banded_stone material_banded_stone_onyx = {
    .rock = {CRUSTED(MINED(0.7F, 0.69F, 0.67F, 6.0e-3F, 0.05F), MINED(0.4F, 0.375F, 0.36F, 1.6e-2F, 0.04F), MINED(0.42F, 0.47F, 0.52F, 1.2e-2F, 0.04F), MINED(0.9F, 0.89F, 0.88F, 2.0e-3F, 0.06F)), .shares = {0.0F, 0.42F, 0.08F, 0.28F}},
    FINISHED(0.0F)
};
PRESET material_banded_stone material_banded_stone_onyx_amber = {
    .rock = {CRUSTED(MINED(0.68F, 0.52F, 0.41F, 6.0e-3F, 0.05F), MINED(0.38F, 0.085F, 0.01F, 5.0e-3F, 0.04F), MINED(0.14F, 0.022F, 0.005F, 2.0e-3F, 0.05F), MINED(0.4F, 0.31F, 0.2F, 4.0e-3F, 0.07F)), .shares = {0.0F, 0.5F, 0.16F, 0.18F}, .quarry = {5.0F, 8.0F, 2.0F}},
    .cracks = {SEALED(0.0016F, 0.74F, 0.46F, 0.24F), .walls = {.amplitude = 0.03F, .reach = 0.3F, .hurst = 0.8F}, .spacing = {0.35F, 0.9F, 0.9F}, .orientation = {0.45F, 0.3F, 0.0F}, .turn = 0.35F, .slip = 5.0F, .seed = 6U},
    FINISHED(0.0F)
};

// --- [SANDSTONES]

#define SANDY(quartz, iron, silt, feldspar) .layering = material_layering_dune, .minerals = {quartz, iron, silt, feldspar}, .shares = {0.0F, 0.24F, 0.07F, 0.18F}, .grain = {.size = 0.0003F, .elongation = 0.9F, .purity = 0.8F, .shade = 0.4F, .relief = 1.6e-4F}, .mottling = {.strength = {0.7F, 0.5F, -0.4F, 0.0F}, .wavelength = 0.05F, .elongation = {6.0F, 6.0F}, .roughness = 0.65F, .octaves = 6U}
#define BUFF SANDY(MINED(0.56F, 0.44F, 0.31F, 3.0e-4F, 0.72F), MINED(0.27F, 0.135F, 0.07F, 1.0e-4F, 0.8F), MINED(0.2F, 0.15F, 0.11F, 1.0e-4F, 0.75F), MINED(0.74F, 0.68F, 0.57F, 6.0e-4F, 0.6F))

PRESET material_banded_stone material_banded_stone_sandstone = {.rock = {BUFF}, FINISHED(0.7F)};
PRESET material_banded_stone material_banded_stone_sandstone_red = {
    .rock = {SANDY(MINED(0.375F, 0.142F, 0.074F, 2.0e-4F, 0.72F), MINED(0.15F, 0.044F, 0.026F, 5.0e-5F, 0.8F), MINED(0.16F, 0.08F, 0.055F, 1.0e-4F, 0.75F), MINED(0.56F, 0.38F, 0.27F, 5.0e-4F, 0.6F)), .quarry = {23.0F, 6.0F, 0.0F}},
    FINISHED(0.7F)
};
PRESET material_banded_stone material_banded_stone_sandstone_split = {
    .rock = {BUFF, .cleft = {.amplitude = 0.009F, .reach = 0.12F, .hurst = 0.75F, .ductility = 0.1F}, .riser = 0.5F, .quarry = {2.0F, 0.7F, 1.0F}},
    FINISHED(0.75F)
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

#define CLEAVED(clay, carbon, rust, silt) .layering = material_layering_cleavage, .minerals = {clay, carbon, rust, silt}, .shares = {0.0F, 0.45F, 0.02F, 0.12F}, .grain = {.size = 0.0004F, .elongation = 0.2F, .purity = 0.8F, .shade = 0.35F, .relief = 6.0e-5F}, .mottling = {.strength = {-1.2F, 2.6F, 1.6F, 0.0F}, .wavelength = 0.05F, .elongation = {9.0F, 1.0F}, .roughness = 0.75F, .octaves = 6U}, .inclusions = {{.spacing = 0.02F, .elongation = 3.0F, .size = 0.35F, .occupancy = 0.3F, .gathering = 1.0F, .raggedness = 0.8F, .concentration = 0.8F, .scales = 3U, .mineral = 3U}}
#define BLUESTONE CLEAVED(MINED(0.108F, 0.1F, 0.093F, 5.0e-5F, 0.46F), MINED(0.058F, 0.06F, 0.064F, 5.0e-5F, 0.42F), MINED(0.24F, 0.125F, 0.055F, 5.0e-5F, 0.7F), MINED(0.23F, 0.215F, 0.19F, 5.0e-5F, 0.36F))
#define RUSTING .cracks = {SEALED(0.0013F, 0.42F, 0.39F, 0.33F), .walls = {.amplitude = 0.02F, .reach = 0.3F, .hurst = 0.75F}, .spacing = {0.5F, 0.8F, 0.6F}, .orientation = {1.2F, 0.2F, 0.0F}, .turn = 0.5F, .slip = 2.0F, .seed = 15U}

PRESET material_banded_stone material_banded_stone_slate = {.rock = {BLUESTONE, .cleft = {.amplitude = 0.007F, .reach = 0.35F, .hurst = 0.8F}, .riser = 0.1F}, RUSTING, FINISHED(0.0F)};
PRESET material_banded_stone material_banded_stone_slate_green = {
    .rock = {CLEAVED(MINED(0.128F, 0.14F, 0.115F, 5.0e-5F, 0.46F), MINED(0.07F, 0.085F, 0.074F, 5.0e-5F, 0.42F), MINED(0.2F, 0.13F, 0.06F, 5.0e-5F, 0.7F), MINED(0.24F, 0.26F, 0.21F, 5.0e-5F, 0.36F)), .cleft = {.amplitude = 0.006F, .reach = 0.35F, .hurst = 0.8F}, .riser = 0.1F, .quarry = {11.0F, 3.0F, 6.0F}},
    FINISHED(0.0F)
};
PRESET material_banded_stone material_banded_stone_slate_edge = {.slabs = {.orientation = {0.0F, 1.5708F, 0.0F}}, .rock = {BLUESTONE}, RUSTING, FINISHED(0.5F)};

// --- [FILLERS]

PRESET material_filling material_filling_cement = {.color = {0.64F, 0.53F, 0.4F, 1.0F}, .roughness = 0.55F, .sag = 3.0e-4F};
PRESET material_filling material_filling_resin = {.color = {0.58F, 0.46F, 0.33F, 0.8F}, .roughness = 0.12F, .sag = 5.0e-5F};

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
