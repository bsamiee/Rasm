#pragma once

#include "../structure/flow.h"
#include "finish.h"
#include "../stage.h"
#include "../structure/fractures.h"
#include "../structure/grain.h"
#include "../structure/layering.h"
#include "../../shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_vein_generations = 5, material_fleck_kinds = 2, material_fleck_levels = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.3F) material_ground {
    material_layering foliation MEANING("Layers that carry the impurity");
    material_variation grading MEANING("Change of the impurity from layer to layer");
    material_constituent matrix MEANING("Mineral of the body");
    material_constituent impurity MEANING("Mineral dispersed in it");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share of the impurity");
    float clouding PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of that share between clouds");
    float cloud PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Size of the largest cloud");
    float stretch PARAMETER(parameter_unit_one, 1.0F, 40.0F, "Length of a cloud along the layers over its thickness");
    float variety PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of that share between fragments");
    float straining PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Impurity gathered at unit strain over that of the resting rock");
    float clarity PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth under the face from which clouds and flecks still show, 0 for an opaque rock") USUAL(0.0F, 0.008F);
    material_grain grain MEANING("Crystals that interlock where the rock grew anew");
    uint32_t seed MEANING("Draw of the block");
#ifdef __METAL_VERSION__
    auto mineral(const struct Surface_location at, const uint element, const float strain) const -> material_constituent;
    auto crystallized(const material_constituent body, const struct Surface_location at) const -> material_constituent;
#endif
    STAGE
} material_ground;

typedef struct ROLE(finish, 0.3F) material_flecks {
    material_constituent body MEANING("Mineral of a fleck, or the wall of a shell");
    float share PARAMETER(parameter_unit_one, 0.0F, 0.6F, "Share of the rock taken by the balls that hold the flecks");
    float size PARAMETER(parameter_unit_meter, 0.00001F, 0.5F, "Length of the largest fleck");
    float least PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Smallest length over largest within one generation");
    uint32_t levels PARAMETER(parameter_unit_one, 0, material_fleck_levels, "Generations, each half as long as the one before");
    float elongation PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Breadth over length");
    float shell PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the breadth the wall takes, 1 for a solid fleck");
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Wander of the outline over the length");
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Frayed outline at 0, one that bends in wide sweeps at 1");
    float ductility PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Kinks of the outline sharp at 0 and flowing at 1");
    float grading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the length over which the edge fades into the rock");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the host color a fleck hides");
    uint32_t seed MEANING("Draw of the block");
#ifdef __METAL_VERSION__
    auto cover(const struct Surface_location at) const -> float;
#endif
    STAGE
} material_flecks;

typedef struct material_vein {
    material_fractures fractures;
    uint32_t carried PARAMETER(parameter_unit_one, 0, 1, "1 for a vein that opened before the rock moved and moved with it");
    material_grain grain MEANING("Crystals of its filling, of size 0 where they are too fine to tell apart");
} material_vein;

typedef struct ROLE(substance, 1.5F) material_veined {
    material_slabs slabs;
    material_flow flow MEANING("Motion of the rock");
    material_ground ground;
    material_flecks flecks[material_fleck_kinds];
    material_vein veins[material_vein_generations];
    material_stone_finish finish;
    STAGE
} material_veined;

#ifdef __METAL_VERSION__

#include "../../shading/strewing.h"

struct Fleck_cover {
    Dual<2> edge;
    float share;
};

struct Overlay {
    float3 color = 0.0F;
    float3 path = 0.0F;
    float hidden = 0.0F;
    float scattered = 0.0F;
    float conducting = 0.0F;
    float index = 0.0F;
    float gloss = 0.0F;
    float covered = 0.0F;
    float3 kept = 1.0F;
    Dual<2> rise;

    auto over(const material_constituent below, const float share, const float opacity = 1.0F) const -> Overlay {
        const float colored = (1.0F - hidden) * share * opacity;
        const float turned = colored * below.scattering;
        const float glossed = (1.0F - covered) * share;
        const float squared = below.roughness * below.roughness;
        return {.color = color + colored * float3(below.color) * kept,
            .path = path + turned * float3(below.free_path),
            .hidden = hidden + colored,
            .scattered = scattered + turned,
            .conducting = conducting + colored * below.metalness,
            .index = index + glossed * below.ior,
            .gloss = gloss + glossed * squared * squared,
            .covered = covered + glossed,
            .kept = kept,
            .rise = rise};
    }

    auto open() const -> bool { return metal::min(hidden, covered) < 1.0F - least_share; }

    auto constituent() const -> material_constituent {
        return {.color = color / hidden,
            .free_path = safe_div(path, float3(scattered)),
            .scattering = scattered / hidden,
            .roughness = metal::sqrt(metal::sqrt(gloss / covered)),
            .ior = index / covered,
            .metalness = conducting / hidden,
            .relief = 0.0F};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_ground::mineral(const Surface_location at, const uint element, const float strain) const -> material_constituent {
    constexpr uint clouds = 1U;
    const Layered layers = foliation(restored(foliation, at), Gradings::of(), Gradings::of(grading));
    const float blur = at.footprint();
    const Unevenness cloudy = wander<5U>(layers.point.position() / float3(stretch, 1.0F, stretch), cloud, brownian, 1.0F, blur, branch(seed, clouds)).uneven(0);
    const float own = normal_quantile(unit_draws(pcg(uint4(element, seed, 0U, 0U))).x);
    const float load = share * layers.grade.x * (1.0F + straining * strain) * cloudy(clouding) * lognormal(variety, own);
    return mingled(matrix, impurity, 1.0F - metal::exp(-metal::max(load, 0.0F)));
}

inline auto material_ground::crystallized(const material_constituent body, const Surface_location at) const -> material_constituent {
    constexpr uint crystals = 2U;
    return grain.size > 0.0F ? grained(grain, crystal(grain, undeformed(foliation, at), branch(seed, crystals)), body) : body;
}

inline auto material_ground::operator()(const Surface_state held) const -> Surface_state {
    const material_constituent rock = crystallized(mineral(held.stock, held.element, 0.0F), held.stock);
    return held.with<&Surface_state::surface, &Surface_state::constituent>(surfaced(rock, held.surface), 0U).raised(rock.relief);
}

inline auto material_flecks::cover(const Surface_location at) const -> float {
    constexpr uint outlines = 2U;
    const float hollow = 1.0F - shell;
    const float filled_share = (1.0F - hollow * hollow * hollow) * elongation * elongation;
    const auto painted = [&](const Fleck_cover held, const Strewn<3> fleck) {
        const float breadth = elongation * fleck.radius;
        const auto turn = turned(safe_normalize(2.0F * fleck.draw.yzw - 1.0F), math_tau * unit_draws(fleck.words).x);
        const Dual<2> outer = (length(turn * fleck.local * float3(1.0F, float2(1.0F / elongation))) - 1.0F) * breadth;
        return Fleck_cover{min(held.edge, shell < 1.0F ? max(outer, -(outer + shell * breadth)) : outer), held.share};
    };
    const auto merged = [&](const Fleck_cover held, const Fleck_cover placed, const Strewn_level level) {
        const auto outlined = [&] {
            const float ragged = raggedness > 0.0F ? raggedness * level.size * metal::clamp(wander<4U>(at.point, level.size, hurst, ductility, at.footprint(), branch(seed, outlines)).shift.x, -0.5F, 0.5F) : 0.0F;
            return coverage(placed.edge + ragged, grading * level.size).value;
        };
        const float seen = placed.edge.value < level.size ? outlined() : 0.0F;
        return Fleck_cover{held.edge, held.share + (1.0F - held.share) * metal::mix(level.share * filled_share, seen, level.seen)};
    };
    return strewn<3>({.share = share, .size = size, .least = least, .levels = levels, .stray = grading + raggedness}, at, seed, Fleck_cover{INFINITY, 0.0F}, painted, merged).share;
}

inline auto material_flecks::operator()(const Surface_state held) const -> Surface_state { return held.replaced(surfaced(body, held.surface), cover(held.stock) * opacity, 1U); }

inline auto material_veined::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint spar = 40U;

    struct Descent {
        Overlay above;
        Surface_location stock;
        uint element;
        float strain;
        bool resting;
    };

    const Surface_state sawn = slabs(held);
    const auto unmoved = [&](const Descent at) {
        const Flowed before = flow.undone(at.stock);
        return Descent{at.above, before.stock, at.element, before.strain, true};
    };
    const Descent rock = fold(Steps<material_vein_generations>(), Descent{Overlay{}, sawn.stock, sawn.element, 0.0F, false}, [&](const uint age, const Descent younger) {
        const auto& vein = veins[uint(material_vein_generations) - 1U - age];
        const auto& set = vein.fractures;
        const auto crossed = [&] {
            const Descent at = vein.carried > uint(younger.resting) ? unmoved(younger) : younger;
            const Fractured found = fractures(set, at.stock);
            const Filled laid = filled(set, found);
            const auto sparry = [&] { return grained(vein.grain, crystal(vein.grain, Strata_point::framed(metal::float3x3(1.0F), at.stock), branch(set.seed, spar)), laid.body); };
            const material_constituent body = vein.grain.size > 0.0F && laid.share.value > 0.0F ? sparry() : laid.body;
            const Overlay above = at.above.over(set.filling.margin, laid.margin.value).over(body, laid.share.value, set.filling.opacity);
            return Descent{with<&Overlay::kept, &Overlay::rise>(above, above.kept * laid.kept, above.rise + laid.rise + laid.share * (body.relief - laid.body.relief)), found.stock, set.divides() ? found.piece : at.element, at.strain, at.resting};
        };
        return set.sized() && set.divisions + set.sheets > 0U ? crossed() : younger;
    }, [](const Descent at) { return at.above.open(); });
    const auto grounded = [&] {
        const Descent at = rock.resting ? rock : unmoved(rock);
        const float3 inward = safe_normalize(metal::cross(at.stock.dx, at.stock.dy)) * -ground.clarity;
        const auto read = [&](const float depth) {
            const Surface_location below{at.stock.point + depth * inward, at.stock.dx, at.stock.dy};
            const Overlay flecked = fold(Steps<material_fleck_kinds>(), Overlay{}, [&](const uint index, const Overlay fleck) {
                const auto& kind = flecks[index];
                return kind.share > 0.0F ? fleck.over(kind.body, kind.cover(below), kind.opacity) : fleck;
            });
            return flecked.over(ground.mineral(below, at.element, at.strain), 1.0F).constituent();
        };
        const material_constituent face = ground.crystallized(ground.clarity > 0.0F ? mingled(read(laguerre_nodes.x), read(laguerre_nodes.y), laguerre_weights.y) : read(0.0F), at.stock);
        return with<&Overlay::rise>(at.above.over(face, 1.0F), at.above.rise + (1.0F - at.above.covered) * face.relief);
    };
    const Overlay whole = rock.above.open() ? grounded() : rock.above;
    const uint kind = uint(rock.above.hidden > 0.5F);
    return sawn.with<&Surface_state::surface, &Surface_state::constituent>(surfaced(whole.constituent(), held.surface), kind).raised(whole.rise) >> finish;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [WHITE]

PRESET material_veined material_veined_carrara = {
    .slabs = {.kerf = 0.024F}, .flow = {.folds = {{.amplitude = 0.009F, .wavelength = 0.16F, .hinge = 0.24F, .persistence = 0.16F, .roughness = 0.35F, .octaves = 2U}},
        .shear = {.spacing = 0.09F, .width = 0.03F, .spread = 0.4F, .strain = 1.7F, .scatter = 0.8F}, .attitude = {.strike = 0.7F, .lean = 0.3F}, .seed = 1U},
    .ground = {.foliation = {.laminae = {.thickness = 0.002F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 2.2708F}, .grading = {.contrast = 0.4F, .coherence = 0.3F}, .matrix = {.color = {0.85F, 0.848F, 0.835F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F,
        .ior = 1.6F}, .impurity = {.color = {0.2F, 0.21F, 0.23F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .share = 0.07F, .clouding = 0.6F,
        .cloud = 0.25F, .stretch = 2.5F, .straining = 0.7F, .clarity = 0.002F, .grain = {.size = 0.0007F, .elongation = 1.0F, .shade = 0.03F, .polish = 0.05F}, .seed = 2U},
    .flecks = {{.body = {.color = {0.2F, 0.21F, 0.23F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .share = 0.005F, .size = 0.006F,
        .least = 0.35F, .levels = 2U, .elongation = 0.55F, .shell = 1.0F, .raggedness = 0.6F, .hurst = 0.7F, .ductility = 0.7F, .grading = 0.8F, .opacity = 0.5F, .seed = 3U}},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.2F, 0.21F, 0.23F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.2F, 0.21F, 0.23F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .opacity = 0.2F, .band = 0.001F, .banding = 0.3F,
        .alteration = {0.5F, 0.525F, 0.575F}, .alteration_strength = 0.6F, .alteration_reach = 0.009F, .alteration_spread = 0.9F, .batter = 1.0F},
                .walls = {.amplitude = 0.006F, .reach = 0.06F, .hurst = 0.85F, .ductility = 0.9F}, .across = 0.09F, .along = 0.3F, .down = 0.255F, .attitude = {.strike = 0.7F, .lean = 0.3F},
                    .sheets = 3U, .ratio = 0.55F, .turn = 0.3F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.6F, .aperture = 0.0009F, .aperture_spread = 0.6F, .zone = 0.12F, .zoning = 1.4F, .seed = 5U}, .carried = 1U},
        {.fractures = {.filling = {.body = {.color = {0.3F, 0.31F, 0.34F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.2F, 0.21F, 0.23F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .opacity = 0.55F, .band = 0.001F,
            .banding = 0.3F, .alteration = {0.55F, 0.575F, 0.62F}, .alteration_strength = 0.65F, .alteration_reach = 0.0022F, .alteration_spread = 0.8F, .batter = 1.0F, .bead = 0.012F,
            .beading = 0.4F},
                .walls = {.amplitude = 0.004F, .reach = 0.04F, .hurst = 0.85F, .ductility = 0.9F}, .across = 0.022F, .along = 0.075F, .down = 0.06375F, .attitude = {.strike = 1.05F, .lean = 0.3F},
                    .sheets = 3U, .ratio = 0.55F, .turn = 0.35F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.4F, .aperture = 0.0007F, .aperture_spread = 0.8F, .zone = 0.1F, .zoning = 1.8F, .seed = 6U}, .carried = 1U},
        {.fractures = {.filling = {.body = {.color = {0.42F, 0.43F, 0.45F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.2F, 0.21F, 0.23F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .opacity = 0.5F,
            .alteration = {0.75F, 0.76F, 0.79F}, .alteration_strength = 0.5F, .alteration_reach = 0.0012F, .alteration_spread = 0.4F, .batter = 1.0F},
                .walls = {.amplitude = 0.005F, .reach = 0.08F, .hurst = 0.85F, .ductility = 0.9F}, .across = 0.09F, .along = 0.3F, .down = 0.255F, .attitude = {.strike = 0.49F, .lean = 0.3F},
                    .sheets = 2U, .ratio = 0.55F, .turn = 0.12F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.45F, .aperture = 0.0006F, .aperture_spread = 0.5F, .zone = 0.3F, .zoning = 0.4F, .seed = 7U}},
        {.fractures = {.filling = {.body = {.color = {0.8F, 0.8F, 0.78F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .roughness = 0.14F, .ior = 1.6F}, .batter = 0.5F},
                .walls = {.amplitude = 0.008F, .reach = 0.1F, .hurst = 0.8F, .ductility = 0.2F}, .across = 0.22F, .along = 0.5F, .down = 0.4F, .attitude = {.strike = 1.4F, .lean = 0.2F},
                    .divisions = 12U, .division = 0.92F, .turn = 0.9F, .spread = 0.8F, .bend = 0.3F, .scaling = 0.6F, .taper = 0.5F, .share = 0.3F, .aperture = 3.0e-4F, .aperture_spread = 0.6F,
                    .zone = 0.5F, .zoning = 1.0F, .seed = 51U}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_statuario = {
    .slabs = {.kerf = 0.024F}, .flow = {.folds = {{.amplitude = 0.03F, .wavelength = 1.1F, .hinge = 1.65F, .persistence = 1.1F, .roughness = 0.35F, .octaves = 2U}},
        .shear = {.spacing = 0.7F, .width = 0.15F, .spread = 0.4F, .strain = 1.2F, .scatter = 0.8F}, .attitude = {.strike = -1.1F, .lean = 0.3F}, .seed = 1U},
    .ground = {.foliation = {.laminae = {.thickness = 0.006F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 0.4708F}, .grading = {.contrast = 0.4F, .coherence = 0.3F}, .matrix = {.color = {0.93F, 0.935F, 0.93F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F},
        .impurity = {.color = {0.4F, 0.44F, 0.46F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .share = 0.018F, .clouding = 1.1F, .cloud = 0.8F,
        .stretch = 3.0F, .straining = 0.8F, .clarity = 0.006F, .grain = {.size = 0.0007F, .elongation = 1.0F, .shade = 0.03F, .polish = 0.05F}, .seed = 2U},
    .flecks = {{.body = {.color = {0.2F, 0.24F, 0.25F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .share = 0.001F, .size = 0.012F,
        .least = 0.4F, .levels = 2U, .elongation = 0.5F, .shell = 1.0F, .raggedness = 0.6F, .hurst = 0.7F, .ductility = 0.7F, .grading = 0.5F, .opacity = 0.7F, .seed = 3U}},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.45F, 0.5F, 0.52F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.2F, 0.24F, 0.25F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .opacity = 0.5F, .band = 0.001F, .banding = 0.4F,
        .alteration = {0.85F, 0.88F, 0.9F}, .alteration_strength = 0.6F, .alteration_reach = 0.004F, .alteration_spread = 0.5F, .batter = 1.0F, .bead = 0.04F, .beading = 0.4F},
                .walls = {.amplitude = 0.012F, .reach = 0.3F, .hurst = 0.85F, .ductility = 0.9F}, .across = 0.16F, .along = 0.6F, .down = 0.51F, .attitude = {.strike = -1.1F, .lean = 0.3F},
                    .sheets = 2U, .ratio = 0.55F, .turn = 0.07F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.4F, .aperture = 0.0045F, .aperture_spread = 0.6F, .zone = 0.7F, .zoning = 0.9F, .seed = 8U}, .carried = 1U},
        {.fractures = {.filling = {.body = {.color = {0.42F, 0.48F, 0.5F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.16F, 0.2F, 0.21F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .opacity = 0.6F, .band = 0.001F,
            .banding = 0.4F, .batter = 1.0F, .bead = 0.03F, .beading = 0.5F},
                .walls = {.amplitude = 0.015F, .reach = 0.15F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.5F, .along = 0.9F, .down = 0.765F, .attitude = {.strike = -0.7F, .lean = 0.3F},
                    .divisions = 6U, .division = 0.9F, .turn = 0.3F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.28F, .aperture = 0.004F, .aperture_spread = 0.7F,
                    .zone = 0.6F, .zoning = 1.6F, .bias = 0.7F, .seed = 18U}, .carried = 1U},
        {.fractures = {.filling = {.body = {.color = {0.27F, 0.33F, 0.35F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.42F, 0.49F, 0.5F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.03F, 0.045F, 0.05F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.95F, .core_share = 0.6F, .band = 0.01F, .banding = 0.7F, .margin_width = 0.005F,
            .margin_spread = 0.6F, .alteration = {0.8F, 0.84F, 0.86F}, .alteration_strength = 0.6F, .alteration_reach = 0.02F, .alteration_spread = 0.4F, .batter = 0.1F, .feathering = 0.3F,
            .asymmetry = 1.0F, .fade = 0.022F, .bead = 0.12F, .beading = 0.5F},
                .walls = {.amplitude = 0.07F, .reach = 0.6F, .hurst = 0.85F, .ductility = 0.9F}, .across = 2.1F, .along = 4.5F, .down = 3.825F, .attitude = {.strike = 0.85F, .lean = 0.3F},
                    .divisions = 2U, .division = 0.6F, .turn = 0.3F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.6F, .aperture = 0.15F, .aperture_spread = 0.4F,
                    .zone = 1.5F, .zoning = 0.2F, .bias = 0.95F, .rounding = 0.1F, .seed = 9U}, .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}},
        {.fractures = {.filling = {.body = {.color = {0.8F, 0.8F, 0.78F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .roughness = 0.14F, .ior = 1.6F}, .batter = 0.5F},
                .walls = {.amplitude = 0.008F, .reach = 0.1F, .hurst = 0.8F, .ductility = 0.2F}, .across = 0.22F, .along = 0.5F, .down = 0.4F, .attitude = {.strike = 1.4F, .lean = 0.2F},
                    .divisions = 12U, .division = 0.92F, .turn = 0.9F, .spread = 0.8F, .bend = 0.3F, .scaling = 0.6F, .taper = 0.5F, .share = 0.3F, .aperture = 3.0e-4F, .aperture_spread = 0.6F,
                    .zone = 0.5F, .zoning = 1.0F, .seed = 53U}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_calacatta_gold = {
    .slabs = {.kerf = 0.024F}, .flow = {.folds = {{.amplitude = 0.05F, .wavelength = 1.1F, .hinge = 1.65F, .persistence = 1.1F, .roughness = 0.35F, .octaves = 2U}},
        .shear = {.spacing = 0.8F, .width = 0.24F, .spread = 0.4F, .strain = 1.8F, .scatter = 0.8F}, .attitude = {.strike = 0.52F, .lean = 0.3F}, .seed = 1U},
    .ground = {.foliation = {.laminae = {.thickness = 0.004F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 2.0908F}, .grading = {.contrast = 0.7F, .coherence = 0.3F}, .matrix = {.color = {0.86F, 0.855F, 0.81F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F},
        .impurity = {.color = {0.62F, 0.5F, 0.31F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .share = 0.13F, .clouding = 1.0F, .cloud = 0.5F,
        .stretch = 3.0F, .variety = 0.9F, .straining = 0.8F, .clarity = 0.006F, .grain = {.size = 0.0007F, .elongation = 1.0F, .shade = 0.03F, .polish = 0.05F}, .seed = 2U},
    .flecks = {{.body = {.color = {0.2F, 0.14F, 0.08F}, .roughness = 0.03F, .ior = 1.57F}, .share = 0.002F, .size = 0.008F, .least = 0.3F, .levels = 2U, .elongation = 0.35F, .shell = 1.0F,
        .raggedness = 0.7F, .hurst = 0.7F, .ductility = 0.7F, .grading = 0.4F, .opacity = 0.6F, .seed = 3U}},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.55F, 0.45F, 0.3F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .core = {.color = {0.76F, 0.66F, 0.47F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.09F, 0.065F, 0.045F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.92F, .core_share = 0.55F, .band = 0.003F, .banding = 0.35F, .margin_width = 0.002F,
        .margin_spread = 0.8F, .alteration = {0.9F, 0.85F, 0.76F}, .alteration_strength = 0.5F, .alteration_reach = 0.015F, .alteration_spread = 0.5F, .batter = 0.2F, .feathering = 0.4F,
        .asymmetry = 0.85F, .fade = 0.012F, .bead = 0.03F, .beading = 0.8F},
                .walls = {.amplitude = 0.035F, .reach = 0.4F, .hurst = 0.85F, .ductility = 0.9F}, .across = 0.5F, .along = 2.2F, .down = 1.87F, .attitude = {.strike = 0.52F, .lean = 0.25F},
                    .divisions = 4U, .division = 0.92F, .turn = 0.2F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.95F, .aperture = 0.12F, .aperture_spread = 0.6F,
                    .zone = 0.7F, .zoning = 0.5F, .bias = 0.9F, .healing = 0.5F, .rounding = 0.2F, .seed = 5U}, .carried = 1U,
                    .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}},
        {.fractures = {.filling = {.body = {.color = {0.46F, 0.47F, 0.42F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.62F, 0.62F, 0.57F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.07F, 0.06F, 0.05F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.75F, .core_share = 0.4F, .band = 0.002F, .banding = 0.5F, .margin_width = 0.0011F,
            .margin_spread = 0.7F, .batter = 0.4F, .feathering = 0.6F, .asymmetry = 0.8F, .fade = 0.008F, .bead = 0.02F, .beading = 0.8F},
                .walls = {.amplitude = 0.025F, .reach = 0.25F, .hurst = 0.85F, .ductility = 0.9F}, .across = 0.55F, .along = 1.8F, .down = 1.53F, .attitude = {.strike = 0.55F, .lean = 0.3F},
                    .divisions = 5U, .division = 0.92F, .turn = 0.3F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.6F, .aperture = 0.04F, .aperture_spread = 0.8F,
                    .zone = 0.5F, .zoning = 0.8F, .bias = 0.8F, .healing = 0.3F, .rounding = 0.12F, .seed = 15U}, .carried = 1U},
        {.fractures = {.filling = {.body = {.color = {0.8F, 0.8F, 0.78F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .roughness = 0.14F, .ior = 1.6F}, .batter = 0.5F},
                .walls = {.amplitude = 0.008F, .reach = 0.1F, .hurst = 0.8F, .ductility = 0.2F}, .across = 0.22F, .along = 0.5F, .down = 0.4F, .attitude = {.strike = 1.4F, .lean = 0.2F},
                    .divisions = 12U, .division = 0.92F, .turn = 0.9F, .spread = 0.8F, .bend = 0.3F, .scaling = 0.6F, .taper = 0.5F, .share = 0.3F, .aperture = 3.0e-4F, .aperture_spread = 0.6F,
                    .zone = 0.5F, .zoning = 1.0F, .seed = 55U}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_calacatta_viola = {
    .slabs = {.kerf = 0.024F}, .flow = {.folds = {{.amplitude = 0.05F, .wavelength = 1.0F, .hinge = 1.5F, .persistence = 1.0F, .roughness = 0.35F, .octaves = 2U}},
        .shear = {.spacing = 1.3F, .width = 0.3F, .spread = 0.4F, .strain = 1.0F, .scatter = 0.8F}, .attitude = {.strike = -1.05F, .lean = 0.3F}, .seed = 1U},
    .ground = {.foliation = {.laminae = {.thickness = 0.006F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 0.5208F}, .grading = {.contrast = 0.4F, .coherence = 0.3F}, .matrix = {.color = {0.84F, 0.835F, 0.83F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F},
        .impurity = {.color = {0.6F, 0.45F, 0.47F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .share = 0.025F, .clouding = 0.8F, .cloud = 0.6F,
        .stretch = 1.6F, .variety = 0.5F, .straining = 0.6F, .clarity = 0.004F, .grain = {.size = 0.0007F, .elongation = 1.0F, .shade = 0.03F, .polish = 0.05F}, .seed = 2U},
    .flecks = {{.body = {.color = {0.35F, 0.34F, 0.36F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .share = 0.003F, .size = 0.014F,
        .least = 0.3F, .levels = 2U, .elongation = 0.25F, .shell = 1.0F, .raggedness = 0.6F, .hurst = 0.7F, .ductility = 0.7F, .grading = 0.5F, .opacity = 0.5F, .seed = 3U}},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.42F, 0.13F, 0.17F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .core = {.color = {0.78F, 0.58F, 0.6F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.13F, 0.02F, 0.035F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.85F, .core_share = 0.5F, .band = 0.002F, .banding = 0.8F, .margin_width = 0.0022F,
        .margin_spread = 0.9F, .alteration = {0.85F, 0.55F, 0.58F}, .alteration_strength = 0.6F, .alteration_reach = 0.01F, .alteration_spread = 0.8F, .batter = 0.5F, .feathering = 0.8F,
        .bead = 0.01F, .beading = 0.7F},
                .walls = {.amplitude = 0.02F, .reach = 0.15F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.5F, .along = 0.9F, .down = 0.765F, .attitude = {.strike = -1.0F, .lean = 0.3F},
                    .divisions = 8U, .division = 0.94F, .turn = 0.6F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.3F, .aperture = 0.012F, .aperture_spread = 0.8F,
                    .zone = 0.8F, .zoning = 2.6F, .rounding = 0.1F, .seed = 12U}, .carried = 1U},
        {.fractures = {.filling = {.body = {.color = {0.4F, 0.385F, 0.4F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.6F, 0.59F, 0.6F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.035F, 0.02F, 0.025F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.95F, .core_share = 0.45F, .band = 0.0025F, .banding = 0.5F, .margin_width = 0.0035F,
            .margin_spread = 0.8F, .alteration = {0.82F, 0.72F, 0.75F}, .alteration_strength = 0.5F, .alteration_reach = 0.012F, .alteration_spread = 0.5F, .batter = 0.1F, .feathering = 0.4F,
            .asymmetry = 0.7F, .fade = 0.008F, .bead = 0.015F, .beading = 0.9F},
                .walls = {.amplitude = 0.04F, .reach = 0.3F, .hurst = 0.85F, .ductility = 0.9F}, .across = 0.75F, .along = 1.5F, .down = 1.275F, .attitude = {.strike = -1.05F, .lean = 0.25F},
                    .divisions = 4U, .division = 0.9F, .turn = 0.4F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.8F, .aperture = 0.05F, .aperture_spread = 0.8F,
                    .zone = 0.6F, .zoning = 0.4F, .bias = 0.75F, .healing = 0.3F, .rounding = 0.15F, .seed = 5U}, .carried = 1U,
                    .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_arabescato = {
    .slabs = {.kerf = 0.024F}, .flow = {.folds = {{.amplitude = 0.03F, .wavelength = 0.9F, .hinge = 1.35F, .persistence = 0.9F, .roughness = 0.35F, .octaves = 2U}},
        .shear = {.spacing = 0.9F, .width = 0.3F, .spread = 0.4F, .strain = 0.8F, .scatter = 0.8F}, .attitude = {.strike = 1.05F, .lean = 0.3F}, .seed = 1U},
    .ground = {.foliation = {.laminae = {.thickness = 0.006F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 2.6208F}, .grading = {.contrast = 0.3F, .coherence = 0.3F}, .matrix = {.color = {0.87F, 0.86F, 0.81F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F},
        .impurity = {.color = {0.55F, 0.5F, 0.4F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .share = 0.02F, .clouding = 0.6F, .cloud = 0.4F,
        .stretch = 2.0F, .variety = 0.5F, .straining = 0.4F, .clarity = 0.004F, .grain = {.size = 0.0007F, .elongation = 1.0F, .shade = 0.03F, .polish = 0.05F}, .seed = 2U},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.09F, 0.1F, 0.105F}, .roughness = 0.03F, .ior = 1.57F}, .margin = {.color = {0.06F, 0.065F, 0.07F}, .roughness = 0.03F, .ior = 1.57F},
        .opacity = 0.92F, .band = 0.002F, .banding = 0.5F, .batter = 0.4F, .feathering = 0.4F},
                .walls = {.amplitude = 0.009F, .reach = 0.05F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.045F, .along = 0.11F, .down = 0.0935F, .attitude = {.strike = 1.05F, .lean = 0.25F},
                    .divisions = 4U, .division = 0.88F, .turn = 0.6F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.45F, .aperture = 0.0055F, .aperture_spread = 0.9F,
                    .zone = 0.28F, .zoning = 3.0F, .bias = 0.5F, .healing = 0.4F, .rounding = 0.14F, .seed = 6U}, .carried = 1U},
        {.fractures = {.filling = {.body = {.color = {0.36F, 0.36F, 0.3F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.6F, 0.58F, 0.5F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.06F, 0.065F, 0.07F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.9F, .core_share = 0.4F, .band = 0.003F, .banding = 0.8F, .margin_width = 0.003F,
            .margin_spread = 0.6F, .batter = 0.3F, .feathering = 0.6F, .bead = 0.03F, .beading = 0.4F},
                .walls = {.amplitude = 0.025F, .reach = 0.18F, .hurst = 0.85F, .ductility = 0.9F}, .across = 0.42F, .along = 0.9F, .down = 0.765F, .attitude = {.strike = 1.05F, .lean = 0.25F},
                    .divisions = 3U, .division = 0.85F, .turn = 0.35F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.95F, .aperture = 0.018F, .aperture_spread = 0.7F,
                    .zone = 0.5F, .zoning = 0.6F, .bias = 0.6F, .healing = 0.6F, .rounding = 0.2F, .rotation = 0.05F, .seed = 5U}, .carried = 1U,
                    .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_bardiglio = {
    .slabs = {.kerf = 0.024F}, .flow = {.folds = {{.amplitude = 0.06F, .wavelength = 0.8F, .hinge = 1.2F, .persistence = 0.8F, .roughness = 0.35F, .octaves = 2U}},
        .shear = {.spacing = 0.5F, .width = 0.16F, .spread = 0.4F, .strain = 2.4F, .scatter = 0.8F}, .attitude = {.strike = 0.2F, .lean = 0.3F}, .seed = 1U},
    .ground = {.foliation = {.laminae = {.thickness = 0.008F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 1.7708F}, .grading = {.contrast = 1.1F, .coherence = 0.3F}, .matrix = {.color = {0.27F, 0.275F, 0.295F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F,
        .roughness = 0.03F, .ior = 1.6F}, .impurity = {.color = {0.04F, 0.041F, 0.045F}, .roughness = 0.03F, .ior = 1.57F}, .share = 0.55F, .clouding = 1.1F, .cloud = 0.6F, .stretch = 4.0F,
        .variety = 0.5F, .straining = 1.0F, .grain = {.size = 0.0007F, .elongation = 1.0F, .shade = 0.03F, .polish = 0.05F}, .seed = 2U},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.42F, 0.43F, 0.46F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .core = {.color = {0.55F, 0.56F, 0.59F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.05F, 0.05F, 0.055F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.8F, .core_share = 0.5F, .band = 0.004F, .banding = 0.9F, .margin_width = 0.002F,
        .margin_spread = 0.8F, .batter = 0.3F, .feathering = 0.8F, .asymmetry = 0.8F, .fade = 0.03F, .bead = 0.05F, .beading = 0.4F},
                .walls = {.amplitude = 0.05F, .reach = 0.4F, .hurst = 0.85F, .ductility = 0.9F}, .across = 0.5F, .along = 1.6F, .down = 1.36F, .attitude = {.strike = 0.15F, .lean = 0.3F},
                    .divisions = 3U, .division = 0.85F, .turn = 0.3F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.5F, .aperture = 0.075F, .aperture_spread = 0.8F,
                    .zone = 0.8F, .zoning = 0.5F, .bias = 0.9F, .rounding = 0.12F, .seed = 6U}, .carried = 1U, .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}},
        {.fractures = {.filling = {.body = {.color = {0.035F, 0.036F, 0.04F}, .roughness = 0.03F, .ior = 1.57F}, .core = {.color = {0.07F, 0.071F, 0.077F}, .roughness = 0.03F, .ior = 1.57F},
            .margin = {.color = {0.02F, 0.02F, 0.023F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.9F, .core_share = 0.4F, .band = 0.003F, .banding = 0.8F, .margin_width = 0.001F,
            .margin_spread = 0.7F, .batter = 0.4F, .feathering = 1.0F, .asymmetry = 0.8F, .fade = 0.02F, .bead = 0.04F, .beading = 0.6F},
                .walls = {.amplitude = 0.05F, .reach = 0.35F, .hurst = 0.85F, .ductility = 0.9F}, .across = 0.35F, .along = 1.7F, .down = 1.445F, .attitude = {.strike = 0.25F, .lean = 0.3F},
                    .divisions = 4U, .division = 0.9F, .turn = 0.25F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.6F, .aperture = 0.035F, .aperture_spread = 0.8F,
                    .zone = 0.6F, .zoning = 0.6F, .bias = 0.9F, .rounding = 0.06F, .seed = 5U}, .carried = 1U},
        {.fractures = {.filling = {.body = {.color = {0.5F, 0.51F, 0.53F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.3F, 0.3F, 0.32F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .opacity = 0.75F, .batter = 0.6F, .bead = 0.012F,
            .beading = 0.6F},
                .walls = {.amplitude = 0.012F, .reach = 0.1F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.12F, .along = 0.3F, .down = 0.255F, .attitude = {.strike = -0.6F, .lean = 0.2F},
                    .sheets = 3U, .ratio = 0.55F, .turn = 0.5F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.6F, .aperture = 0.0018F, .aperture_spread = 0.9F, .zone = 0.35F, .zoning = 1.4F, .seed = 15U}},
        {.fractures = {.filling = {.body = {.color = {0.55F, 0.56F, 0.58F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.3F, 0.3F, 0.32F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .opacity = 0.75F, .batter = 0.6F, .bead = 0.012F,
            .beading = 0.6F},
                .walls = {.amplitude = 0.012F, .reach = 0.1F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.09F, .along = 0.25F, .down = 0.2125F, .attitude = {.strike = 1.4F, .lean = 0.2F},
                    .sheets = 3U, .ratio = 0.55F, .turn = 0.5F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.55F, .aperture = 0.0016F, .aperture_spread = 0.9F, .zone = 0.35F, .zoning = 1.4F, .seed = 25U}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_skyros = {
    .slabs = {.kerf = 0.024F},
    .ground = {.foliation = {.laminae = {.thickness = 0.006F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 1.6708F}, .grading = {.contrast = 0.6F, .coherence = 0.3F}, .matrix = {.color = {0.86F, 0.82F, 0.78F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F},
        .impurity = {.color = {0.78F, 0.48F, 0.22F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .share = 0.5F, .clouding = 1.4F, .cloud = 0.12F,
        .stretch = 1.3F, .variety = 0.9F, .clarity = 0.004F, .grain = {.size = 0.0007F, .elongation = 1.0F, .shade = 0.03F, .polish = 0.05F}, .seed = 2U},
    .flecks = {{.body = {.color = {0.05F, 0.04F, 0.06F}, .roughness = 0.03F, .ior = 1.57F}, .share = 0.004F, .size = 0.004F, .least = 0.3F, .levels = 2U, .elongation = 0.5F, .shell = 1.0F,
        .raggedness = 0.7F, .hurst = 0.7F, .ductility = 0.7F, .grading = 0.3F, .opacity = 0.7F, .seed = 3U}},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.88F, 0.85F, 0.82F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.7F, 0.6F, 0.52F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .opacity = 0.7F, .batter = 1.0F, .feathering = 0.6F,
        .asymmetry = 1.0F, .fade = 0.012F},
                .walls = {.amplitude = 0.012F, .reach = 0.1F, .hurst = 0.85F, .ductility = 0.9F}, .across = 0.12F, .along = 0.2F, .down = 0.17F, .attitude = {.strike = 1.1F, .lean = 0.3F},
                    .divisions = 4U, .division = 0.9F, .turn = 0.8F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.6F, .aperture = 0.0022F, .aperture_spread = 0.8F,
                    .zone = 0.3F, .zoning = 0.6F, .rounding = 0.05F, .seed = 11U}},
        {.fractures = {.filling = {.body = {.color = {0.13F, 0.1F, 0.14F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.045F, 0.035F, 0.055F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.85F, .margin_width = 0.0006F, .margin_spread = 1.0F, .alteration = {0.52F, 0.42F, 0.52F},
            .alteration_strength = 0.65F, .alteration_reach = 0.006F, .alteration_spread = 1.0F, .batter = 0.9F, .feathering = 0.8F, .bead = 0.015F, .beading = 0.8F},
                .walls = {.amplitude = 0.014F, .reach = 0.08F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.1F, .along = 0.34F, .down = 0.289F, .attitude = {.strike = 0.12F, .lean = 0.25F},
                    .divisions = 6U, .division = 0.92F, .turn = 0.55F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.5F, .aperture = 0.0028F, .aperture_spread = 0.9F,
                    .zone = 0.3F, .zoning = 1.4F, .bias = 0.6F, .rounding = 0.05F, .seed = 5U}},
        {.fractures = {.filling = {.body = {.color = {0.35F, 0.2F, 0.28F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.1F, 0.06F, 0.1F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.7F, .batter = 0.9F, .bead = 0.01F, .beading = 0.9F},
                .walls = {.amplitude = 0.01F, .reach = 0.1F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.14F, .along = 0.45F, .down = 0.3825F, .attitude = {.strike = -0.55F, .lean = 0.25F},
                    .sheets = 2U, .ratio = 0.55F, .turn = 0.25F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.45F, .aperture = 0.0014F, .aperture_spread = 0.7F, .zone = 0.3F, .zoning = 0.8F, .seed = 21U}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_greco_scritto = {
    .slabs = {.kerf = 0.024F}, .flow = {.folds = {{.amplitude = 0.03F, .wavelength = 0.2F, .hinge = 0.3F, .persistence = 0.14F, .roughness = 0.45F, .octaves = 2U}},
        .shear = {.spacing = 0.12F, .width = 0.04F, .spread = 0.5F, .strain = 1.2F, .scatter = 0.9F}, .attitude = {.strike = 1.5F, .lean = 0.3F}, .seed = 1U},
    .ground = {.foliation = {.laminae = {.thickness = 0.01F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 3.0708F}, .grading = {.contrast = 0.6F, .coherence = 0.3F}, .matrix = {.color = {0.52F, 0.52F, 0.44F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F},
        .impurity = {.color = {0.14F, 0.145F, 0.125F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .share = 0.22F, .clouding = 0.9F,
        .cloud = 0.12F, .stretch = 2.0F, .variety = 0.5F, .straining = 0.4F, .clarity = 0.003F, .grain = {.size = 0.0007F, .elongation = 1.0F, .shade = 0.03F, .polish = 0.05F}, .seed = 2U},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.06F, 0.063F, 0.055F}, .roughness = 0.03F, .ior = 1.57F}, .margin = {.color = {0.04F, 0.042F, 0.037F}, .roughness = 0.03F, .ior = 1.57F},
        .opacity = 0.92F, .band = 0.002F, .banding = 0.5F, .alteration = {0.62F, 0.63F, 0.6F}, .alteration_strength = 0.5F, .alteration_reach = 0.003F, .alteration_spread = 0.5F, .batter = 0.5F,
        .feathering = 0.4F, .bead = 0.05F, .beading = 0.7F},
                .walls = {.amplitude = 0.006F, .reach = 0.06F, .hurst = 0.85F, .ductility = 0.9F}, .across = 0.03F, .along = 0.24F, .down = 0.204F, .attitude = {.strike = 1.5F, .lean = 0.25F},
                    .divisions = 3U, .division = 0.85F, .turn = 0.18F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.6F, .aperture = 0.0085F, .aperture_spread = 0.6F,
                    .zone = 0.25F, .zoning = 0.7F, .bias = 0.95F, .rounding = 0.04F, .seed = 5U}, .carried = 1U}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_nuvolato = {
    .slabs = {.kerf = 0.024F},
    .ground = {.foliation = {.laminae = {.thickness = 0.006F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 1.7208F}, .grading = {.contrast = 0.5F, .coherence = 0.3F}, .matrix = {.color = {0.52F, 0.525F, 0.6F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F,
        .roughness = 0.03F, .ior = 1.6F}, .impurity = {.color = {0.22F, 0.22F, 0.255F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .share = 0.22F, .clouding = 1.0F, .cloud = 0.18F, .stretch = 1.6F, .clarity = 0.002F, .grain = {.size = 0.0007F, .elongation = 1.0F, .shade = 0.03F, .polish = 0.05F}, .seed = 2U},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.23F, 0.23F, 0.265F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.16F, 0.16F, 0.185F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .opacity = 0.75F, .band = 0.002F, .banding = 0.5F,
        .alteration = {0.72F, 0.72F, 0.75F}, .alteration_strength = 0.6F, .alteration_reach = 0.006F, .alteration_spread = 0.9F, .batter = 0.8F, .feathering = 1.2F, .bead = 0.03F, .beading = 0.8F},
                .walls = {.amplitude = 0.025F, .reach = 0.1F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.28F, .along = 0.6F, .down = 0.51F, .attitude = {.strike = 0.12F, .lean = 0.25F},
                    .divisions = 5U, .division = 0.92F, .turn = 0.8F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.45F, .aperture = 0.007F, .aperture_spread = 1.1F,
                    .zone = 0.4F, .zoning = 1.2F, .rounding = 0.06F, .seed = 5U}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_dolomite = {
    .slabs = {.kerf = 0.024F},
    .ground = {.foliation = {.laminae = {.thickness = 0.006F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 1.8708F}, .grading = {.contrast = 0.4F, .coherence = 0.3F}, .matrix = {.color = {0.93F, 0.925F, 0.91F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F},
        .impurity = {.color = {0.6F, 0.52F, 0.45F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .share = 0.012F, .clouding = 1.2F, .cloud = 0.3F,
        .stretch = 1.5F, .clarity = 0.006F, .grain = {.size = 0.0007F, .elongation = 1.0F, .shade = 0.03F, .polish = 0.05F}, .seed = 2U},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.55F, 0.54F, 0.52F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.4F, 0.38F, 0.36F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .opacity = 0.35F, .batter = 1.0F, .bead = 0.012F,
        .beading = 1.0F},
                .walls = {.amplitude = 0.012F, .reach = 0.05F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.1F, .along = 0.2F, .down = 0.17F, .attitude = {.strike = 0.3F, .lean = 0.25F},
                    .divisions = 4U, .division = 0.9F, .turn = 0.9F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.4F, .aperture = 0.0012F, .aperture_spread = 0.8F,
                    .zone = 0.25F, .zoning = 1.2F, .seed = 7U}},
        {.fractures = {.filling = {.body = {.color = {0.36F, 0.26F, 0.18F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.25F, 0.16F, 0.1F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .opacity = 0.6F,
            .alteration = {0.9F, 0.84F, 0.78F}, .alteration_strength = 0.5F, .alteration_reach = 0.004F, .alteration_spread = 0.9F, .batter = 1.0F, .feathering = 0.6F, .bead = 0.01F, .beading = 1.0F},
                .walls = {.amplitude = 0.02F, .reach = 0.08F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.3F, .along = 0.5F, .down = 0.425F, .attitude = {.strike = 0.25F, .lean = 0.25F},
                    .divisions = 5U, .division = 0.92F, .turn = 0.8F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.28F, .aperture = 0.0018F, .aperture_spread = 1.0F,
                    .zone = 0.35F, .zoning = 1.4F, .seed = 5U}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_thassos = {
    .slabs = {.kerf = 0.024F},
    .ground = {.matrix = {.color = {0.92F, 0.925F, 0.925F}, .free_path = {0.0012F, 0.0011F, 0.001F}, .scattering = 1.0F, .ior = 1.6F},
        .impurity = {.color = {0.6F, 0.63F, 0.65F}, .free_path = {3.0e-4F, 3.0e-4F, 3.0e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .share = 0.015F, .clouding = 0.8F, .cloud = 0.3F, .stretch = 1.5F, .clarity = 0.008F, .grain = {.size = 0.0028F, .elongation = 1.0F, .shade = 0.09F, .polish = 0.08F}, .seed = 2U},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_volakas = {
    .slabs = {.kerf = 0.024F},
    .flow = {.folds = {{.amplitude = 0.04F, .wavelength = 0.9F, .hinge = 1.35F, .persistence = 0.9F, .roughness = 0.35F, .octaves = 2U}}, .shear = {.spacing = 0.7F, .width = 0.2F, .spread = 0.4F, .strain = 1.8F, .scatter = 0.8F}, .attitude = {.strike = 0.75F, .lean = 0.3F}, .seed = 1U},
    .ground = {.foliation = {.laminae = {.thickness = 0.006F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F, .azimuth = 2.3208F},
        .grading = {.contrast = 0.7F, .coherence = 0.3F},
        .matrix = {.color = {0.84F, 0.835F, 0.815F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F},
        .impurity = {.color = {0.5F, 0.46F, 0.43F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .share = 0.09F, .clouding = 1.2F, .cloud = 0.7F, .stretch = 3.0F, .straining = 0.8F, .clarity = 0.004F, .grain = {.size = 0.0009F, .elongation = 1.0F, .shade = 0.04F, .polish = 0.05F}, .seed = 4U},
    .veins = {{.fractures = {
                   .filling = {.body = {.color = {0.52F, 0.46F, 0.44F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
                       .margin = {.color = {0.3F, 0.25F, 0.24F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
                       .alteration = {0.78F, 0.73F, 0.7F}, .alteration_strength = 0.6F, .opacity = 0.55F, .band = 0.002F, .banding = 0.5F, .margin_width = 0.0004F, .margin_spread = 1.3F, .alteration_reach = 0.012F, .alteration_spread = 0.95F, .batter = 0.9F, .feathering = 0.9F},
                   .walls = {.amplitude = 0.03F, .reach = 0.3F, .hurst = 0.85F, .ductility = 0.9F}, .across = 0.4F, .along = 1.8F, .down = 1.5F, .attitude = {.strike = 0.75F, .lean = 0.3F}, .turn = 0.3F, .spread = 0.8F, .bend = 0.35F, .share = 0.45F, .aperture = 0.011F, .aperture_spread = 0.9F,
                   .scaling = 0.8F, .bias = 0.75F, .zone = 0.6F, .zoning = 0.8F, .divisions = 10U, .division = 0.94F, .rounding = 0.05F, .taper = 0.5F, .seed = 9U}, .carried = 1U}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_onice = {
    .slabs = {.kerf = 0.024F}, .flow = {.folds = {{.amplitude = 0.05F, .wavelength = 0.9F, .hinge = 1.35F, .persistence = 0.9F, .roughness = 0.35F, .octaves = 2U}},
        .shear = {.spacing = 0.9F, .width = 0.3F, .spread = 0.4F, .strain = 0.8F, .scatter = 0.8F}, .attitude = {.strike = -0.95F, .lean = 0.3F}, .seed = 1U},
    .ground = {.foliation = {.laminae = {.thickness = 0.02F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 0.6208F}, .grading = {.contrast = 0.5F, .coherence = 0.3F}, .matrix = {.color = {0.66F, 0.57F, 0.47F}, .free_path = {0.0024F, 0.0018F, 0.0011F}, .scattering = 1.0F,
        .roughness = 0.02F, .ior = 1.6F}, .impurity = {.color = {0.55F, 0.35F, 0.15F}, .free_path = {0.001F, 6.0e-4F, 3.0e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .share = 0.2F,
        .clouding = 1.1F, .cloud = 0.6F, .stretch = 1.6F, .variety = 0.5F, .straining = 0.5F, .clarity = 0.01F, .grain = {.size = 0.0006F, .elongation = 1.0F, .shade = 0.02F, .polish = 0.03F},
        .seed = 2U},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.42F, 0.23F, 0.07F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .core = {.color = {0.6F, 0.42F, 0.2F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.2F, 0.1F, 0.03F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.7F, .core_share = 0.35F, .band = 0.002F, .banding = 0.8F, .batter = 1.0F, .feathering = 1.4F,
        .asymmetry = 0.9F, .fade = 0.03F, .bead = 0.008F, .beading = 0.8F},
                .walls = {.amplitude = 0.025F, .reach = 0.2F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.45F, .along = 1.1F, .down = 0.935F, .attitude = {.strike = -0.9F, .lean = 0.3F},
                    .divisions = 3U, .division = 0.85F, .turn = 0.4F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.5F, .aperture = 0.012F, .aperture_spread = 0.9F,
                    .zone = 0.7F, .zoning = 0.8F, .bias = 0.6F, .seed = 11U}, .carried = 1U},
        {.fractures = {.filling = {.body = {.color = {0.4F, 0.22F, 0.065F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.62F, 0.44F, 0.2F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.16F, 0.08F, 0.025F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.95F, .core_share = 0.4F, .band = 0.002F, .banding = 0.9F, .margin_width = 0.002F,
            .margin_spread = 0.7F, .alteration = {0.85F, 0.7F, 0.5F}, .alteration_strength = 0.6F, .alteration_reach = 0.03F, .alteration_spread = 0.6F, .batter = 0.5F, .feathering = 1.4F,
            .asymmetry = 0.8F, .fade = 0.06F, .bead = 0.006F, .beading = 0.9F},
                .walls = {.amplitude = 0.035F, .reach = 0.25F, .hurst = 0.8F, .ductility = 0.3F}, .across = 1.0F, .along = 2.6F, .down = 2.21F, .attitude = {.strike = -0.95F, .lean = 0.25F},
                    .divisions = 2U, .division = 0.6F, .turn = 0.3F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.75F, .aperture = 0.05F, .aperture_spread = 0.6F,
                    .zone = 0.9F, .zoning = 0.4F, .bias = 0.7F, .rounding = 0.06F, .seed = 5U}, .carried = 1U, .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.14F, .polish = 0.1F}},
        {.fractures = {.filling = {.body = {.color = {0.24F, 0.2F, 0.16F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.8F, 0.78F, 0.74F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F},
            .margin = {.color = {0.1F, 0.08F, 0.06F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 1.0F, .core_share = 0.6F, .band = 0.006F, .banding = 1.3F, .margin_width = 0.002F,
            .margin_spread = 0.6F, .alteration = {0.95F, 0.95F, 0.95F}, .alteration_strength = 0.5F, .alteration_reach = 0.02F, .alteration_spread = 0.5F, .batter = 0.1F, .feathering = 0.3F,
            .bead = 0.1F, .beading = 0.4F},
                .walls = {.amplitude = 0.05F, .reach = 0.35F, .hurst = 0.85F, .ductility = 0.9F}, .across = 1.7F, .along = 3.0F, .down = 2.55F, .attitude = {.strike = -0.75F, .lean = 0.25F},
                    .sheets = 1U, .ratio = 0.55F, .turn = 0.2F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.8F, .aperture = 0.055F, .aperture_spread = 0.4F, .zone = 1.0F, .zoning = 0.2F, .seed = 25U}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

// --- [BLACK]

PRESET material_veined material_veined_nero_marquina = {
    .slabs = {.kerf = 0.024F},
    .ground = {.foliation = {.laminae = {.thickness = 0.01F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 1.7708F}, .grading = {.contrast = 0.2F, .coherence = 0.3F}, .matrix = {.color = {0.016F, 0.016F, 0.017F}, .roughness = 0.03F, .ior = 1.57F},
        .impurity = {.color = {0.09F, 0.09F, 0.092F}, .roughness = 0.03F, .ior = 1.57F}, .share = 0.24F, .clouding = 1.2F, .cloud = 0.08F, .stretch = 1.3F,
        .grain = {.size = 0.0012F, .elongation = 1.0F, .shade = 0.15F, .polish = 0.05F}, .seed = 2U},
    .flecks = {{.body = {.color = {0.32F, 0.315F, 0.3F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .share = 0.045F, .size = 0.06F,
        .least = 0.15F, .levels = 3U, .elongation = 0.4F, .shell = 0.3F, .raggedness = 0.8F, .hurst = 0.7F, .ductility = 0.7F, .grading = 0.1F, .opacity = 0.65F, .seed = 4U},
        {.body = {.color = {0.045F, 0.045F, 0.046F}, .roughness = 0.03F, .ior = 1.57F}, .share = 0.35F, .size = 0.03F, .least = 0.3F, .levels = 3U, .elongation = 0.5F, .shell = 0.7F,
            .raggedness = 0.5F, .hurst = 0.7F, .ductility = 0.7F, .grading = 0.35F, .opacity = 0.75F, .seed = 3U}},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.3F, 0.3F, 0.305F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.06F, 0.06F, 0.06F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.85F, .batter = 0.6F, .bead = 0.02F, .beading = 0.6F},
                .walls = {.amplitude = 0.014F, .reach = 0.12F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.055F, .along = 0.3F, .down = 0.255F, .attitude = {.strike = -1.48F, .lean = 0.2F},
                    .sheets = 3U, .ratio = 0.55F, .turn = 0.45F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.5F, .aperture = 0.0013F, .aperture_spread = 0.8F, .zone = 0.4F, .zoning = 0.4F, .seed = 5U}},
        {.fractures = {.filling = {.body = {.color = {0.4F, 0.4F, 0.405F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.06F, 0.06F, 0.06F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.9F, .batter = 0.6F, .bead = 0.02F, .beading = 0.6F},
                .walls = {.amplitude = 0.016F, .reach = 0.15F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.09F, .along = 0.45F, .down = 0.3825F, .attitude = {.strike = -0.3F, .lean = 0.2F},
                    .sheets = 3U, .ratio = 0.55F, .turn = 0.5F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.45F, .aperture = 0.002F, .aperture_spread = 0.9F, .zone = 0.4F, .zoning = 0.4F, .slip = 1.0F, .seed = 25U}},
        {.fractures = {.filling = {.body = {.color = {0.4F, 0.165F, 0.05F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.4F, 0.165F, 0.05F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .opacity = 0.8F, .batter = 0.6F, .bead = 0.01F,
            .beading = 0.8F},
                .walls = {.amplitude = 0.008F, .reach = 0.15F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.4F, .along = 0.6F, .down = 0.51F, .attitude = {.strike = -0.75F, .lean = 0.2F},
                    .sheets = 1U, .ratio = 0.55F, .turn = 0.3F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.35F, .aperture = 0.001F, .aperture_spread = 0.7F, .zone = 0.6F, .zoning = 0.8F, .seed = 35U}},
        {.fractures = {.filling = {.body = {.color = {0.55F, 0.55F, 0.55F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.8F, 0.8F, 0.79F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F},
            .margin = {.color = {0.3F, 0.3F, 0.3F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .opacity = 1.0F, .core_share = 0.75F,
            .band = 0.002F, .banding = 0.5F, .batter = 0.3F, .feathering = 0.3F, .bead = 0.012F, .beading = 0.35F},
                .walls = {.amplitude = 0.03F, .reach = 0.18F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.8F, .along = 1.7F, .down = 1.445F, .attitude = {.strike = 0.15F, .lean = 0.25F},
                    .divisions = 4U, .division = 0.85F, .turn = 0.7F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.42F, .aperture = 0.012F, .aperture_spread = 0.7F,
                    .zone = 0.7F, .zoning = 0.3F, .slip = 1.0F, .seed = 45U}, .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_nero_saint_laurent = {
    .slabs = {.kerf = 0.024F},
    .ground = {.foliation = {.laminae = {.thickness = 0.01F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 1.9708F}, .grading = {.contrast = 0.2F, .coherence = 0.3F}, .matrix = {.color = {0.027F, 0.027F, 0.033F}, .roughness = 0.03F, .ior = 1.57F},
        .impurity = {.color = {0.06F, 0.052F, 0.05F}, .roughness = 0.03F, .ior = 1.57F}, .share = 0.2F, .clouding = 0.9F, .cloud = 0.15F, .stretch = 1.5F,
        .grain = {.size = 0.0006F, .elongation = 1.0F, .shade = 0.05F, .polish = 0.05F}, .seed = 3U},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.2F, 0.085F, 0.035F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .core = {.color = {0.4F, 0.165F, 0.05F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.05F, 0.022F, 0.012F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.75F, .core_share = 0.45F, .band = 0.004F, .banding = 1.0F, .batter = 1.0F, .feathering = 1.2F,
        .asymmetry = 0.8F, .fade = 0.03F, .bead = 0.004F, .beading = 0.8F},
                .walls = {.amplitude = 0.03F, .reach = 0.12F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.6F, .along = 0.9F, .down = 0.765F, .attitude = {.strike = -0.65F, .lean = 0.3F},
                    .sheets = 1U, .ratio = 0.55F, .turn = 0.2F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.65F, .aperture = 0.065F, .aperture_spread = 0.7F, .zone = 0.8F, .zoning = 0.5F, .seed = 41U}},
        {.fractures = {.filling = {.body = {.color = {0.4F, 0.165F, 0.05F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.7F, 0.42F, 0.18F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.05F, 0.022F, 0.012F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 1.0F, .core_share = 0.4F, .band = 0.001F, .banding = 0.5F, .margin_width = 0.0005F,
            .margin_spread = 0.5F, .batter = 0.4F, .feathering = 0.2F, .bead = 0.01F, .beading = 0.8F},
                .walls = {.amplitude = 0.032F, .reach = 0.25F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.6F, .along = 1.2F, .down = 1.02F, .attitude = {.strike = 0.82F, .lean = 0.2F},
                    .divisions = 4U, .division = 0.93F, .turn = 0.75F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.6F, .aperture = 0.0042F, .aperture_spread = 0.8F,
                    .zone = 0.6F, .zoning = 0.3F, .seed = 11U}},
        {.fractures = {.filling = {.body = {.color = {0.4F, 0.165F, 0.05F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.7F, 0.42F, 0.18F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.05F, 0.022F, 0.012F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 1.0F, .core_share = 0.4F, .band = 0.001F, .banding = 0.5F, .margin_width = 0.0005F,
            .margin_spread = 0.5F, .batter = 0.4F, .feathering = 0.2F, .bead = 0.01F, .beading = 0.8F},
                .walls = {.amplitude = 0.032F, .reach = 0.25F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.55F, .along = 1.1F, .down = 0.935F, .attitude = {.strike = -0.75F, .lean = 0.2F},
                    .divisions = 4U, .division = 0.93F, .turn = 0.8F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.6F, .aperture = 0.0042F, .aperture_spread = 0.8F,
                    .zone = 0.6F, .zoning = 0.3F, .seed = 21U}},
        {.fractures = {.filling = {.body = {.color = {0.4F, 0.165F, 0.05F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.7F, 0.42F, 0.18F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.05F, 0.022F, 0.012F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 1.0F, .core_share = 0.4F, .band = 0.001F, .banding = 0.5F, .margin_width = 0.0005F,
            .margin_spread = 0.5F, .batter = 0.4F, .feathering = 0.2F, .bead = 0.01F, .beading = 0.8F},
                .walls = {.amplitude = 0.012F, .reach = 0.2F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.35F, .along = 0.6F, .down = 0.51F, .attitude = {.strike = 1.57F, .lean = 0.2F},
                    .sheets = 1U, .ratio = 0.55F, .turn = 0.17F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.5F, .aperture = 0.0014F, .aperture_spread = 0.5F, .zone = 0.6F, .zoning = 0.3F, .seed = 51U}},
        {.fractures = {.filling = {.body = {.color = {0.4F, 0.165F, 0.05F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.74F, 0.48F, 0.24F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.05F, 0.022F, 0.012F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 1.0F, .core_share = 0.45F, .band = 0.0018F, .banding = 0.7F, .margin_width = 0.001F,
            .margin_spread = 0.5F, .batter = 0.3F, .feathering = 0.5F, .asymmetry = 0.3F, .fade = 0.004F, .bead = 0.004F, .beading = 0.7F},
                .walls = {.amplitude = 0.03F, .reach = 0.35F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.6F, .along = 3.2F, .down = 2.72F, .attitude = {.strike = -0.95F, .lean = 0.2F},
                    .sheets = 1U, .ratio = 0.55F, .turn = 0.2F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.9F, .aperture = 0.014F, .aperture_spread = 0.6F, .zone = 0.6F, .zoning = 0.3F, .seed = 31U},
                    .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_portoro = {
    .slabs = {.kerf = 0.024F}, .flow = {.folds = {{.amplitude = 0.02F, .wavelength = 0.8F, .hinge = 1.2F, .persistence = 0.8F, .roughness = 0.35F, .octaves = 2U}},
        .shear = {.spacing = 0.9F, .width = 0.25F, .spread = 0.4F, .strain = 0.5F, .scatter = 0.8F}, .attitude = {.lean = 0.3F}, .seed = 1U},
    .ground = {.foliation = {.laminae = {.thickness = 0.01F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 1.5708F}, .grading = {.contrast = 0.6F, .coherence = 0.3F}, .matrix = {.color = {0.004F, 0.006F, 0.008F}, .roughness = 0.03F, .ior = 1.57F},
        .impurity = {.color = {0.045F, 0.04F, 0.036F}, .roughness = 0.03F, .ior = 1.57F}, .share = 0.2F, .clouding = 0.8F, .cloud = 0.08F, .stretch = 1.5F, .variety = 0.5F,
        .grain = {.size = 0.0006F, .elongation = 1.0F, .shade = 0.05F, .polish = 0.05F}, .seed = 3U},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.48F, 0.24F, 0.075F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .core = {.color = {0.42F, 0.38F, 0.34F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F},
        .margin = {.color = {0.42F, 0.25F, 0.08F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .opacity = 1.0F, .core_share = 0.55F,
        .band = 0.004F, .banding = 0.7F, .margin_width = 0.0014F, .margin_spread = 0.5F, .batter = 0.2F, .feathering = 0.4F, .bead = 0.03F, .beading = 0.5F},
                .walls = {.amplitude = 0.014F, .reach = 0.1F, .hurst = 0.85F, .ductility = 0.9F}, .across = 0.2F, .along = 0.42F, .down = 0.357F, .attitude = {.lean = 0.2F}, .divisions = 2U,
                    .division = 0.75F, .turn = 0.3F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.72F, .aperture = 0.011F, .aperture_spread = 1.0F, .zone = 0.45F,
                    .zoning = 1.5F, .bias = 0.4F, .healing = 0.7F, .rounding = 0.24F, .seed = 5U}, .carried = 1U, .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}},
        {.fractures = {.filling = {.body = {.color = {0.07F, 0.07F, 0.07F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.03F, 0.03F, 0.03F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.7F, .batter = 0.8F},
                .walls = {.amplitude = 0.01F, .reach = 0.2F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.16F, .along = 0.7F, .down = 0.595F, .attitude = {.strike = -0.1F, .lean = 0.2F},
                    .sheets = 1U, .ratio = 0.55F, .turn = 0.5F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.55F, .aperture = 0.0012F, .aperture_spread = 0.4F, .zone = 0.6F, .zoning = 0.4F, .seed = 19U}},
        {.fractures = {.filling = {.body = {.color = {0.5F, 0.5F, 0.48F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F},
            .margin = {.color = {0.15F, 0.15F, 0.15F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.95F, .batter = 0.4F, .feathering = 0.3F, .bead = 0.02F, .beading = 0.5F},
                .walls = {.amplitude = 0.012F, .reach = 0.15F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.42F, .along = 1.5F, .down = 1.275F, .attitude = {.strike = -1.27F, .lean = 0.2F},
                    .sheets = 1U, .ratio = 0.55F, .turn = 0.13F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.6F, .aperture = 0.005F, .aperture_spread = 0.6F, .zone = 0.6F, .zoning = 0.3F, .slip = 1.0F, .seed = 9U}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_belvedere = {
    .slabs = {.kerf = 0.024F},
    .ground = {.foliation = {.laminae = {.thickness = 0.008F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 1.4708F}, .grading = {.contrast = 0.6F, .coherence = 0.3F}, .matrix = {.color = {0.0025F, 0.0025F, 0.0025F}, .roughness = 0.03F, .ior = 1.57F},
        .impurity = {.color = {0.06F, 0.062F, 0.055F}, .roughness = 0.03F, .ior = 1.57F}, .share = 0.2F, .clouding = 1.5F, .cloud = 0.14F, .stretch = 2.2F,
        .grain = {.size = 0.0006F, .elongation = 1.0F, .shade = 0.05F, .polish = 0.05F}, .seed = 2U},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.1F, 0.1F, 0.088F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .core = {.color = {0.2F, 0.2F, 0.18F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.03F, 0.03F, 0.027F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.75F, .core_share = 0.45F, .band = 0.002F, .banding = 0.8F, .batter = 0.8F, .feathering = 1.6F,
        .bead = 0.02F, .beading = 1.0F},
                .walls = {.amplitude = 0.03F, .reach = 0.1F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.16F, .along = 0.42F, .down = 0.357F, .attitude = {.strike = -0.12F, .lean = 0.25F},
                    .divisions = 4U, .division = 0.9F, .turn = 0.6F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.5F, .aperture = 0.009F, .aperture_spread = 1.0F,
                    .zone = 0.35F, .zoning = 1.2F, .bias = 0.6F, .rounding = 0.05F, .seed = 5U}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_grigio_carnico = {
    .slabs = {.kerf = 0.024F},
    .ground = {.foliation = {.laminae = {.thickness = 0.008F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 1.8708F}, .grading = {.contrast = 0.4F, .coherence = 0.3F}, .matrix = {.color = {0.02F, 0.021F, 0.02F}, .roughness = 0.03F, .ior = 1.57F},
        .impurity = {.color = {0.12F, 0.125F, 0.12F}, .roughness = 0.03F, .ior = 1.57F}, .share = 0.2F, .clouding = 1.2F, .cloud = 0.06F, .stretch = 1.3F,
        .grain = {.size = 0.0008F, .elongation = 1.0F, .shade = 0.1F, .polish = 0.05F}, .seed = 2U},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.2F, 0.215F, 0.2F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.07F, 0.075F, 0.07F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.7F, .batter = 0.8F, .bead = 0.008F, .beading = 1.0F},
                .walls = {.amplitude = 0.012F, .reach = 0.04F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.06F, .along = 0.1F, .down = 0.085F, .attitude = {.strike = 0.3F, .lean = 0.25F},
                    .divisions = 4U, .division = 0.9F, .turn = 0.9F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.5F, .aperture = 0.0014F, .aperture_spread = 0.9F,
                    .zone = 0.2F, .zoning = 1.4F, .seed = 7U}},
        {.fractures = {.filling = {.body = {.color = {0.3F, 0.37F, 0.34F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.5F, 0.6F, 0.56F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.08F, 0.095F, 0.088F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.95F, .core_share = 0.5F, .band = 0.001F, .banding = 0.7F, .batter = 0.5F, .feathering = 0.7F,
            .bead = 0.01F, .beading = 0.8F},
                .walls = {.amplitude = 0.03F, .reach = 0.07F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.32F, .along = 0.5F, .down = 0.425F, .attitude = {.strike = -0.6F, .lean = 0.25F},
                    .divisions = 4U, .division = 0.9F, .turn = 1.0F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.55F, .aperture = 0.0045F, .aperture_spread = 0.8F,
                    .zone = 0.4F, .zoning = 0.9F, .rounding = 0.04F, .seed = 5U}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

// --- [COLORED]

PRESET material_veined material_veined_crema_marfil = {
    .slabs = {.kerf = 0.024F},
    .ground = {.matrix = {.color = {0.68F, 0.58F, 0.445F}, .free_path = {3.0e-4F, 2.4e-4F, 1.7e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.58F},
        .impurity = {.color = {0.5F, 0.39F, 0.265F}, .free_path = {1.5e-4F, 1.2e-4F, 8.0e-5F}, .scattering = 1.0F, .roughness = 0.04F, .ior = 1.58F},
        .share = 0.2F, .clouding = 0.9F, .cloud = 0.12F, .stretch = 1.4F, .variety = 0.35F, .clarity = 0.0015F, .grain = {.size = 0.0003F, .elongation = 1.0F, .shade = 0.04F, .polish = 0.03F}, .seed = 6U},
    .flecks = {{.body = {.color = {0.76F, 0.68F, 0.55F}, .free_path = {4.0e-4F, 3.2e-4F, 2.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .share = 0.09F, .size = 0.012F, .least = 0.2F, .levels = 4U, .elongation = 0.5F, .shell = 0.6F, .raggedness = 0.5F, .hurst = 0.6F, .ductility = 0.6F, .grading = 0.25F, .opacity = 0.6F, .seed = 7U}},
    .veins = {{.fractures = {
                   .filling = {.body = {.color = {0.46F, 0.31F, 0.17F}, .free_path = {1.0e-4F, 7.0e-5F, 4.0e-5F}, .scattering = 1.0F, .roughness = 0.06F, .ior = 1.58F}, .opacity = 0.75F, .batter = 0.6F, .bead = 0.012F, .beading = 0.6F},
                   .walls = {.amplitude = 0.014F, .reach = 0.12F, .hurst = 0.75F, .ductility = 0.3F}, .across = 0.3F, .along = 0.7F, .down = 0.6F, .attitude = {.strike = 0.4F, .lean = 0.2F}, .turn = 0.7F, .spread = 0.8F, .bend = 0.35F, .share = 0.22F, .aperture = 0.0011F, .aperture_spread = 0.8F,
                   .scaling = 0.8F, .zone = 0.5F, .zoning = 1.2F, .divisions = 11U, .division = 0.94F, .rounding = 0.03F, .taper = 0.5F, .seed = 12U}},
        {.fractures = {
             .filling = {.body = {.color = {0.8F, 0.75F, 0.66F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F}, .opacity = 0.9F, .batter = 0.4F},
             .walls = {.amplitude = 0.012F, .reach = 0.2F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.35F, .along = 1.2F, .down = 1.0F, .attitude = {.strike = 1.9F, .lean = 0.2F}, .turn = 0.4F, .spread = 0.9F, .bend = 0.15F, .share = 0.2F, .aperture = 0.0014F, .aperture_spread = 0.8F,
             .scaling = 0.6F, .zone = 0.6F, .zoning = 0.6F, .sheets = 2U, .ratio = 0.55F, .taper = 0.5F, .step = 0.004F, .segment = 0.15F, .seed = 14U}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_emperador = {
    .slabs = {.kerf = 0.024F},
    .ground = {.foliation = {.laminae = {.thickness = 0.01F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 2.0708F}, .grading = {.contrast = 0.2F, .coherence = 0.3F}, .matrix = {.color = {0.028F, 0.017F, 0.0095F}, .roughness = 0.03F, .ior = 1.57F},
        .impurity = {.color = {0.12F, 0.076F, 0.042F}, .roughness = 0.03F, .ior = 1.57F}, .share = 0.24F, .clouding = 1.1F, .cloud = 0.35F, .stretch = 1.2F, .variety = 0.6F,
        .grain = {.size = 0.001F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.05F}, .seed = 3U},
    .flecks = {{.body = {.color = {0.2F, 0.14F, 0.085F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .share = 0.012F, .size = 0.006F,
        .least = 0.5F, .levels = 1U, .elongation = 0.8F, .shell = 1.0F, .raggedness = 0.3F, .hurst = 0.7F, .ductility = 0.7F, .grading = 0.5F, .opacity = 0.7F, .seed = 4U}},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.36F, 0.26F, 0.14F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .core = {.color = {0.55F, 0.45F, 0.32F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.11F, 0.065F, 0.03F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.95F, .core_share = 0.4F, .band = 0.002F, .banding = 0.8F, .batter = 0.3F, .feathering = 0.6F},
                .walls = {.amplitude = 0.01F, .reach = 0.05F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.11F, .along = 0.18F, .down = 0.153F, .attitude = {.strike = 0.5F, .lean = 0.2F},
                    .divisions = 6U, .division = 0.9F, .turn = 0.8F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.35F, .aperture = 0.006F, .aperture_spread = 0.8F,
                    .zone = 0.4F, .zoning = 2.6F, .rounding = 0.14F, .rotation = 0.4F, .seed = 33U}},
        {.fractures = {.filling = {.body = {.color = {0.27F, 0.23F, 0.18F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.09F, 0.055F, 0.03F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.85F, .batter = 0.6F, .bead = 0.02F, .beading = 0.5F},
                .walls = {.amplitude = 0.005F, .reach = 0.08F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.045F, .along = 0.25F, .down = 0.2125F, .attitude = {.strike = -0.78F, .lean = 0.2F},
                    .sheets = 2U, .ratio = 0.55F, .turn = 0.12F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.55F, .aperture = 0.0015F, .aperture_spread = 0.7F, .zone = 0.4F, .zoning = 0.6F, .seed = 5U}},
        {.fractures = {.filling = {.body = {.color = {0.32F, 0.27F, 0.21F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.09F, 0.055F, 0.03F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.9F, .batter = 0.6F, .bead = 0.02F, .beading = 0.5F},
                .walls = {.amplitude = 0.005F, .reach = 0.08F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.055F, .along = 0.25F, .down = 0.2125F, .attitude = {.strike = 0.75F, .lean = 0.2F},
                    .sheets = 2U, .ratio = 0.55F, .turn = 0.13F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.55F, .aperture = 0.0015F, .aperture_spread = 0.7F, .zone = 0.4F, .zoning = 0.6F, .slip = 1.0F, .seed = 21U}},
        {.fractures = {.filling = {.body = {.color = {0.42F, 0.31F, 0.18F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.62F, 0.54F, 0.43F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F},
            .margin = {.color = {0.14F, 0.08F, 0.04F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.95F, .core_share = 0.5F, .band = 0.002F, .banding = 0.7F, .margin_width = 0.0008F,
            .margin_spread = 0.5F, .batter = 0.3F, .feathering = 0.5F, .bead = 0.004F, .beading = 0.5F},
                .walls = {.amplitude = 0.03F, .reach = 0.25F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.55F, .along = 1.8F, .down = 1.53F, .attitude = {.strike = 0.6F, .lean = 0.2F},
                    .sheets = 1U, .ratio = 0.55F, .turn = 0.35F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.7F, .aperture = 0.009F, .aperture_spread = 0.5F, .zone = 0.6F, .zoning = 0.4F, .slip = 2.0F, .seed = 43U},
                    .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_emperador_gris = {
    .slabs = {.kerf = 0.024F},
    .ground = {.foliation = {.laminae = {.thickness = 0.01F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 2.0708F}, .grading = {.contrast = 0.3F, .coherence = 0.3F}, .matrix = {.color = {0.02F, 0.0165F, 0.015F}, .roughness = 0.03F, .ior = 1.57F},
        .impurity = {.color = {0.075F, 0.062F, 0.055F}, .roughness = 0.03F, .ior = 1.57F}, .share = 0.24F, .clouding = 1.1F, .cloud = 0.3F, .stretch = 1.2F, .variety = 0.5F,
        .grain = {.size = 0.001F, .elongation = 1.0F, .shade = 0.1F, .polish = 0.05F}, .seed = 3U},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.13F, 0.115F, 0.105F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.05F, 0.042F, 0.038F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.75F, .batter = 0.8F, .bead = 0.01F, .beading = 0.8F},
                .walls = {.amplitude = 0.008F, .reach = 0.05F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.05F, .along = 0.09F, .down = 0.0765F, .attitude = {.strike = 0.3F, .lean = 0.2F},
                    .divisions = 4U, .division = 0.9F, .turn = 1.0F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.5F, .aperture = 0.0011F, .aperture_spread = 0.8F,
                    .zone = 0.3F, .zoning = 1.0F, .seed = 5U}},
        {.fractures = {.filling = {.body = {.color = {0.36F, 0.35F, 0.35F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.62F, 0.61F, 0.6F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F},
            .margin = {.color = {0.1F, 0.09F, 0.088F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.95F, .core_share = 0.6F, .band = 0.0015F, .banding = 0.7F, .batter = 0.4F, .feathering = 0.6F,
            .bead = 0.012F, .beading = 0.6F},
                .walls = {.amplitude = 0.012F, .reach = 0.08F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.2F, .along = 0.32F, .down = 0.272F, .attitude = {.strike = -0.7F, .lean = 0.2F},
                    .divisions = 6U, .division = 0.92F, .turn = 0.7F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.32F, .aperture = 0.006F, .aperture_spread = 0.9F,
                    .zone = 0.45F, .zoning = 2.2F, .rounding = 0.1F, .rotation = 0.2F, .seed = 33U}},
        {.fractures = {.filling = {.body = {.color = {0.38F, 0.37F, 0.37F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.1F, 0.09F, 0.085F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.9F, .batter = 0.5F, .bead = 0.02F, .beading = 0.5F},
                .walls = {.amplitude = 0.008F, .reach = 0.1F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.09F, .along = 0.35F, .down = 0.2975F, .attitude = {.strike = -0.8F, .lean = 0.2F},
                    .sheets = 3U, .ratio = 0.55F, .turn = 0.3F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.45F, .aperture = 0.002F, .aperture_spread = 0.9F, .zone = 0.45F, .zoning = 1.0F, .slip = 1.0F, .seed = 21U}},
        {.fractures = {.filling = {.body = {.color = {0.27F, 0.15F, 0.095F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.46F, 0.3F, 0.21F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.09F, 0.05F, 0.035F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.95F, .core_share = 0.4F, .band = 0.0015F, .banding = 0.7F, .batter = 0.5F, .feathering = 0.8F,
            .bead = 0.01F, .beading = 0.7F},
                .walls = {.amplitude = 0.025F, .reach = 0.2F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.35F, .along = 1.4F, .down = 1.19F, .attitude = {.strike = 0.6F, .lean = 0.2F},
                    .sheets = 2U, .ratio = 0.55F, .turn = 0.35F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.6F, .aperture = 0.0045F, .aperture_spread = 0.7F, .zone = 0.6F, .zoning = 0.4F, .slip = 1.0F, .seed = 43U}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_verde_guatemala = {
    .slabs = {.kerf = 0.024F},
    .ground = {.foliation = {.laminae = {.thickness = 0.02F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 2.7708F}, .grading = {.contrast = 0.3F, .coherence = 0.3F}, .matrix = {.color = {0.02F, 0.06F, 0.032F}, .free_path = {1.0e-4F, 2.0e-4F, 1.0e-4F}, .scattering = 0.4F,
        .ior = 1.56F}, .impurity = {.color = {0.007F, 0.021F, 0.012F}, .roughness = 0.03F, .ior = 1.57F}, .share = 0.35F, .clouding = 0.9F, .cloud = 0.2F, .stretch = 1.3F, .variety = 0.5F,
        .grain = {.size = 0.0009F, .elongation = 1.0F, .shade = 0.05F, .polish = 0.05F}, .seed = 2U},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.075F, 0.15F, 0.065F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.27F, 0.38F, 0.18F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .opacity = 0.75F, .band = 0.002F, .banding = 0.4F,
        .margin_width = 0.0014F, .margin_spread = 0.8F, .batter = 1.0F, .feathering = 0.5F, .asymmetry = 1.0F, .fade = 0.024F, .bead = 0.06F, .beading = 0.5F},
                .walls = {.amplitude = 0.022F, .reach = 0.16F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.14F, .along = 0.5F, .down = 0.425F, .attitude = {.strike = 1.2F, .lean = 0.4F},
                    .divisions = 4U, .division = 0.88F, .turn = 0.35F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.55F, .aperture = 0.0024F, .aperture_spread = 0.8F,
                    .zone = 0.5F, .zoning = 0.6F, .bias = 0.5F, .seed = 5U}},
        {.fractures = {.filling = {.body = {.color = {0.009F, 0.0085F, 0.005F}, .roughness = 0.03F, .ior = 1.57F}, .core = {.color = {0.03F, 0.018F, 0.008F}, .roughness = 0.03F, .ior = 1.57F},
            .margin = {.color = {0.005F, 0.007F, 0.004F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.95F, .core_share = 0.3F, .band = 0.0015F, .banding = 0.8F, .margin_width = 0.0012F,
            .margin_spread = 0.6F, .alteration = {0.32F, 0.33F, 0.27F}, .alteration_strength = 0.8F, .alteration_reach = 0.011F, .alteration_spread = 0.5F, .batter = 0.6F, .feathering = 0.8F,
            .bead = 0.02F, .beading = 1.0F},
                .walls = {.amplitude = 0.012F, .reach = 0.2F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.36F, .along = 1.0F, .down = 0.85F, .attitude = {.strike = 0.48F, .lean = 0.3F},
                    .sheets = 2U, .ratio = 0.55F, .turn = 0.2F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.55F, .aperture = 0.0024F, .aperture_spread = 0.6F, .zone = 0.6F, .zoning = 0.4F, .seed = 25U}},
        {.fractures = {.filling = {.body = {.color = {0.009F, 0.0085F, 0.005F}, .roughness = 0.03F, .ior = 1.57F}, .core = {.color = {0.1F, 0.06F, 0.025F}, .roughness = 0.03F, .ior = 1.57F},
            .margin = {.color = {0.005F, 0.007F, 0.004F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.95F, .core_share = 0.3F, .band = 0.0015F, .banding = 0.8F, .margin_width = 0.0012F,
            .margin_spread = 0.6F, .alteration = {0.32F, 0.33F, 0.27F}, .alteration_strength = 0.8F, .alteration_reach = 0.011F, .alteration_spread = 0.5F, .batter = 0.6F, .feathering = 0.8F,
            .bead = 0.012F, .beading = 1.0F},
                .walls = {.amplitude = 0.014F, .reach = 0.25F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.3F, .along = 1.3F, .down = 1.105F, .attitude = {.strike = 1.16F, .lean = 0.3F},
                    .sheets = 2U, .ratio = 0.55F, .turn = 0.16F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.6F, .aperture = 0.0045F, .aperture_spread = 0.6F, .zone = 0.6F, .zoning = 0.4F, .seed = 35U}},
        {.fractures = {.filling = {.body = {.color = {0.009F, 0.0085F, 0.005F}, .roughness = 0.03F, .ior = 1.57F},
            .core = {.color = {0.3F, 0.22F, 0.1F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.005F, 0.007F, 0.004F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.95F, .core_share = 0.3F, .band = 0.0015F, .banding = 0.8F, .margin_width = 0.0012F,
            .margin_spread = 0.6F, .alteration = {0.32F, 0.33F, 0.27F}, .alteration_strength = 0.8F, .alteration_reach = 0.011F, .alteration_spread = 0.5F, .batter = 0.6F, .feathering = 0.8F,
            .bead = 0.009F, .beading = 1.0F},
                .walls = {.amplitude = 0.014F, .reach = 0.25F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.28F, .along = 1.5F, .down = 1.275F, .attitude = {.strike = -1.04F, .lean = 0.3F},
                    .sheets = 2U, .ratio = 0.55F, .turn = 0.13F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.62F, .aperture = 0.0055F, .aperture_spread = 0.6F, .zone = 0.6F, .zoning = 0.4F, .seed = 45U}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_azul = {
    .slabs = {.kerf = 0.024F},
    .ground = {.foliation = {.laminae = {.thickness = 0.01F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 1.9708F}, .grading = {.contrast = 0.3F, .coherence = 0.3F}, .matrix = {.color = {0.004F, 0.0195F, 0.044F}, .roughness = 0.03F, .ior = 1.57F},
        .impurity = {.color = {0.03F, 0.03F, 0.042F}, .roughness = 0.03F, .ior = 1.57F}, .share = 0.25F, .clouding = 1.0F, .cloud = 0.3F, .stretch = 1.2F, .variety = 0.4F,
        .grain = {.size = 0.0006F, .elongation = 1.0F, .shade = 0.05F, .polish = 0.05F}, .seed = 3U},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.2F, 0.09F, 0.05F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .core = {.color = {0.4F, 0.2F, 0.1F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.035F, 0.02F, 0.02F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.85F, .core_share = 0.4F, .batter = 0.6F, .bead = 0.01F, .beading = 0.9F},
                .walls = {.amplitude = 0.014F, .reach = 0.2F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.22F, .along = 0.7F, .down = 0.595F, .attitude = {.strike = -0.6F, .lean = 0.25F},
                    .sheets = 2U, .ratio = 0.55F, .turn = 0.5F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.5F, .aperture = 0.0018F, .aperture_spread = 0.7F, .zone = 0.5F, .zoning = 0.5F, .seed = 21U}},
        {.fractures = {.filling = {.body = {.color = {0.27F, 0.125F, 0.06F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.66F, 0.4F, 0.23F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.05F, 0.024F, 0.016F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 1.0F, .core_share = 0.45F, .band = 0.001F, .banding = 0.7F, .margin_width = 0.001F,
            .margin_spread = 0.7F, .batter = 0.4F, .feathering = 1.0F, .bead = 0.008F, .beading = 0.8F},
                .walls = {.amplitude = 0.03F, .reach = 0.18F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.5F, .along = 0.8F, .down = 0.68F, .attitude = {.strike = -1.2F, .lean = 0.25F},
                    .divisions = 5U, .division = 0.94F, .turn = 0.8F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.62F, .aperture = 0.0055F, .aperture_spread = 0.8F,
                    .zone = 0.6F, .zoning = 0.4F, .rounding = 0.045F, .seed = 5U}, .grain = {.size = 0.0015F, .elongation = 1.0F, .shade = 0.15F, .polish = 0.08F}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_ming = {
    .slabs = {.kerf = 0.024F},
    .ground = {.foliation = {.laminae = {.thickness = 0.0025F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 3.0708F}, .grading = {.contrast = 1.0F, .coherence = 0.3F}, .matrix = {.color = {0.17F, 0.19F, 0.15F}, .roughness = 0.03F, .ior = 1.57F},
        .impurity = {.color = {0.05F, 0.066F, 0.048F}, .roughness = 0.03F, .ior = 1.57F}, .share = 0.4F, .clouding = 0.7F, .cloud = 0.08F, .stretch = 10.0F, .variety = 0.3F,
        .grain = {.size = 0.0009F, .elongation = 2.0F, .shade = 0.1F, .polish = 0.05F}, .seed = 2U},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.27F, 0.31F, 0.25F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.07F, 0.09F, 0.07F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.6F, .batter = 0.8F, .feathering = 0.6F, .asymmetry = 1.0F, .fade = 0.008F, .bead = 0.03F,
        .beading = 0.6F},
                .walls = {.amplitude = 0.01F, .reach = 0.2F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.12F, .along = 0.9F, .down = 0.765F, .attitude = {.strike = 0.2F, .lean = 0.25F},
                    .sheets = 2U, .ratio = 0.55F, .turn = 0.2F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.6F, .aperture = 0.0018F, .aperture_spread = 0.7F, .zone = 0.5F, .zoning = 0.6F, .seed = 11U}},
        {.fractures = {.filling = {.body = {.color = {0.2F, 0.2F, 0.235F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.34F, 0.34F, 0.38F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.06F, 0.065F, 0.07F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.9F, .core_share = 0.5F, .band = 0.003F, .banding = 0.9F, .margin_width = 0.0012F,
            .margin_spread = 0.7F, .batter = 0.4F, .feathering = 1.2F, .bead = 0.03F, .beading = 0.6F},
                .walls = {.amplitude = 0.03F, .reach = 0.35F, .hurst = 0.85F, .ductility = 0.9F}, .across = 0.55F, .along = 2.6F, .down = 2.21F, .attitude = {.strike = 0.42F, .lean = 0.25F},
                    .sheets = 2U, .ratio = 0.55F, .turn = 0.2F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.7F, .aperture = 0.012F, .aperture_spread = 0.7F, .zone = 0.7F, .zoning = 0.4F, .slip = 1.5F, .seed = 5U}},
        {.fractures = {.filling = {.body = {.color = {0.46F, 0.52F, 0.45F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F},
            .core = {.color = {0.7F, 0.74F, 0.69F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F},
            .margin = {.color = {0.2F, 0.24F, 0.19F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .opacity = 1.0F, .core_share = 0.5F,
            .batter = 0.4F, .feathering = 0.6F, .bead = 0.04F, .beading = 0.7F},
                .walls = {.amplitude = 0.05F, .reach = 0.2F, .hurst = 0.8F, .ductility = 0.3F}, .across = 1.0F, .along = 1.8F, .down = 1.53F, .attitude = {.strike = -0.85F, .lean = 0.25F},
                    .divisions = 4U, .division = 0.85F, .turn = 0.5F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.45F, .aperture = 0.008F, .aperture_spread = 0.8F,
                    .zone = 0.8F, .zoning = 0.6F, .bias = 0.4F, .rounding = 0.03F, .seed = 25U}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_dorata = {
    .slabs = {.kerf = 0.024F},
    .ground = {.foliation = {.laminae = {.thickness = 0.012F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 0.4208F}, .grading = {.contrast = 0.7F, .coherence = 0.3F}, .matrix = {.color = {0.4F, 0.27F, 0.14F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F,
        .roughness = 0.03F, .ior = 1.6F}, .impurity = {.color = {0.085F, 0.06F, 0.027F}, .roughness = 0.03F, .ior = 1.57F}, .share = 0.4F, .clouding = 1.3F, .cloud = 0.2F, .stretch = 3.5F,
        .variety = 0.5F, .grain = {.size = 0.0007F, .elongation = 1.0F, .shade = 0.04F, .polish = 0.04F}, .seed = 2U},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.48F, 0.35F, 0.2F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.2F, 0.12F, 0.05F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.65F, .batter = 1.0F, .asymmetry = 1.0F, .fade = 0.016F},
                .walls = {.amplitude = 0.015F, .reach = 0.15F, .hurst = 0.85F, .ductility = 0.9F}, .across = 0.14F, .along = 0.35F, .down = 0.2975F, .attitude = {.strike = -1.0F, .lean = 0.3F},
                    .divisions = 4U, .division = 0.9F, .turn = 0.7F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.6F, .aperture = 0.002F, .aperture_spread = 0.7F,
                    .zone = 0.4F, .zoning = 0.6F, .bias = 0.4F, .seed = 11U}},
        {.fractures = {.filling = {.body = {.color = {0.13F, 0.07F, 0.024F}, .roughness = 0.03F, .ior = 1.57F}, .core = {.color = {0.05F, 0.028F, 0.012F}, .roughness = 0.03F, .ior = 1.57F},
            .margin = {.color = {0.16F, 0.09F, 0.035F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.9F, .core_share = 0.4F, .alteration = {0.72F, 0.62F, 0.5F}, .alteration_strength = 0.6F,
            .alteration_reach = 0.01F, .alteration_spread = 0.8F, .batter = 0.7F, .feathering = 0.8F, .bead = 0.025F, .beading = 0.9F},
                .walls = {.amplitude = 0.02F, .reach = 0.12F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.2F, .along = 0.6F, .down = 0.51F, .attitude = {.strike = -1.12F, .lean = 0.25F},
                    .divisions = 5U, .division = 0.92F, .turn = 0.45F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.55F, .aperture = 0.0035F, .aperture_spread = 0.9F,
                    .zone = 0.6F, .zoning = 0.8F, .bias = 0.6F, .rounding = 0.03F, .slip = 1.0F, .seed = 5U}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_rosso_levanto = {
    .slabs = {.kerf = 0.024F},
    .ground = {.foliation = {.laminae = {.thickness = 0.01F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 2.4708F}, .grading = {.contrast = 0.3F, .coherence = 0.3F}, .matrix = {.color = {0.021F, 0.0075F, 0.0085F}, .roughness = 0.03F, .ior = 1.57F},
        .impurity = {.color = {0.1F, 0.045F, 0.03F}, .roughness = 0.03F, .ior = 1.57F}, .share = 0.12F, .clouding = 0.6F, .cloud = 0.6F, .stretch = 1.4F, .variety = 1.1F,
        .grain = {.size = 0.001F, .elongation = 1.0F, .shade = 0.15F, .polish = 0.05F}, .seed = 3U},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.13F, 0.075F, 0.065F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .core = {.color = {0.3F, 0.22F, 0.19F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.02F, 0.011F, 0.01F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.9F, .core_share = 0.3F, .band = 0.002F, .banding = 0.8F, .batter = 0.4F, .feathering = 0.5F},
                .walls = {.amplitude = 0.004F, .reach = 0.03F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.04F, .along = 0.06F, .down = 0.051F, .attitude = {.strike = 0.4F, .lean = 0.2F},
                    .divisions = 3U, .division = 0.85F, .turn = 0.8F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.45F, .aperture = 0.006F, .aperture_spread = 0.7F,
                    .zone = 0.3F, .zoning = 2.2F, .rounding = 0.14F, .rotation = 0.8F, .seed = 15U}},
        {.fractures = {.filling = {.body = {.color = {0.12F, 0.065F, 0.058F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.27F, 0.19F, 0.17F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.02F, 0.011F, 0.01F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.95F, .core_share = 0.35F, .band = 0.003F, .banding = 1.0F, .margin_width = 0.0014F,
            .margin_spread = 0.5F, .batter = 0.15F, .feathering = 0.7F, .bead = 0.008F, .beading = 0.6F},
                .walls = {.amplitude = 0.02F, .reach = 0.12F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.28F, .along = 0.42F, .down = 0.357F, .attitude = {.strike = -0.7F, .lean = 0.2F},
                    .divisions = 3U, .division = 0.85F, .turn = 0.7F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.85F, .aperture = 0.028F, .aperture_spread = 0.7F,
                    .zone = 0.5F, .zoning = 0.8F, .rounding = 0.16F, .rotation = 0.5F, .seed = 5U}},
        {.fractures = {.filling = {.body = {.color = {0.5F, 0.46F, 0.42F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.72F, 0.72F, 0.68F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F},
            .margin = {.color = {0.2F, 0.12F, 0.11F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .opacity = 0.95F, .core_share = 0.45F,
            .batter = 0.4F, .feathering = 0.3F, .bead = 0.025F, .beading = 0.5F},
                .walls = {.amplitude = 0.008F, .reach = 0.1F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.35F, .along = 0.55F, .down = 0.4675F, .attitude = {.strike = 0.6F, .lean = 0.2F},
                    .divisions = 5U, .division = 0.92F, .turn = 0.8F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.35F, .aperture = 0.007F, .aperture_spread = 0.7F,
                    .zone = 0.5F, .zoning = 0.7F, .rounding = 0.05F, .seed = 17U}},
        {.fractures = {.filling = {.body = {.color = {0.55F, 0.52F, 0.46F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.78F, 0.79F, 0.75F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F},
            .margin = {.color = {0.25F, 0.2F, 0.17F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .opacity = 1.0F, .core_share = 0.5F,
            .band = 0.002F, .banding = 0.5F, .batter = 0.2F, .feathering = 0.6F, .asymmetry = 0.5F, .fade = 0.005F, .bead = 0.05F, .beading = 0.6F},
                .walls = {.amplitude = 0.03F, .reach = 0.2F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.55F, .along = 1.6F, .down = 1.36F, .attitude = {.strike = -0.7F, .lean = 0.2F},
                    .sheets = 1U, .ratio = 0.55F, .turn = 0.2F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.65F, .aperture = 0.015F, .aperture_spread = 0.6F, .zone = 0.6F, .zoning = 0.4F, .seed = 27U},
                    .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}},
        {.fractures = {.filling = {.body = {.color = {0.14F, 0.17F, 0.145F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.27F, 0.3F, 0.26F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.025F, 0.045F, 0.045F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.9F, .core_share = 0.35F, .band = 0.0025F, .banding = 0.9F, .margin_width = 0.002F,
            .margin_spread = 0.5F, .batter = 0.3F, .feathering = 1.0F, .bead = 0.05F, .beading = 0.4F},
                .walls = {.amplitude = 0.04F, .reach = 0.4F, .hurst = 0.85F, .ductility = 0.9F}, .across = 0.95F, .along = 2.8F, .down = 2.38F, .attitude = {.strike = 0.72F, .lean = 0.2F},
                    .sheets = 1U, .ratio = 0.55F, .turn = 0.15F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.7F, .aperture = 0.04F, .aperture_spread = 0.4F, .zone = 0.8F, .zoning = 0.3F, .slip = 2.0F, .seed = 37U}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_breccia = {
    .slabs = {.kerf = 0.024F},
    .ground = {.foliation = {.laminae = {.thickness = 0.006F, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F,
        .azimuth = 0.8708F}, .grading = {.contrast = 0.4F, .coherence = 0.3F}, .matrix = {.color = {0.6F, 0.52F, 0.41F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F},
        .impurity = {.color = {0.33F, 0.21F, 0.16F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}, .share = 0.12F, .clouding = 0.6F, .cloud = 0.12F,
        .stretch = 1.6F, .variety = 0.8F, .grain = {.size = 0.0008F, .elongation = 1.0F, .shade = 0.06F, .polish = 0.05F}, .seed = 3U},
    .flecks = {{.body = {.color = {0.14F, 0.09F, 0.06F}, .roughness = 0.03F, .ior = 1.57F}, .share = 0.008F, .size = 0.008F, .least = 0.3F, .levels = 2U, .elongation = 0.7F, .shell = 1.0F,
        .raggedness = 0.5F, .hurst = 0.7F, .ductility = 0.7F, .grading = 0.3F, .opacity = 0.7F, .seed = 4U}},
    .veins = {{.fractures = {.filling = {.body = {.color = {0.26F, 0.16F, 0.1F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .margin = {.color = {0.15F, 0.09F, 0.06F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.7F, .batter = 0.8F, .bead = 0.02F, .beading = 0.6F},
                .walls = {.amplitude = 0.006F, .reach = 0.08F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.12F, .along = 0.25F, .down = 0.2125F, .attitude = {.strike = -0.4F, .lean = 0.2F},
                    .sheets = 1U, .ratio = 0.55F, .turn = 0.6F, .spread = 0.9F, .bend = 0.1F, .scaling = 0.6F, .taper = 0.35F, .branches = 1U, .branch_angle = 0.3F, .branch_length = 0.4F,
                    .share = 0.45F, .aperture = 0.0009F, .aperture_spread = 0.4F, .zone = 0.4F, .zoning = 0.5F, .seed = 23U}},
        {.fractures = {.filling = {.body = {.color = {0.15F, 0.065F, 0.068F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.25F, 0.135F, 0.125F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.08F, 0.032F, 0.036F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.97F, .core_share = 0.35F, .band = 0.003F, .banding = 0.8F, .margin_width = 0.0012F,
            .margin_spread = 0.5F, .alteration = {0.72F, 0.6F, 0.52F}, .alteration_strength = 0.6F, .alteration_reach = 0.004F, .alteration_spread = 0.4F, .batter = 0.15F, .feathering = 0.4F,
            .bead = 0.006F, .beading = 0.6F}, .walls = {.amplitude = 0.006F, .reach = 0.03F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.04F, .along = 0.06F, .down = 0.051F,
            .attitude = {.strike = -0.7F, .lean = 0.25F}, .divisions = 2U, .division = 0.8F, .turn = 0.8F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.6F,
            .aperture = 0.0065F, .aperture_spread = 0.8F, .zone = 0.3F, .zoning = 2.0F, .rounding = 0.13F, .rotation = 1.2F, .seed = 9U}},
        {.fractures = {.filling = {.body = {.color = {0.15F, 0.065F, 0.068F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.25F, 0.135F, 0.125F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.08F, 0.032F, 0.036F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.97F, .core_share = 0.35F, .band = 0.003F, .banding = 0.8F, .margin_width = 0.0012F,
            .margin_spread = 0.5F, .alteration = {0.72F, 0.6F, 0.52F}, .alteration_strength = 0.6F, .alteration_reach = 0.004F, .alteration_spread = 0.4F, .batter = 0.15F, .feathering = 0.4F,
            .bead = 0.006F, .beading = 0.6F}, .walls = {.amplitude = 0.015F, .reach = 0.07F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.16F, .along = 0.26F, .down = 0.221F,
            .attitude = {.strike = -0.7F, .lean = 0.25F}, .divisions = 2U, .division = 0.75F, .turn = 0.8F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.75F,
            .aperture = 0.016F, .aperture_spread = 0.8F, .zone = 0.35F, .zoning = 1.4F, .rounding = 0.13F, .rotation = 1.0F, .seed = 13U}},
        {.fractures = {.filling = {.body = {.color = {0.15F, 0.065F, 0.068F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .core = {.color = {0.25F, 0.135F, 0.125F}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
            .margin = {.color = {0.08F, 0.032F, 0.036F}, .roughness = 0.03F, .ior = 1.57F}, .opacity = 0.97F, .core_share = 0.35F, .band = 0.003F, .banding = 0.8F, .margin_width = 0.0012F,
            .margin_spread = 0.5F, .alteration = {0.72F, 0.6F, 0.52F}, .alteration_strength = 0.6F, .alteration_reach = 0.004F, .alteration_spread = 0.4F, .batter = 0.15F, .feathering = 0.4F,
            .bead = 0.006F, .beading = 0.6F}, .walls = {.amplitude = 0.05F, .reach = 0.2F, .hurst = 0.8F, .ductility = 0.3F}, .across = 0.6F, .along = 0.95F, .down = 0.8075F,
            .attitude = {.strike = -0.7F, .lean = 0.25F}, .divisions = 2U, .division = 0.7F, .turn = 0.7F, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F, .share = 0.9F,
            .aperture = 0.055F, .aperture_spread = 0.7F, .zone = 0.5F, .zoning = 0.6F, .rounding = 0.14F, .rotation = 0.9F, .seed = 5U},
            .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}}},
    .finish = {.roughness = 0.1F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};
