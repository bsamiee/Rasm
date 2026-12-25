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
        const material_vein vein = veins[uint(material_vein_generations) - 1U - age];
        const material_fractures set = vein.fractures;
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
                const material_flecks kind = flecks[index];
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

#define CALCITE(red, green, blue) {.color = {red, green, blue}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .ior = 1.6F}
#define CLOUDED(red, green, blue) {.color = {red, green, blue}, .free_path = {1.5e-4F, 1.5e-4F, 1.5e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}
#define STAINED(red, green, blue) {.color = {red, green, blue}, .free_path = {2.0e-4F, 1.2e-4F, 0.6e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F}
#define DENSE(red, green, blue) {.color = {red, green, blue}, .roughness = 0.03F, .ior = 1.57F}
#define BRITTLE(stray, wavelength) .walls = {.amplitude = stray, .reach = wavelength, .hurst = 0.8F, .ductility = 0.3F}
#define DUCTILE(stray, wavelength) .walls = {.amplitude = stray, .reach = wavelength, .hurst = 0.85F, .ductility = 0.9F}
#define STRIKING(apart, length, heading, tilt) .across = apart, .along = length, .down = 0.85F * (length), .attitude = {.strike = heading, .lean = tilt}
#define DIVIDED(times, swing) .divisions = times, .division = 0.94F, .turn = swing, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F
#define CROSSING(times, swing) .sheets = times, .ratio = 0.55F, .turn = swing, .spread = 0.9F, .bend = 0.15F, .scaling = 0.6F, .taper = 0.5F, .step = 0.004F, .segment = 0.15F, .branches = 1U, .branch_angle = 0.4F, .branch_length = 0.4F
#define OPENED(portion, width, variation) .share = portion, .aperture = width, .aperture_spread = variation
#define ZONED(distance, contrast) .zone = distance, .zoning = contrast
#define SEAMED(width, variation) .margin_width = width, .margin_spread = variation
#define ALTERED(red, green, blue, strength, distance) .alteration = {red, green, blue}, .alteration_strength = strength, .alteration_reach = distance, .alteration_spread = 0.95F
#define BANDED(width, contrast) .band = width, .banding = contrast
#define FOLIATED(strike, layer, deviation) .foliation = {.laminae = {.thickness = layer, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F, .azimuth = (strike) + 1.5708F}, .grading = {.contrast = deviation, .coherence = 0.3F}
#define FLOWED(heading, rise, length, distance, breadth, travel) .flow = {.folds = {{.amplitude = rise, .wavelength = length, .hinge = 1.5F * (length), .persistence = length, .roughness = 0.35F, .octaves = 2U}}, .shear = {.spacing = distance, .width = breadth, .spread = 0.4F, .strain = travel, .scatter = 0.8F}, .attitude = {.strike = heading, .lean = 0.3F}, .seed = 1U}
#define POLISHED .slabs = {.kerf = 0.024F}, .finish = {.roughness = 0.08F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
#define CLOUDY(contrast, size, length) .clouding = contrast, .cloud = size, .stretch = length
#define FINE .grain = {.size = 0.0007F, .elongation = 1.0F, .shade = 0.03F, .polish = 0.05F}, .seed = 2U
#define LINED(mineral, rim, cover, ...) .filling = {.body = mineral, .margin = rim, .opacity = cover, __VA_ARGS__}
#define CORED(mineral, heart, rim, cover, portion, ...) .filling = {.body = mineral, .core = heart, .margin = rim, .opacity = cover, .core_share = portion, __VA_ARGS__}
#define LIMONITE(red, green, blue, portion, ...) .filling = {.body = STAINED(0.4F, 0.165F, 0.05F), .core = STAINED(red, green, blue), .margin = DENSE(0.1F, 0.038F, 0.015F), .opacity = 1.0F, .core_share = portion, __VA_ARGS__}
#define HEMATITE(...) .filling = {.body = CLOUDED(0.17F, 0.075F, 0.075F), .core = CLOUDED(0.27F, 0.15F, 0.14F), .margin = DENSE(0.09F, 0.035F, 0.04F), .opacity = 0.97F, .core_share = 0.4F, __VA_ARGS__}

// --- [WHITE]

PRESET material_veined material_veined_carrara = {
    POLISHED, FLOWED(0.95F, 0.03F, 0.45F, 0.3F, 0.1F, 1.7F),
    .ground = {FOLIATED(0.95F, 0.004F, 0.5F), .matrix = CALCITE(0.78F, 0.775F, 0.76F), .impurity = CLOUDED(0.19F, 0.2F, 0.22F), .share = 0.11F, CLOUDY(0.9F, 0.6F, 2.0F), .clarity = 0.002F, .straining = 0.6F, .grain = {.size = 0.0007F, .elongation = 1.0F, .shade = 0.05F, .polish = 0.05F}, .seed = 2U},
    .flecks = {{.body = CLOUDED(0.2F, 0.21F, 0.23F), .share = 0.03F, .size = 0.008F, .least = 0.3F, .levels = 3U, .elongation = 0.45F, .shell = 1.0F, .raggedness = 0.8F, .hurst = 0.7F, .ductility = 0.7F, .grading = 0.5F, .opacity = 0.6F, .seed = 3U},
        {.body = STAINED(0.62F, 0.46F, 0.2F), .share = 0.0006F, .size = 0.003F, .least = 0.4F, .levels = 1U, .elongation = 0.7F, .shell = 1.0F, .raggedness = 0.6F, .hurst = 0.7F, .ductility = 0.7F, .grading = 0.4F, .opacity = 0.7F, .seed = 4U}},
    .veins = {{.fractures = {LINED(CLOUDED(0.36F, 0.37F, 0.4F), CLOUDED(0.2F, 0.21F, 0.23F), 0.4F, BANDED(0.0008F, 0.4F), SEAMED(0.0002F, 0.95F), ALTERED(0.55F, 0.57F, 0.61F, 0.7F, 0.002F), .batter = 1.0F),
                  DUCTILE(0.007F, 0.06F), STRIKING(0.11F, 0.36F, 0.95F, 0.3F), DIVIDED(12U, 0.45F), OPENED(0.34F, 0.0022F, 0.7F), ZONED(0.3F, 1.5F), .bias = 0.5F, .rounding = 0.04F, .seed = 6U}, .carried = 1U},
        {.fractures = {LINED(CLOUDED(0.33F, 0.34F, 0.37F), CLOUDED(0.17F, 0.18F, 0.2F), 0.45F, BANDED(0.0015F, 0.6F), SEAMED(0.0003F, 1.1F), ALTERED(0.5F, 0.51F, 0.55F, 0.75F, 0.006F), .batter = 1.0F, .feathering = 0.6F),
            DUCTILE(0.012F, 0.12F), STRIKING(0.24F, 0.95F, 0.95F, 0.3F), DIVIDED(12U, 0.3F), OPENED(0.36F, 0.007F, 0.8F), ZONED(0.4F, 1.0F), .bias = 0.7F, .rounding = 0.05F, .seed = 5U}, .carried = 1U},
        {.fractures = {
             .filling = {.body = {.color = {0.8F, 0.8F, 0.78F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .roughness = 0.14F, .ior = 1.6F}, .batter = 0.5F},
             .walls = {.amplitude = 0.008F, .reach = 0.1F, .hurst = 0.8F, .ductility = 0.2F}, .across = 0.22F, .along = 0.5F, .down = 0.4F, .attitude = {.strike = 1.4F, .lean = 0.2F}, .turn = 0.9F, .spread = 0.8F, .bend = 0.3F, .share = 0.3F, .aperture = 3.0e-4F, .aperture_spread = 0.6F,
             .scaling = 0.6F, .zone = 0.5F, .zoning = 1.0F, .divisions = 12U, .division = 0.92F, .taper = 0.5F, .seed = 51U}}}
};

PRESET material_veined material_veined_statuario = {
    POLISHED, FLOWED(0.62F, 0.05F, 1.2F, 1.1F, 0.25F, 2.6F),
    .ground = {FOLIATED(0.62F, 0.006F, 0.5F), .matrix = CALCITE(0.88F, 0.885F, 0.88F), .impurity = CLOUDED(0.4F, 0.44F, 0.46F), .share = 0.035F, CLOUDY(1.2F, 0.8F, 2.5F), .clarity = 0.006F, .straining = 0.8F, FINE},
    .veins = {{.fractures = {LINED(CLOUDED(0.42F, 0.47F, 0.49F), CLOUDED(0.2F, 0.24F, 0.25F), 0.7F, BANDED(0.002F, 0.5F), SEAMED(0.0005F, 1.25F), ALTERED(0.7F, 0.74F, 0.76F, 0.7F, 0.005F), .batter = 0.9F, .feathering = 0.6F),
                  DUCTILE(0.03F, 0.3F), STRIKING(0.7F, 2.4F, 0.62F, 0.3F), DIVIDED(11U, 0.3F), OPENED(0.32F, 0.009F, 0.8F), ZONED(0.6F, 0.8F), .bias = 0.8F, .rounding = 0.05F, .seed = 8U}, .carried = 1U},
        {.fractures = {CORED(CLOUDED(0.3F, 0.37F, 0.39F), CLOUDED(0.46F, 0.53F, 0.54F), DENSE(0.12F, 0.16F, 0.17F), 0.95F, 0.6F, BANDED(0.006F, 0.5F), SEAMED(0.0014F, 1.25F), ALTERED(0.62F, 0.68F, 0.7F, 0.7F, 0.012F), .batter = 0.1F, .feathering = 0.5F),
            DUCTILE(0.06F, 0.5F), STRIKING(1.5F, 3.6F, 0.8F, 0.3F), DIVIDED(6U, 0.35F), OPENED(0.3F, 0.12F, 0.6F), ZONED(0.9F, 0.3F), .bias = 0.8F, .rounding = 0.1F, .seed = 7U}, .carried = 1U, .grain = {.size = 0.0035F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}},
        {.fractures = {
             .filling = {.body = {.color = {0.8F, 0.8F, 0.78F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .roughness = 0.14F, .ior = 1.6F}, .batter = 0.5F},
             .walls = {.amplitude = 0.008F, .reach = 0.1F, .hurst = 0.8F, .ductility = 0.2F}, .across = 0.22F, .along = 0.5F, .down = 0.4F, .attitude = {.strike = 1.4F, .lean = 0.2F}, .turn = 0.9F, .spread = 0.8F, .bend = 0.3F, .share = 0.3F, .aperture = 3.0e-4F, .aperture_spread = 0.6F,
             .scaling = 0.6F, .zone = 0.5F, .zoning = 1.0F, .divisions = 12U, .division = 0.92F, .taper = 0.5F, .seed = 53U}}}
};

PRESET material_veined material_veined_calacatta_gold = {
    POLISHED, FLOWED(0.52F, 0.05F, 1.1F, 0.8F, 0.24F, 2.6F),
    .ground = {FOLIATED(0.52F, 0.004F, 0.9F), .matrix = CALCITE(0.86F, 0.85F, 0.8F), .impurity = STAINED(0.6F, 0.47F, 0.27F), .share = 0.12F, CLOUDY(1.35F, 0.9F, 3.0F), .variety = 0.7F, .clarity = 0.006F, .straining = 0.9F, FINE},
    .veins = {{.fractures = {CORED(STAINED(0.62F, 0.5F, 0.33F), STAINED(0.8F, 0.7F, 0.52F), CLOUDED(0.3F, 0.25F, 0.19F), 0.9F, 0.6F, BANDED(0.007F, 0.6F), SEAMED(0.0007F, 1.4F), ALTERED(0.88F, 0.82F, 0.72F, 0.6F, 0.02F), .batter = 0.3F, .feathering = 0.8F),
                  DUCTILE(0.045F, 0.5F), STRIKING(0.75F, 3.4F, 0.52F, 0.25F), DIVIDED(9U, 0.22F), OPENED(0.6F, 0.11F, 0.6F), ZONED(0.7F, 0.4F), .bias = 0.85F, .rounding = 0.1F, .seed = 5U}, .carried = 1U, .grain = {.size = 0.0035F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}},
        {.fractures = {LINED(CLOUDED(0.5F, 0.48F, 0.43F), CLOUDED(0.24F, 0.21F, 0.17F), 0.6F, BANDED(0.002F, 0.6F), SEAMED(0.0007F, 1.4F), ALTERED(0.72F, 0.7F, 0.65F, 0.7F, 0.006F), .batter = 0.9F, .feathering = 0.8F),
            DUCTILE(0.03F, 0.25F), STRIKING(0.5F, 2.2F, 0.55F, 0.35F), DIVIDED(12U, 0.32F), OPENED(0.5F, 0.012F, 0.8F), ZONED(0.5F, 0.7F), .bias = 0.75F, .rounding = 0.05F, .seed = 15U}, .carried = 1U},
        {.fractures = {LINED(DENSE(0.3F, 0.19F, 0.09F), DENSE(0.16F, 0.1F, 0.05F), 0.7F, BANDED(0.001F, 0.6F), .batter = 0.6F),
            BRITTLE(0.02F, 0.2F), STRIKING(0.9F, 1.8F, 0.75F, 0.3F), DIVIDED(12U, 0.5F), OPENED(0.18F, 0.0016F, 0.9F), ZONED(0.6F, 1.6F), .rounding = 0.02F, .seed = 25U}, .carried = 1U},
        {.fractures = {
             .filling = {.body = {.color = {0.8F, 0.8F, 0.78F}, .free_path = {4.6e-4F, 3.8e-4F, 3.3e-4F}, .scattering = 1.0F, .roughness = 0.14F, .ior = 1.6F}, .batter = 0.5F},
             .walls = {.amplitude = 0.008F, .reach = 0.1F, .hurst = 0.8F, .ductility = 0.2F}, .across = 0.22F, .along = 0.5F, .down = 0.4F, .attitude = {.strike = 1.4F, .lean = 0.2F}, .turn = 0.9F, .spread = 0.8F, .bend = 0.3F, .share = 0.3F, .aperture = 3.0e-4F, .aperture_spread = 0.6F,
             .scaling = 0.6F, .zone = 0.5F, .zoning = 1.0F, .divisions = 12U, .division = 0.92F, .taper = 0.5F, .seed = 55U}}}
};

PRESET material_veined material_veined_calacatta_viola = {
    POLISHED, FLOWED(1.15F, 0.06F, 1.0F, 1.3F, 0.3F, 1.4F),
    .ground = {FOLIATED(1.15F, 0.006F, 0.5F), .matrix = CALCITE(0.84F, 0.835F, 0.83F), .impurity = STAINED(0.55F, 0.38F, 0.4F), .share = 0.045F, CLOUDY(1.35F, 0.6F, 1.6F), .clarity = 0.004F, .straining = 0.6F, FINE},
    .veins = {{.fractures = {CORED(STAINED(0.52F, 0.2F, 0.24F), CALCITE(0.75F, 0.55F, 0.57F), DENSE(0.25F, 0.04F, 0.06F), 0.8F, 0.5F, BANDED(0.002F, 0.8F), SEAMED(0.0009F, 1.4F), ALTERED(0.8F, 0.42F, 0.46F, 0.7F, 0.018F), .batter = 0.5F, .feathering = 0.8F),
                  BRITTLE(0.03F, 0.2F), STRIKING(0.7F, 1.4F, 1.0F, 0.3F), DIVIDED(12U, 0.6F), OPENED(0.28F, 0.014F, 1.0F), ZONED(0.8F, 1.8F), .rounding = 0.1F, .seed = 12U}, .carried = 1U},
        {.fractures = {CORED(CLOUDED(0.46F, 0.42F, 0.46F), CLOUDED(0.62F, 0.58F, 0.62F), DENSE(0.13F, 0.06F, 0.075F), 0.95F, 0.45F, BANDED(0.005F, 0.7F), SEAMED(0.002F, 1.25F), ALTERED(0.74F, 0.62F, 0.66F, 0.7F, 0.012F), .batter = 0.1F, .feathering = 0.5F),
            DUCTILE(0.05F, 0.35F), STRIKING(0.75F, 1.7F, 1.15F, 0.25F), DIVIDED(9U, 0.45F), OPENED(0.7F, 0.055F, 0.8F), ZONED(0.6F, 0.4F), .bias = 0.6F, .rounding = 0.12F, .seed = 5U}, .carried = 1U, .grain = {.size = 0.0035F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}}}
};

PRESET material_veined material_veined_arabescato = {
    POLISHED, FLOWED(1.05F, 0.05F, 0.9F, 0.9F, 0.3F, 1.2F),
    .ground = {FOLIATED(1.05F, 0.006F, 0.4F), .matrix = CALCITE(0.86F, 0.845F, 0.79F), .impurity = CLOUDED(0.35F, 0.34F, 0.3F), .share = 0.03F, CLOUDY(0.85F, 0.4F, 2.0F), .clarity = 0.004F, .straining = 0.5F, FINE},
    .veins = {{.fractures = {CORED(CLOUDED(0.42F, 0.42F, 0.38F), CLOUDED(0.62F, 0.61F, 0.55F), DENSE(0.07F, 0.075F, 0.075F), 0.9F, 0.4F, BANDED(0.003F, 0.9F), SEAMED(0.0022F, 0.95F), ALTERED(0.62F, 0.62F, 0.58F, 0.7F, 0.006F), .batter = 0.3F, .feathering = 0.8F),
        DUCTILE(0.03F, 0.18F), STRIKING(0.34F, 0.75F, 1.05F, 0.25F), DIVIDED(10U, 0.45F), OPENED(0.95F, 0.022F, 0.7F), ZONED(0.5F, 0.6F), .bias = 0.55F, .healing = 0.6F, .rounding = 0.16F, .rotation = 0.05F, .seed = 5U}, .carried = 1U, .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}}}
};

PRESET material_veined material_veined_thassos = {
    .slabs = {.kerf = 0.024F},
    .ground = {.matrix = {.color = {0.92F, 0.925F, 0.925F}, .free_path = {0.0012F, 0.0011F, 0.001F}, .scattering = 1.0F, .ior = 1.6F},
        .impurity = {.color = {0.6F, 0.63F, 0.65F}, .free_path = {3.0e-4F, 3.0e-4F, 3.0e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.6F},
        .share = 0.015F, .clouding = 0.8F, .cloud = 0.3F, .stretch = 1.5F, .clarity = 0.008F, .grain = {.size = 0.0028F, .elongation = 1.0F, .shade = 0.09F, .polish = 0.08F}, .seed = 2U},
    .finish = {.roughness = 0.08F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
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
    .finish = {.roughness = 0.08F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

// --- [BLACK]

PRESET material_veined material_veined_nero_marquina = {
    POLISHED,
    .ground = {FOLIATED(0.2F, 0.01F, 0.3F), .matrix = DENSE(0.016F, 0.016F, 0.017F), .impurity = DENSE(0.12F, 0.12F, 0.12F), .share = 0.12F, CLOUDY(1.2F, 0.10F, 1.3F), .grain = {.size = 0.0012F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.05F}, .seed = 2U},
    .flecks = {{.body = CLOUDED(0.5F, 0.49F, 0.47F), .share = 0.05F, .size = 0.030F, .least = 0.3F, .levels = 3U, .elongation = 0.5F, .shell = 0.35F, .raggedness = 0.25F, .hurst = 0.7F, .ductility = 0.7F, .grading = 0.08F, .opacity = 0.8F, .seed = 4U},
        {.body = CLOUDED(0.24F, 0.24F, 0.24F), .share = 0.10F, .size = 0.012F, .least = 0.3F, .levels = 3U, .elongation = 0.35F, .shell = 1.0F, .raggedness = 0.5F, .hurst = 0.7F, .ductility = 0.7F, .grading = 0.3F, .opacity = 0.55F, .seed = 3U}},
    .veins = {{.fractures = {LINED(CLOUDED(0.3F, 0.3F, 0.31F), DENSE(0.1F, 0.1F, 0.1F), 0.8F, BANDED(0.001F, 0.7F), .batter = 0.6F),
                  BRITTLE(0.012F, 0.15F), STRIKING(0.10F, 0.8F, 1.45F, 0.2F), CROSSING(3U, 0.25F), OPENED(0.2F, 0.0012F, 0.8F), ZONED(0.5F, 0.5F), .seed = 5U}},
        {.fractures = {LINED(CLOUDED(0.42F, 0.42F, 0.43F), DENSE(0.12F, 0.12F, 0.12F), 0.9F, BANDED(0.001F, 0.6F), .batter = 0.5F),
            BRITTLE(0.012F, 0.3F), STRIKING(0.14F, 1.2F, 0.2F, 0.2F), CROSSING(3U, 0.2F), OPENED(0.25F, 0.002F, 0.9F), ZONED(0.6F, 0.6F), .slip = 1.0F, .seed = 25U}},
        {.fractures = {CORED(CALCITE(0.7F, 0.7F, 0.69F), CALCITE(0.84F, 0.84F, 0.83F), CLOUDED(0.3F, 0.3F, 0.3F), 1.0F, 0.5F, BANDED(0.002F, 0.7F), .batter = 0.3F, .feathering = 0.5F),
            BRITTLE(0.035F, 0.25F), STRIKING(1.6F, 2.2F, 0.45F, 0.25F), DIVIDED(9U, 0.55F), OPENED(0.17F, 0.018F, 0.8F), ZONED(0.7F, 0.6F), .bias = 0.3F, .rounding = 0.02F, .seed = 45U}, .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}}}
};

PRESET material_veined material_veined_nero_saint_laurent = {
    POLISHED,
    .ground = {FOLIATED(0.4F, 0.01F, 0.3F), .matrix = DENSE(0.026F, 0.026F, 0.031F), .impurity = DENSE(0.06F, 0.05F, 0.048F), .share = 0.15F, CLOUDY(1.0F, 0.5F, 1.5F), .grain = {.size = 0.0006F, .elongation = 1.0F, .shade = 0.05F, .polish = 0.05F}, .seed = 3U},
    .veins = {{.fractures = {LIMONITE(0.66F, 0.38F, 0.15F, 0.35F, BANDED(0.001F, 0.9F), SEAMED(0.0006F, 0.95F), .batter = 0.4F, .feathering = 0.3F),
                  BRITTLE(0.02F, 0.3F), STRIKING(0.22F, 1.2F, 2.3F, 0.2F), CROSSING(3U, 0.35F), OPENED(0.36F, 0.0035F, 0.7F), ZONED(0.6F, 0.4F), .seed = 11U}},
        {.fractures = {LIMONITE(0.66F, 0.38F, 0.15F, 0.35F, BANDED(0.001F, 0.9F), SEAMED(0.0006F, 0.95F), .batter = 0.4F, .feathering = 0.3F),
            BRITTLE(0.02F, 0.35F), STRIKING(0.28F, 1.6F, 0.6F, 0.2F), CROSSING(3U, 0.35F), OPENED(0.49F, 0.0045F, 0.7F), ZONED(0.6F, 0.4F), .seed = 21U}},
        {.fractures = {LIMONITE(0.72F, 0.44F, 0.2F, 0.4F, BANDED(0.0018F, 1.1F), SEAMED(0.001F, 1.1F), .batter = 0.3F, .feathering = 1.0F),
            BRITTLE(0.04F, 0.35F), STRIKING(1.0F, 2.4F, 2.35F, 0.2F), DIVIDED(8U, 0.45F), OPENED(0.55F, 0.024F, 0.8F), ZONED(0.6F, 0.6F), .bias = 0.4F, .rounding = 0.04F, .seed = 31U}, .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}}}
};

PRESET material_veined material_veined_portoro = {
    POLISHED, FLOWED(0.1F, 0.03F, 0.8F, 0.9F, 0.25F, 1.0F),
    .ground = {FOLIATED(0.1F, 0.01F, 1.2F), .matrix = DENSE(0.0045F, 0.0055F, 0.0075F), .impurity = DENSE(0.035F, 0.036F, 0.036F), .share = 0.12F, CLOUDY(1.2F, 0.3F, 3.0F), .variety = 0.5F, .grain = {.size = 0.0006F, .elongation = 1.0F, .shade = 0.05F, .polish = 0.05F}, .seed = 3U},
    .veins = {{.fractures = {CORED(STAINED(0.42F, 0.24F, 0.09F), CALCITE(0.42F, 0.38F, 0.34F), STAINED(0.34F, 0.2F, 0.08F), 1.0F, 0.6F, BANDED(0.003F, 0.7F), SEAMED(0.0012F, 0.95F), .batter = 0.2F, .feathering = 0.5F),
                  DUCTILE(0.025F, 0.14F), STRIKING(0.2F, 0.42F, 0.1F, 0.2F), DIVIDED(8U, 0.4F), OPENED(0.55F, 0.022F, 0.9F), ZONED(0.5F, 1.4F), .bias = 0.4F, .healing = 0.5F, .rounding = 0.16F, .seed = 5U}, .carried = 1U, .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}},
        {.fractures = {LINED(CALCITE(0.5F, 0.5F, 0.48F), DENSE(0.15F, 0.15F, 0.15F), 0.9F, BANDED(0.001F, 0.5F), .batter = 0.5F),
            BRITTLE(0.012F, 0.2F), STRIKING(0.4F, 1.6F, 1.35F, 0.2F), CROSSING(2U, 0.3F), OPENED(0.25F, 0.0022F, 0.7F), ZONED(0.6F, 0.6F), .seed = 9U}}}
};

// --- [COLORED]

PRESET material_veined material_veined_crema_marfil = {
    .slabs = {.kerf = 0.024F},
    .ground = {.matrix = {.color = {0.68F, 0.58F, 0.445F}, .free_path = {3.0e-4F, 2.4e-4F, 1.7e-4F}, .scattering = 1.0F, .roughness = 0.03F, .ior = 1.58F},
        .impurity = {.color = {0.5F, 0.39F, 0.265F}, .free_path = {1.5e-4F, 1.2e-4F, 8.0e-5F}, .scattering = 1.0F, .roughness = 0.04F, .ior = 1.58F},
        .share = 0.2F, .clouding = 0.9F, .cloud = 0.12F, .stretch = 1.4F, .clarity = 0.0015F, .grain = {.size = 0.0003F, .elongation = 1.0F, .shade = 0.04F, .polish = 0.03F}, .seed = 6U},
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
    .finish = {.roughness = 0.08F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}
};

PRESET material_veined material_veined_emperador = {
    POLISHED,
    .ground = {FOLIATED(0.5F, 0.01F, 0.3F), .matrix = DENSE(0.032F, 0.021F, 0.013F), .impurity = DENSE(0.13F, 0.085F, 0.05F), .share = 0.16F, CLOUDY(1.35F, 0.25F, 1.2F), .variety = 0.45F, .grain = {.size = 0.001F, .elongation = 1.0F, .shade = 0.1F, .polish = 0.05F}, .seed = 3U},
    .veins = {{.fractures = {LINED(CLOUDED(0.2F, 0.14F, 0.08F), DENSE(0.09F, 0.055F, 0.03F), 0.8F, BANDED(0.001F, 0.7F), .batter = 0.6F),
                  BRITTLE(0.01F, 0.1F), STRIKING(0.10F, 0.5F, 0.7F, 0.2F), CROSSING(3U, 0.45F), OPENED(0.25F, 0.0014F, 0.8F), ZONED(0.4F, 0.9F), .seed = 5U}},
        {.fractures = {LINED(CLOUDED(0.36F, 0.29F, 0.2F), DENSE(0.14F, 0.09F, 0.05F), 0.9F, BANDED(0.001F, 0.6F), .batter = 0.4F),
            BRITTLE(0.012F, 0.25F), STRIKING(0.2F, 1.0F, 2.4F, 0.2F), CROSSING(3U, 0.4F), OPENED(0.3F, 0.0028F, 0.8F), ZONED(0.6F, 0.6F), .slip = 1.0F, .seed = 21U}},
        {.fractures = {CORED(CLOUDED(0.42F, 0.35F, 0.26F), CALCITE(0.62F, 0.56F, 0.48F), DENSE(0.18F, 0.12F, 0.07F), 0.95F, 0.5F, BANDED(0.0025F, 0.8F), .batter = 0.2F, .feathering = 0.7F),
            BRITTLE(0.04F, 0.2F), STRIKING(0.8F, 1.3F, 0.5F, 0.2F), DIVIDED(11U, 0.7F), OPENED(0.32F, 0.03F, 0.9F), ZONED(0.6F, 1.8F), .rounding = 0.1F, .rotation = 0.2F, .seed = 33U}, .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}}}
};

PRESET material_veined material_veined_verde_guatemala = {
    POLISHED,
    .ground = {FOLIATED(-4.2831853F, 0.01F, 0.5F), .matrix = {.color = {0.042F, 0.105F, 0.057F}, .free_path = {1.0e-4F, 2.0e-4F, 1.0e-4F}, .scattering = 0.4F, .ior = 1.56F}, .impurity = DENSE(0.014F, 0.034F, 0.019F), .share = 0.4F, CLOUDY(1.35F, 0.3F, 1.8F), .variety = 0.45F, .grain = {.size = 0.0009F, .elongation = 1.0F, .shade = 0.06F, .polish = 0.05F}, .seed = 2U},
    .veins = {{.fractures = {LINED(CLOUDED(0.13F, 0.26F, 0.14F), DENSE(0.012F, 0.024F, 0.013F), 0.7F, BANDED(0.001F, 0.7F), .clarity = 0.006F, .batter = 0.7F),
                  BRITTLE(0.015F, 0.3F), STRIKING(0.2F, 1.1F, 1.7F, 0.9F), CROSSING(2U, 0.45F), OPENED(0.36F, 0.0035F, 0.7F), ZONED(0.6F, 0.4F), .seed = 15U}},
        {.fractures = {CORED(CLOUDED(0.15F, 0.29F, 0.16F), CLOUDED(0.34F, 0.48F, 0.32F), DENSE(0.012F, 0.024F, 0.013F), 0.8F, 0.35F, BANDED(0.0015F, 0.8F), SEAMED(0.0007F, 0.95F), .clarity = 0.015F, .batter = 0.9F, .feathering = 0.8F),
            DUCTILE(0.03F, 0.4F), STRIKING(0.45F, 1.4F, 2.0F, 1.0F), DIVIDED(9U, 0.4F), OPENED(0.55F, 0.01F, 0.8F), ZONED(0.6F, 0.3F), .bias = 0.5F, .rounding = 0.01F, .slip = 3.0F, .seed = 5U}},
        {.fractures = {CORED(DENSE(0.012F, 0.01F, 0.006F), DENSE(0.06F, 0.028F, 0.012F), DENSE(0.006F, 0.007F, 0.005F), 0.95F, 0.35F, BANDED(0.0012F, 0.8F), SEAMED(0.0006F, 0.95F), ALTERED(0.3F, 0.3F, 0.27F, 0.8F, 0.008F), .batter = 0.6F),
            BRITTLE(0.014F, 0.4F), STRIKING(0.35F, 1.8F, 0.6F, 0.2F), CROSSING(2U, 0.5F), OPENED(0.42F, 0.006F, 0.6F), ZONED(0.6F, 0.3F), .slip = 2.0F, .seed = 35U}}}
};

PRESET material_veined material_veined_rosso_levanto = {
    POLISHED,
    .ground = {FOLIATED(0.9F, 0.01F, 0.5F), .matrix = DENSE(0.072F, 0.022F, 0.026F), .impurity = DENSE(0.013F, 0.013F, 0.012F), .share = 0.3F, CLOUDY(1.0F, 0.3F, 1.4F), .variety = 1.0F, .grain = {.size = 0.001F, .elongation = 1.0F, .shade = 0.1F, .polish = 0.05F}, .seed = 3U},
    .veins = {{.fractures = {CORED(CLOUDED(0.22F, 0.1F, 0.09F), CALCITE(0.42F, 0.32F, 0.28F), DENSE(0.035F, 0.02F, 0.018F), 0.95F, 0.35F, BANDED(0.003F, 1.0F), SEAMED(0.0016F, 0.95F), .batter = 0.15F, .feathering = 0.8F),
                  BRITTLE(0.03F, 0.18F), STRIKING(0.45F, 0.75F, 0.9F, 0.2F), DIVIDED(9U, 0.7F), OPENED(0.75F, 0.035F, 0.8F), ZONED(0.5F, 0.9F), .rounding = 0.1F, .rotation = 0.5F, .seed = 5U}, .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}},
        {.fractures = {CORED(CALCITE(0.52F, 0.5F, 0.46F), CALCITE(0.7F, 0.74F, 0.71F), CLOUDED(0.2F, 0.12F, 0.11F), 0.95F, 0.4F, BANDED(0.0012F, 0.7F), .batter = 0.4F, .feathering = 0.4F),
            BRITTLE(0.014F, 0.12F), STRIKING(0.35F, 0.7F, 2.2F, 0.2F), DIVIDED(11U, 0.8F), OPENED(0.42F, 0.0045F, 0.8F), ZONED(0.5F, 1.0F), .rounding = 0.05F, .seed = 17U}},
        {.fractures = {CORED(CALCITE(0.7F, 0.73F, 0.7F), CALCITE(0.8F, 0.83F, 0.81F), CLOUDED(0.3F, 0.24F, 0.22F), 1.0F, 0.5F, BANDED(0.002F, 0.6F), .batter = 0.2F, .feathering = 0.7F),
            BRITTLE(0.04F, 0.2F), STRIKING(1.3F, 1.9F, 0.75F, 0.2F), DIVIDED(8U, 0.6F), OPENED(0.3F, 0.022F, 0.8F), ZONED(0.6F, 0.8F), .rounding = 0.03F, .seed = 27U}, .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}}}
};

PRESET material_veined material_veined_breccia = {
    POLISHED, FLOWED(1.2F, 0.03F, 0.8F, 1.0F, 0.3F, 0.7F),
    .ground = {FOLIATED(0.8F, 0.006F, 0.9F), .matrix = CALCITE(0.6F, 0.52F, 0.42F), .impurity = CLOUDED(0.33F, 0.2F, 0.14F), .share = 0.22F, CLOUDY(0.85F, 0.2F, 2.0F), .variety = 0.8F, .grain = {.size = 0.0008F, .elongation = 1.0F, .shade = 0.05F, .polish = 0.05F}, .seed = 3U},
    .veins = {{.fractures = {HEMATITE(BANDED(0.002F, 0.9F), SEAMED(0.0008F, 0.95F), .batter = 0.15F, .feathering = 0.4F),
                  BRITTLE(0.006F, 0.03F), STRIKING(0.045F, 0.08F, 1.2F, 0.25F), DIVIDED(7U, 0.7F), OPENED(0.6F, 0.006F, 0.8F), ZONED(0.2F, 1.2F), .rounding = 0.1F, .rotation = 1.2F, .seed = 9U}, .carried = 1U},
        {.fractures = {HEMATITE(BANDED(0.002F, 0.9F), SEAMED(0.0008F, 0.95F), .batter = 0.15F, .feathering = 0.4F),
            BRITTLE(0.015F, 0.07F), STRIKING(0.14F, 0.24F, 1.2F, 0.25F), DIVIDED(6U, 0.7F), OPENED(0.75F, 0.02F, 0.8F), ZONED(0.35F, 0.8F), .rounding = 0.1F, .rotation = 1.0F, .seed = 13U}, .carried = 1U, .grain = {.size = 0.002F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}},
        {.fractures = {HEMATITE(BANDED(0.004F, 1.0F), SEAMED(0.0012F, 0.95F), .batter = 0.1F, .feathering = 0.5F),
            BRITTLE(0.05F, 0.2F), STRIKING(0.55F, 0.95F, 1.2F, 0.25F), DIVIDED(6U, 0.7F), OPENED(0.85F, 0.11F, 0.7F), ZONED(0.6F, 0.6F), .rounding = 0.12F, .rotation = 0.9F, .seed = 5U}, .carried = 1U, .grain = {.size = 0.0035F, .elongation = 1.0F, .shade = 0.12F, .polish = 0.08F}},
        {.fractures = {LINED(CALCITE(0.62F, 0.55F, 0.47F), CLOUDED(0.3F, 0.18F, 0.15F), 0.85F, BANDED(0.001F, 0.5F), .batter = 0.5F),
            BRITTLE(0.012F, 0.2F), STRIKING(0.4F, 1.4F, 0.4F, 0.2F), CROSSING(2U, 0.45F), OPENED(0.16F, 0.0022F, 0.7F), ZONED(0.6F, 0.6F), .seed = 23U}}}
};

#undef CALCITE
#undef CLOUDED
#undef STAINED
#undef DENSE
#undef BRITTLE
#undef DUCTILE
#undef STRIKING
#undef DIVIDED
#undef CROSSING
#undef OPENED
#undef ZONED
#undef SEAMED
#undef ALTERED
#undef BANDED
#undef FOLIATED
#undef FLOWED
#undef POLISHED
#undef CLOUDY
#undef FINE
#undef LINED
#undef CORED
#undef LIMONITE
#undef HEMATITE
