#pragma once

#include "../structure/flow.h"
#include "finish.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_vein_generations = 5, material_fleck_kinds = 2, material_fleck_levels = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_ground {
    material_layering foliation MEANING("Layers that carry the impurity");
    material_constituent matrix MEANING("Mineral of the body");
    material_constituent impurity MEANING("Mineral dispersed in it");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share of the impurity");
    float clouding PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of that share between clouds");
    float cloud PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Size of the largest cloud");
    float stretch PARAMETER(parameter_unit_one, 1.0F, 40.0F, "Length of a cloud along the layers over its thickness");
    float variety PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of that share between fragments");
    float straining PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Impurity gathered at unit strain over that of the resting rock");
    float grain PARAMETER(parameter_unit_meter, 0.00005F, 0.02F, "Size of a crystal");
    float sparkle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of tone between crystals");
    uint32_t seed MEANING("Draw of the block");
#ifdef __METAL_VERSION__
    auto mineral(const struct Surface_location at, const uint element, const float strain) const -> material_constituent;
#endif
    STAGE
} material_ground;

typedef struct material_flecks {
    material_constituent body MEANING("Mineral of a fleck, or the wall of a shell");
    float share PARAMETER(parameter_unit_one, 0.0F, 0.6F, "Share of the rock that lies within flecks");
    float size PARAMETER(parameter_unit_meter, 0.00001F, 0.5F, "Length of the largest fleck");
    float least PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Smallest length over largest within one generation");
    uint32_t levels PARAMETER(parameter_unit_one, 0, material_fleck_levels, "Generations, each half as long as the one before");
    float elongation PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Breadth over length");
    float shell PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the breadth the wall takes, 1 for a solid fleck");
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Wander of the outline over the length");
    float grading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the length over which the edge fades into the rock");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the host color a fleck hides");
    uint32_t seed MEANING("Draw of the block");
#ifdef __METAL_VERSION__
    auto cover(const struct Surface_location at) const -> float;
#endif
    STAGE
} material_flecks;

typedef struct material_veined {
    material_slabs slabs;
    material_flow flow MEANING("Motion of the rock");
    material_ground ground;
    material_flecks flecks[material_fleck_kinds];
    material_fractures veins[material_vein_generations];
    material_stone_finish finish;
    uint32_t carried PARAMETER(parameter_unit_one, 0, material_vein_generations, "Vein generations, from the oldest, that opened before the rock moved");
    STAGE
} material_veined;

#ifdef __METAL_VERSION__

#include "../../shading/strewing.h"

struct Fleck_cover {
    Dual<2> edge;
    float share;
};

struct Overlay {
    float4 color;
    float4 radius;
    float2 optics;
    float gloss;
    float hidden;
    float covered;
    float3 kept;
    Dual<2> rise;

    auto over(const material_constituent below, const float share, const float opacity = 1.0F) const -> Overlay {
        const float colored = (1.0F - hidden) * share * opacity;
        const float glossed = (1.0F - covered) * share;
        const float squared = below.roughness * below.roughness;
        return {color + colored * float4(below.color.rgb * kept, 1.0F), radius + colored * below.radius, optics + float2(glossed * below.ior, colored * below.metalness), gloss + glossed * squared * squared, hidden + colored, covered + glossed, kept, rise};
    }

    auto tinted(const float3 tint, const Dual<2> relief) const -> Overlay { return {color, radius, optics, gloss, hidden, covered, kept * tint, rise + relief}; }

    auto open() const -> bool { return metal::min(hidden, covered) < 1.0F - least_share; }

    auto constituent() const -> material_constituent { return {color, radius, metal::sqrt(metal::sqrt(gloss)), optics.x, optics.y, 0.0F}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_ground::mineral(const Surface_location at, const uint element, const float strain) const -> material_constituent {
    const Layered layers = foliation(at);
    const float blur = at.footprint();
    const float3 place = float3(layers.point.depth.value, layers.point.along.value / stretch, layers.point.strike.value / stretch);
    const float cloudy = wander<5U>(place, cloud, 0.6F, 1.0F, blur, branch(seed, 1U)).shift.x * metal::rsqrt(wander_variance);
    const float own = normal_quantile(unit_draws(pcg(uint4(element, seed, 0U, 0U))).x);
    const float crystal = sparkle > 0.0F ? sparkle * wander<2U>(at.point, grain, 1.0F, 0.0F, blur, branch(seed, 2U)).shift.x : 0.0F;
    const float load = share * layers.grade.x * (1.0F + straining * strain) * lognormal(clouding, cloudy) * lognormal(variety, own) + crystal;
    return mingled(matrix, impurity, 1.0F - metal::exp(-metal::max(load, 0.0F)));
}

inline auto material_ground::operator()(const Surface_state held) const -> Surface_state {
    return held.with<&Surface_state::surface, &Surface_state::constituent>(surfaced(mineral(held.stock, held.element, 0.0F), held.surface), 0U);
}

inline auto material_flecks::cover(const Surface_location at) const -> float {
    const float solid = 1.0F - (1.0F - shell) * (1.0F - shell) * (1.0F - shell);
    const auto painted = [&](const Fleck_cover held, const Strewn<3> fleck) {
        const auto turn = turned(safe_normalize(2.0F * fleck.draw.yzw - 1.0F), math_tau * unit_draws(fleck.words).x);
        const Dual<2> outer = (length(turn * fleck.local * float3(1.0F, float2(1.0F / elongation))) - 1.0F) * (elongation * fleck.radius);
        return Fleck_cover{min(held.edge, shell < 1.0F ? max(outer, -(outer + shell * elongation * fleck.radius)) : outer), held.share};
    };
    const auto merged = [&](const Fleck_cover held, const Fleck_cover drawn, const Strewn_level level) {
        const float ragged = raggedness > 0.0F && drawn.edge.value < level.size ? raggedness * level.size * wander<4U>(at.point, level.size, 0.7F, 0.7F, at.footprint(), branch(seed, 2U)).shift.x : 0.0F;
        const float seen = drawn.edge.value < INFINITY ? coverage(drawn.edge + ragged, grading * level.size).value : 0.0F;
        return Fleck_cover{held.edge, held.share + (1.0F - held.share) * metal::mix(level.share * solid * elongation * elongation, seen, level.seen)};
    };
    return strewn<3>({.share = share, .size = size, .least = least, .levels = levels}, at, seed, Fleck_cover{Dual<2>(INFINITY), 0.0F}, painted, merged).share;
}

inline auto material_flecks::operator()(const Surface_state held) const -> Surface_state { return held.replaced(surfaced(body, held.surface), cover(held.stock) * opacity, 1U); }

inline auto material_veined::operator()(const Surface_state held) const -> Surface_state {
    struct Descent {
        Overlay above;
        Surface_location stock;
        uint element;
        float strain;
    };
    const Surface_state sawn = slabs(held);
    const auto unmoved = [&](const Descent at) {
        const Flowed before = flow.undone(at.stock);
        return Descent{at.above, before.stock, at.element, before.strain};
    };
    const Descent top{{float4(0.0F), float4(0.0F), float2(0.0F), 0.0F, 0.0F, 0.0F, float3(1.0F), Dual<2>(0.0F)}, sawn.stock, sawn.element, 0.0F};
    const Descent rock = fold(Steps<material_vein_generations>(), top, [&](const uint age, const Descent younger) {
        const uint index = uint(material_vein_generations) - 1U - age;
        const material_fractures set = veins[index];
        const Descent at = index + 1U == carried ? unmoved(younger) : younger;
        const auto crossed = [&] {
            const Fractured found = fractures(set, at.stock);
            const Filled vein = filled(set, found);
            const Overlay laid = at.above.over(set.filling.margin, vein.margin.value).over(vein.body, vein.share.value, set.filling.opacity).tinted(vein.kept, vein.rise);
            return Descent{laid, found.stock, set.divisions > 0U ? found.piece : at.element, at.strain};
        };
        return set.divisions + set.sheets > 0U ? crossed() : at;
    }, [](const Descent at) { return at.above.open(); });
    const auto grounded = [&] {
        const Descent at = carried == 0U ? unmoved(rock) : rock;
        const Overlay flecked = fold(Steps<material_fleck_kinds>(), at.above, [&](const uint index, const Overlay above) {
            const material_flecks kind = flecks[index];
            return kind.share > 0.0F ? above.over(kind.body, kind.cover(at.stock), kind.opacity) : above;
        });
        return flecked.over(ground.mineral(at.stock, at.element, at.strain), 1.0F);
    };
    const Overlay whole = rock.above.open() ? grounded() : rock.above;
    const uint kind = uint(rock.above.hidden > 0.5F);
    return sawn.with<&Surface_state::surface, &Surface_state::constituent>(surfaced(whole.constituent(), held.surface), kind).raised(whole.rise) >> finish;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

#define CALCITE(red, green, blue) {.color = {red, green, blue, 1.0F}, .radius = {4.6e-4F, 3.8e-4F, 3.3e-4F, 1.0F}, .ior = 1.6F}
#define CLOUDED(red, green, blue) {.color = {red, green, blue, 1.0F}, .radius = {1.5e-4F, 1.5e-4F, 1.5e-4F, 1.0F}, .roughness = 0.03F, .ior = 1.6F}
#define STAINED(red, green, blue) {.color = {red, green, blue, 1.0F}, .radius = {2.0e-4F, 1.2e-4F, 0.6e-4F, 1.0F}, .roughness = 0.03F, .ior = 1.6F}
#define DENSE(red, green, blue) {.color = {red, green, blue, 1.0F}, .roughness = 0.03F, .ior = 1.57F}
#define BRITTLE(stray, wavelength) .walls = {.amplitude = stray, .reach = wavelength, .hurst = 0.8F, .ductility = 0.3F}
#define DUCTILE(stray, wavelength) .walls = {.amplitude = stray, .reach = wavelength, .hurst = 0.85F, .ductility = 0.9F}
#define STRIKING(across, along, strike, lean) .spacing = {across, along, 0.85F * (along)}, .orientation = {strike, lean, 0.0F}
#define DIVIDED(times, swing) .divisions = times, .division = 0.94F, .turn = swing, .spread = 0.8F, .bend = 0.35F, .scaling = 0.8F, .taper = 0.5F
#define CROSSING(times, swing) .sheets = times, .ratio = 0.55F, .turn = swing, .spread = 0.9F, .bend = 0.15F, .scaling = 0.6F, .taper = 0.5F, .step = 0.004F, .segment = 0.15F, .branches = 1U, .branch_angle = 0.4F, .branch_length = 0.4F
#define OPENED(portion, width, variation) .share = portion, .aperture = width, .aperture_spread = variation
#define ZONED(distance, contrast) .zone = distance, .zoning = contrast
#define SEAMED(width, variation) .margin_width = width, .margin_spread = variation
#define ALTERED(red, green, blue, strength, distance) .alteration = {red, green, blue, strength}, .alteration_reach = distance, .alteration_spread = 0.6F
#define BANDED(width, contrast) .band = width, .banding = contrast
#define FOLIATED(strike, layer, deviation) .foliation = {.beds = {.thickness = 1.0F}, .laminae = {.contrast = {deviation}, .coherence = {0.3F}, .thickness = layer, .variation = 0.9F, .correlation = 0.3F, .extent = 25.0F, .pinching = 1.1F, .gradation = 0.5F, .doublings = 5U}, .inclination = 1.27F, .azimuth = (strike) + 1.5708F}
#define FLOWED(strike, rise, length, distance, breadth, travel) .flow = {.folds = {{.amplitude = rise, .wavelength = length, .hinge = 1.5F * (length), .persistence = length, .roughness = 0.35F, .octaves = 2U}}, .shear = {.spacing = distance, .width = breadth, .spread = 0.4F, .strain = travel, .scatter = 0.8F}, .orientation = {strike, 0.3F, 0.0F}, .seed = 1U}
#define POLISHED .slabs = {.kerf = 0.024F}, .finish = {.roughness = 0.08F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F}

// --- [WHITE]

PRESET material_veined material_veined_carrara = {
    POLISHED, FLOWED(0.95F, 0.03F, 0.45F, 0.3F, 0.1F, 1.7F), .carried = 2U,
    .ground = {FOLIATED(0.95F, 0.004F, 0.5F), .matrix = CALCITE(0.78F, 0.775F, 0.76F), .impurity = CLOUDED(0.19F, 0.2F, 0.22F), .share = 0.11F, .clouding = 0.55F, .cloud = 0.6F, .stretch = 2.0F, .straining = 0.6F, .grain = 0.0007F, .sparkle = 0.05F, .seed = 2U},
    .flecks = {{.body = CLOUDED(0.2F, 0.21F, 0.23F), .share = 0.03F, .size = 0.008F, .least = 0.3F, .levels = 3U, .elongation = 0.45F, .shell = 1.0F, .raggedness = 0.8F, .grading = 0.5F, .opacity = 0.6F, .seed = 3U},
        {.body = STAINED(0.62F, 0.46F, 0.2F), .share = 0.0006F, .size = 0.003F, .least = 0.4F, .levels = 1U, .elongation = 0.7F, .shell = 1.0F, .raggedness = 0.6F, .grading = 0.4F, .opacity = 0.7F, .seed = 4U}},
    .veins = {{.filling = {.body = CLOUDED(0.36F, 0.37F, 0.4F), .margin = CLOUDED(0.2F, 0.21F, 0.23F), .opacity = 0.4F, BANDED(0.0008F, 0.4F), SEAMED(0.0002F, 0.6F), ALTERED(0.55F, 0.57F, 0.61F, 0.7F, 0.002F), .batter = 1.0F},
                  DUCTILE(0.007F, 0.06F), STRIKING(0.11F, 0.36F, 0.95F, 0.3F), DIVIDED(12U, 0.45F), OPENED(0.34F, 0.0022F, 0.7F), ZONED(0.3F, 1.5F), .bias = 0.5F, .rounding = 0.04F, .seed = 6U},
        {.filling = {.body = CLOUDED(0.33F, 0.34F, 0.37F), .margin = CLOUDED(0.17F, 0.18F, 0.2F), .opacity = 0.45F, BANDED(0.0015F, 0.6F), SEAMED(0.0003F, 0.7F), ALTERED(0.5F, 0.51F, 0.55F, 0.75F, 0.006F), .batter = 1.0F, .feathering = 0.6F},
            DUCTILE(0.012F, 0.12F), STRIKING(0.24F, 0.95F, 0.95F, 0.3F), DIVIDED(12U, 0.3F), OPENED(0.36F, 0.007F, 0.8F), ZONED(0.4F, 1.0F), .bias = 0.7F, .rounding = 0.05F, .seed = 5U}}
};

PRESET material_veined material_veined_statuario = {
    POLISHED, FLOWED(0.62F, 0.05F, 1.2F, 1.1F, 0.25F, 2.6F), .carried = 2U,
    .ground = {FOLIATED(0.62F, 0.006F, 0.5F), .matrix = CALCITE(0.88F, 0.885F, 0.88F), .impurity = CLOUDED(0.4F, 0.44F, 0.46F), .share = 0.035F, .clouding = 0.7F, .cloud = 0.8F, .stretch = 2.5F, .straining = 0.8F, .grain = 0.0007F, .sparkle = 0.03F, .seed = 2U},
    .veins = {{.filling = {.body = CLOUDED(0.42F, 0.47F, 0.49F), .margin = CLOUDED(0.2F, 0.24F, 0.25F), .opacity = 0.7F, BANDED(0.002F, 0.5F), SEAMED(0.0005F, 0.8F), ALTERED(0.7F, 0.74F, 0.76F, 0.7F, 0.005F), .batter = 0.9F, .feathering = 0.6F},
                  DUCTILE(0.03F, 0.3F), STRIKING(0.7F, 2.4F, 0.62F, 0.3F), DIVIDED(11U, 0.3F), OPENED(0.32F, 0.009F, 0.8F), ZONED(0.6F, 0.8F), .bias = 0.8F, .rounding = 0.05F, .seed = 8U},
        {.filling = {.body = CLOUDED(0.3F, 0.37F, 0.39F), .core = CLOUDED(0.46F, 0.53F, 0.54F), .margin = DENSE(0.12F, 0.16F, 0.17F), .opacity = 0.95F, .core_share = 0.6F, BANDED(0.006F, 0.5F), SEAMED(0.0014F, 0.8F), ALTERED(0.62F, 0.68F, 0.7F, 0.7F, 0.012F), .batter = 0.1F, .feathering = 0.5F},
            DUCTILE(0.06F, 0.5F), STRIKING(1.5F, 3.6F, 0.8F, 0.3F), DIVIDED(6U, 0.35F), OPENED(0.3F, 0.12F, 0.6F), ZONED(0.9F, 0.3F), .bias = 0.8F, .rounding = 0.1F, .seed = 7U}}
};

PRESET material_veined material_veined_calacatta_gold = {
    POLISHED, FLOWED(0.52F, 0.05F, 1.1F, 0.8F, 0.24F, 2.6F), .carried = 3U,
    .ground = {FOLIATED(0.52F, 0.004F, 0.9F), .matrix = CALCITE(0.86F, 0.85F, 0.8F), .impurity = STAINED(0.6F, 0.47F, 0.27F), .share = 0.12F, .clouding = 0.8F, .cloud = 0.9F, .stretch = 3.0F, .variety = 0.7F, .straining = 0.9F, .grain = 0.0007F, .sparkle = 0.03F, .seed = 2U},
    .veins = {{.filling = {.body = STAINED(0.62F, 0.5F, 0.33F), .core = STAINED(0.8F, 0.7F, 0.52F), .margin = CLOUDED(0.3F, 0.25F, 0.19F), .opacity = 0.9F, .core_share = 0.6F, BANDED(0.007F, 0.6F), SEAMED(0.0007F, 0.9F), ALTERED(0.88F, 0.82F, 0.72F, 0.6F, 0.02F), .batter = 0.3F, .feathering = 0.8F},
                  DUCTILE(0.045F, 0.5F), STRIKING(0.75F, 3.4F, 0.52F, 0.25F), DIVIDED(9U, 0.22F), OPENED(0.6F, 0.11F, 0.6F), ZONED(0.7F, 0.4F), .bias = 0.85F, .rounding = 0.1F, .seed = 5U},
        {.filling = {.body = CLOUDED(0.5F, 0.48F, 0.43F), .margin = CLOUDED(0.24F, 0.21F, 0.17F), .opacity = 0.6F, BANDED(0.002F, 0.6F), SEAMED(0.0007F, 0.9F), ALTERED(0.72F, 0.7F, 0.65F, 0.7F, 0.006F), .batter = 0.9F, .feathering = 0.8F},
            DUCTILE(0.03F, 0.25F), STRIKING(0.5F, 2.2F, 0.55F, 0.35F), DIVIDED(12U, 0.32F), OPENED(0.5F, 0.012F, 0.8F), ZONED(0.5F, 0.7F), .bias = 0.75F, .rounding = 0.05F, .seed = 15U},
        {.filling = {.body = DENSE(0.3F, 0.19F, 0.09F), .margin = DENSE(0.16F, 0.1F, 0.05F), .opacity = 0.7F, BANDED(0.001F, 0.6F), .batter = 0.6F},
            BRITTLE(0.02F, 0.2F), STRIKING(0.9F, 1.8F, 0.75F, 0.3F), DIVIDED(12U, 0.5F), OPENED(0.18F, 0.0016F, 0.9F), ZONED(0.6F, 1.6F), .rounding = 0.02F, .seed = 25U}}
};

PRESET material_veined material_veined_calacatta_viola = {
    POLISHED, FLOWED(1.15F, 0.06F, 1.0F, 1.3F, 0.3F, 1.4F), .carried = 2U,
    .ground = {FOLIATED(1.15F, 0.006F, 0.5F), .matrix = CALCITE(0.84F, 0.835F, 0.83F), .impurity = STAINED(0.55F, 0.38F, 0.4F), .share = 0.045F, .clouding = 0.8F, .cloud = 0.6F, .stretch = 1.6F, .straining = 0.6F, .grain = 0.0007F, .sparkle = 0.03F, .seed = 2U},
    .veins = {{.filling = {.body = STAINED(0.52F, 0.2F, 0.24F), .core = CALCITE(0.75F, 0.55F, 0.57F), .margin = DENSE(0.25F, 0.04F, 0.06F), .opacity = 0.8F, .core_share = 0.5F, BANDED(0.002F, 0.8F), SEAMED(0.0009F, 0.9F), ALTERED(0.8F, 0.42F, 0.46F, 0.7F, 0.018F), .batter = 0.5F, .feathering = 0.8F},
                  BRITTLE(0.03F, 0.2F), STRIKING(0.7F, 1.4F, 1.0F, 0.3F), DIVIDED(12U, 0.6F), OPENED(0.28F, 0.014F, 1.0F), ZONED(0.8F, 1.8F), .rounding = 0.1F, .seed = 12U},
        {.filling = {.body = CLOUDED(0.46F, 0.42F, 0.46F), .core = CLOUDED(0.62F, 0.58F, 0.62F), .margin = DENSE(0.13F, 0.06F, 0.075F), .opacity = 0.95F, .core_share = 0.45F, BANDED(0.005F, 0.7F), SEAMED(0.002F, 0.8F), ALTERED(0.74F, 0.62F, 0.66F, 0.7F, 0.012F), .batter = 0.1F, .feathering = 0.5F},
            DUCTILE(0.05F, 0.35F), STRIKING(0.75F, 1.7F, 1.15F, 0.25F), DIVIDED(9U, 0.45F), OPENED(0.7F, 0.055F, 0.8F), ZONED(0.6F, 0.4F), .bias = 0.6F, .rounding = 0.12F, .seed = 5U}}
};

PRESET material_veined material_veined_arabescato = {
    POLISHED, FLOWED(1.05F, 0.05F, 0.9F, 0.9F, 0.3F, 1.2F), .carried = 1U,
    .ground = {FOLIATED(1.05F, 0.006F, 0.4F), .matrix = CALCITE(0.86F, 0.845F, 0.79F), .impurity = CLOUDED(0.35F, 0.34F, 0.3F), .share = 0.03F, .clouding = 0.5F, .cloud = 0.4F, .stretch = 2.0F, .straining = 0.5F, .grain = 0.0007F, .sparkle = 0.03F, .seed = 2U},
    .veins = {{.filling = {.body = CLOUDED(0.42F, 0.42F, 0.38F), .core = CLOUDED(0.62F, 0.61F, 0.55F), .margin = DENSE(0.07F, 0.075F, 0.075F), .opacity = 0.9F, .core_share = 0.4F, BANDED(0.003F, 0.9F), SEAMED(0.0022F, 0.6F), ALTERED(0.62F, 0.62F, 0.58F, 0.7F, 0.006F), .batter = 0.3F, .feathering = 0.8F},
        DUCTILE(0.03F, 0.18F), STRIKING(0.34F, 0.75F, 1.05F, 0.25F), DIVIDED(10U, 0.45F), OPENED(0.95F, 0.022F, 0.7F), ZONED(0.5F, 0.6F), .bias = 0.55F, .healing = 0.6F, .rounding = 0.16F, .rotation = 0.05F, .seed = 5U}}
};

// --- [BLACK]

PRESET material_veined material_veined_nero_marquina = {
    POLISHED,
    .ground = {FOLIATED(0.2F, 0.01F, 0.3F), .matrix = DENSE(0.016F, 0.016F, 0.017F), .impurity = DENSE(0.12F, 0.12F, 0.12F), .share = 0.12F, .clouding = 0.7F, .cloud = 0.10F, .stretch = 1.3F, .grain = 0.0012F, .sparkle = 0.12F, .seed = 2U},
    .flecks = {{.body = CLOUDED(0.5F, 0.49F, 0.47F), .share = 0.05F, .size = 0.030F, .least = 0.3F, .levels = 3U, .elongation = 0.5F, .shell = 0.35F, .raggedness = 0.25F, .grading = 0.08F, .opacity = 0.8F, .seed = 4U},
        {.body = CLOUDED(0.24F, 0.24F, 0.24F), .share = 0.10F, .size = 0.012F, .least = 0.3F, .levels = 3U, .elongation = 0.35F, .shell = 1.0F, .raggedness = 0.5F, .grading = 0.3F, .opacity = 0.55F, .seed = 3U}},
    .veins = {{.filling = {.body = CLOUDED(0.3F, 0.3F, 0.31F), .margin = DENSE(0.1F, 0.1F, 0.1F), .opacity = 0.8F, BANDED(0.001F, 0.7F), .batter = 0.6F},
                  BRITTLE(0.012F, 0.15F), STRIKING(0.10F, 0.8F, 1.45F, 0.2F), CROSSING(3U, 0.25F), OPENED(0.45F, 0.0012F, 0.8F), ZONED(0.5F, 0.5F), .seed = 5U},
        {.filling = {.body = CLOUDED(0.42F, 0.42F, 0.43F), .margin = DENSE(0.12F, 0.12F, 0.12F), .opacity = 0.9F, BANDED(0.001F, 0.6F), .batter = 0.5F},
            BRITTLE(0.012F, 0.3F), STRIKING(0.14F, 1.2F, 0.2F, 0.2F), CROSSING(3U, 0.2F), OPENED(0.5F, 0.002F, 0.9F), ZONED(0.6F, 0.6F), .slip = 1.0F, .seed = 25U},
        {.filling = {.body = CALCITE(0.7F, 0.7F, 0.69F), .core = CALCITE(0.84F, 0.84F, 0.83F), .margin = CLOUDED(0.3F, 0.3F, 0.3F), .opacity = 1.0F, .core_share = 0.5F, BANDED(0.002F, 0.7F), .batter = 0.3F, .feathering = 0.5F},
            BRITTLE(0.035F, 0.25F), STRIKING(1.6F, 2.2F, 0.45F, 0.25F), DIVIDED(9U, 0.55F), OPENED(0.17F, 0.018F, 0.8F), ZONED(0.7F, 0.6F), .bias = 0.3F, .rounding = 0.02F, .seed = 45U}}
};

PRESET material_veined material_veined_nero_saint_laurent = {
    POLISHED,
    .ground = {FOLIATED(0.4F, 0.01F, 0.3F), .matrix = DENSE(0.026F, 0.026F, 0.031F), .impurity = DENSE(0.06F, 0.05F, 0.048F), .share = 0.15F, .clouding = 0.6F, .cloud = 0.5F, .stretch = 1.5F, .grain = 0.0006F, .sparkle = 0.05F, .seed = 3U},
    .veins = {{.filling = {.body = STAINED(0.4F, 0.165F, 0.05F), .core = STAINED(0.66F, 0.38F, 0.15F), .margin = DENSE(0.1F, 0.038F, 0.015F), .opacity = 1.0F, .core_share = 0.35F, BANDED(0.001F, 0.9F), SEAMED(0.0006F, 0.6F), .batter = 0.4F, .feathering = 0.3F},
                  BRITTLE(0.02F, 0.3F), STRIKING(0.22F, 1.2F, 2.3F, 0.2F), CROSSING(3U, 0.35F), OPENED(0.6F, 0.0035F, 0.7F), ZONED(0.6F, 0.4F), .seed = 11U},
        {.filling = {.body = STAINED(0.4F, 0.165F, 0.05F), .core = STAINED(0.66F, 0.38F, 0.15F), .margin = DENSE(0.1F, 0.038F, 0.015F), .opacity = 1.0F, .core_share = 0.35F, BANDED(0.001F, 0.9F), SEAMED(0.0006F, 0.6F), .batter = 0.4F, .feathering = 0.3F},
            BRITTLE(0.02F, 0.35F), STRIKING(0.28F, 1.6F, 0.6F, 0.2F), CROSSING(3U, 0.35F), OPENED(0.7F, 0.0045F, 0.7F), ZONED(0.6F, 0.4F), .seed = 21U},
        {.filling = {.body = STAINED(0.4F, 0.165F, 0.05F), .core = STAINED(0.72F, 0.44F, 0.2F), .margin = DENSE(0.1F, 0.038F, 0.015F), .opacity = 1.0F, .core_share = 0.4F, BANDED(0.0018F, 1.1F), SEAMED(0.001F, 0.7F), .batter = 0.3F, .feathering = 1.0F},
            BRITTLE(0.04F, 0.35F), STRIKING(1.0F, 2.4F, 2.35F, 0.2F), DIVIDED(8U, 0.45F), OPENED(0.55F, 0.024F, 0.8F), ZONED(0.6F, 0.6F), .bias = 0.4F, .rounding = 0.04F, .seed = 31U}}
};

PRESET material_veined material_veined_portoro = {
    POLISHED, FLOWED(0.1F, 0.03F, 0.8F, 0.9F, 0.25F, 1.0F), .carried = 1U,
    .ground = {FOLIATED(0.1F, 0.01F, 1.2F), .matrix = DENSE(0.0045F, 0.0055F, 0.0075F), .impurity = DENSE(0.035F, 0.036F, 0.036F), .share = 0.12F, .clouding = 0.7F, .cloud = 0.3F, .stretch = 3.0F, .variety = 0.5F, .grain = 0.0006F, .sparkle = 0.05F, .seed = 3U},
    .veins = {{.filling = {.body = STAINED(0.42F, 0.24F, 0.09F), .core = CALCITE(0.42F, 0.38F, 0.34F), .margin = STAINED(0.34F, 0.2F, 0.08F), .opacity = 1.0F, .core_share = 0.6F, BANDED(0.003F, 0.7F), SEAMED(0.0012F, 0.6F), .batter = 0.2F, .feathering = 0.5F},
                  DUCTILE(0.025F, 0.14F), STRIKING(0.2F, 0.42F, 0.1F, 0.2F), DIVIDED(8U, 0.4F), OPENED(0.55F, 0.022F, 0.9F), ZONED(0.5F, 1.4F), .bias = 0.4F, .healing = 0.5F, .rounding = 0.16F, .seed = 5U},
        {.filling = {.body = CALCITE(0.5F, 0.5F, 0.48F), .margin = DENSE(0.15F, 0.15F, 0.15F), .opacity = 0.9F, BANDED(0.001F, 0.5F), .batter = 0.5F},
            BRITTLE(0.012F, 0.2F), STRIKING(0.4F, 1.6F, 1.35F, 0.2F), CROSSING(2U, 0.3F), OPENED(0.5F, 0.0022F, 0.7F), ZONED(0.6F, 0.6F), .seed = 9U}}
};

// --- [COLORED]

PRESET material_veined material_veined_emperador = {
    POLISHED,
    .ground = {FOLIATED(0.5F, 0.01F, 0.3F), .matrix = DENSE(0.032F, 0.021F, 0.013F), .impurity = DENSE(0.13F, 0.085F, 0.05F), .share = 0.16F, .clouding = 0.8F, .cloud = 0.25F, .stretch = 1.2F, .variety = 0.45F, .grain = 0.001F, .sparkle = 0.1F, .seed = 3U},
    .veins = {{.filling = {.body = CLOUDED(0.2F, 0.14F, 0.08F), .margin = DENSE(0.09F, 0.055F, 0.03F), .opacity = 0.8F, BANDED(0.001F, 0.7F), .batter = 0.6F},
                  BRITTLE(0.01F, 0.1F), STRIKING(0.10F, 0.5F, 0.7F, 0.2F), CROSSING(3U, 0.45F), OPENED(0.5F, 0.0014F, 0.8F), ZONED(0.4F, 0.9F), .seed = 5U},
        {.filling = {.body = CLOUDED(0.36F, 0.29F, 0.2F), .margin = DENSE(0.14F, 0.09F, 0.05F), .opacity = 0.9F, BANDED(0.001F, 0.6F), .batter = 0.4F},
            BRITTLE(0.012F, 0.25F), STRIKING(0.2F, 1.0F, 2.4F, 0.2F), CROSSING(3U, 0.4F), OPENED(0.55F, 0.0028F, 0.8F), ZONED(0.6F, 0.6F), .slip = 1.0F, .seed = 21U},
        {.filling = {.body = CLOUDED(0.42F, 0.35F, 0.26F), .core = CALCITE(0.62F, 0.56F, 0.48F), .margin = DENSE(0.18F, 0.12F, 0.07F), .opacity = 0.95F, .core_share = 0.5F, BANDED(0.0025F, 0.8F), .batter = 0.2F, .feathering = 0.7F},
            BRITTLE(0.04F, 0.2F), STRIKING(0.8F, 1.3F, 0.5F, 0.2F), DIVIDED(11U, 0.7F), OPENED(0.32F, 0.03F, 0.9F), ZONED(0.6F, 1.8F), .rounding = 0.1F, .rotation = 0.2F, .seed = 33U}}
};

PRESET material_veined material_veined_verde_guatemala = {
    POLISHED,
    .ground = {FOLIATED(2.0F, 0.01F, 0.5F), .matrix = {.color = {0.024F, 0.062F, 0.032F, 1.0F}, .radius = {1.0e-4F, 2.0e-4F, 1.0e-4F, 0.4F}, .ior = 1.56F}, .impurity = DENSE(0.009F, 0.02F, 0.011F), .share = 0.4F, .clouding = 0.8F, .cloud = 0.3F, .stretch = 1.8F, .variety = 0.45F, .grain = 0.0009F, .sparkle = 0.06F, .seed = 2U},
    .veins = {{.filling = {.body = CLOUDED(0.06F, 0.14F, 0.065F), .margin = DENSE(0.012F, 0.024F, 0.013F), .opacity = 0.7F, BANDED(0.001F, 0.7F), .clarity = 0.006F, .batter = 0.7F},
                  BRITTLE(0.015F, 0.3F), STRIKING(0.2F, 1.1F, 1.7F, 0.9F), CROSSING(2U, 0.45F), OPENED(0.6F, 0.0035F, 0.7F), ZONED(0.6F, 0.4F), .seed = 15U},
        {.filling = {.body = CLOUDED(0.07F, 0.16F, 0.075F), .core = CLOUDED(0.2F, 0.32F, 0.18F), .margin = DENSE(0.012F, 0.024F, 0.013F), .opacity = 0.8F, .core_share = 0.35F, BANDED(0.0015F, 0.8F), SEAMED(0.0007F, 0.6F), .clarity = 0.015F, .batter = 0.9F, .feathering = 0.8F},
            DUCTILE(0.03F, 0.4F), STRIKING(0.45F, 1.4F, 2.0F, 1.0F), DIVIDED(9U, 0.4F), OPENED(0.55F, 0.01F, 0.8F), ZONED(0.6F, 0.3F), .bias = 0.5F, .rounding = 0.01F, .slip = 3.0F, .seed = 5U},
        {.filling = {.body = DENSE(0.012F, 0.01F, 0.006F), .core = DENSE(0.06F, 0.028F, 0.012F), .margin = DENSE(0.006F, 0.007F, 0.005F), .opacity = 0.95F, .core_share = 0.35F, BANDED(0.0012F, 0.8F), SEAMED(0.0006F, 0.6F), ALTERED(0.3F, 0.3F, 0.27F, 0.8F, 0.008F), .batter = 0.6F},
            BRITTLE(0.014F, 0.4F), STRIKING(0.35F, 1.8F, 0.6F, 0.2F), CROSSING(2U, 0.5F), OPENED(0.65F, 0.006F, 0.6F), ZONED(0.6F, 0.3F), .slip = 2.0F, .seed = 35U}}
};

PRESET material_veined material_veined_rosso_levanto = {
    POLISHED,
    .ground = {FOLIATED(0.9F, 0.01F, 0.5F), .matrix = DENSE(0.072F, 0.022F, 0.026F), .impurity = DENSE(0.013F, 0.013F, 0.012F), .share = 0.3F, .clouding = 0.6F, .cloud = 0.3F, .stretch = 1.4F, .variety = 1.0F, .grain = 0.001F, .sparkle = 0.1F, .seed = 3U},
    .veins = {{.filling = {.body = CLOUDED(0.22F, 0.1F, 0.09F), .core = CALCITE(0.42F, 0.32F, 0.28F), .margin = DENSE(0.035F, 0.02F, 0.018F), .opacity = 0.95F, .core_share = 0.35F, BANDED(0.003F, 1.0F), SEAMED(0.0016F, 0.6F), .batter = 0.15F, .feathering = 0.8F},
                  BRITTLE(0.03F, 0.18F), STRIKING(0.45F, 0.75F, 0.9F, 0.2F), DIVIDED(9U, 0.7F), OPENED(0.75F, 0.035F, 0.8F), ZONED(0.5F, 0.9F), .rounding = 0.1F, .rotation = 0.5F, .seed = 5U},
        {.filling = {.body = CALCITE(0.52F, 0.5F, 0.46F), .core = CALCITE(0.7F, 0.74F, 0.71F), .margin = CLOUDED(0.2F, 0.12F, 0.11F), .opacity = 0.95F, .core_share = 0.4F, BANDED(0.0012F, 0.7F), .batter = 0.4F, .feathering = 0.4F},
            BRITTLE(0.014F, 0.12F), STRIKING(0.35F, 0.7F, 2.2F, 0.2F), DIVIDED(11U, 0.8F), OPENED(0.42F, 0.0045F, 0.8F), ZONED(0.5F, 1.0F), .rounding = 0.05F, .seed = 17U},
        {.filling = {.body = CALCITE(0.7F, 0.73F, 0.7F), .core = CALCITE(0.8F, 0.83F, 0.81F), .margin = CLOUDED(0.3F, 0.24F, 0.22F), .opacity = 1.0F, .core_share = 0.5F, BANDED(0.002F, 0.6F), .batter = 0.2F, .feathering = 0.7F},
            BRITTLE(0.04F, 0.2F), STRIKING(1.3F, 1.9F, 0.75F, 0.2F), DIVIDED(8U, 0.6F), OPENED(0.3F, 0.022F, 0.8F), ZONED(0.6F, 0.8F), .rounding = 0.03F, .seed = 27U}}
};

PRESET material_veined material_veined_breccia = {
    POLISHED, FLOWED(1.2F, 0.03F, 0.8F, 1.0F, 0.3F, 0.7F), .carried = 3U,
    .ground = {FOLIATED(0.8F, 0.006F, 0.9F), .matrix = CALCITE(0.6F, 0.52F, 0.42F), .impurity = CLOUDED(0.33F, 0.2F, 0.14F), .share = 0.22F, .clouding = 0.5F, .cloud = 0.2F, .stretch = 2.0F, .variety = 0.8F, .grain = 0.0008F, .sparkle = 0.05F, .seed = 3U},
    .veins = {{.filling = {.body = CLOUDED(0.17F, 0.075F, 0.075F), .core = CLOUDED(0.27F, 0.15F, 0.14F), .margin = DENSE(0.09F, 0.035F, 0.04F), .opacity = 0.97F, .core_share = 0.4F, BANDED(0.002F, 0.9F), SEAMED(0.0008F, 0.6F), .batter = 0.15F, .feathering = 0.4F},
                  BRITTLE(0.006F, 0.03F), STRIKING(0.045F, 0.08F, 1.2F, 0.25F), DIVIDED(7U, 0.7F), OPENED(0.6F, 0.006F, 0.8F), ZONED(0.2F, 1.2F), .rounding = 0.1F, .rotation = 1.2F, .seed = 9U},
        {.filling = {.body = CLOUDED(0.17F, 0.075F, 0.075F), .core = CLOUDED(0.27F, 0.15F, 0.14F), .margin = DENSE(0.09F, 0.035F, 0.04F), .opacity = 0.97F, .core_share = 0.4F, BANDED(0.002F, 0.9F), SEAMED(0.0008F, 0.6F), .batter = 0.15F, .feathering = 0.4F},
            BRITTLE(0.015F, 0.07F), STRIKING(0.14F, 0.24F, 1.2F, 0.25F), DIVIDED(6U, 0.7F), OPENED(0.75F, 0.02F, 0.8F), ZONED(0.35F, 0.8F), .rounding = 0.1F, .rotation = 1.0F, .seed = 13U},
        {.filling = {.body = CLOUDED(0.17F, 0.075F, 0.075F), .core = CLOUDED(0.26F, 0.145F, 0.135F), .margin = DENSE(0.08F, 0.032F, 0.036F), .opacity = 0.97F, .core_share = 0.4F, BANDED(0.004F, 1.0F), SEAMED(0.0012F, 0.6F), .batter = 0.1F, .feathering = 0.5F},
            BRITTLE(0.05F, 0.2F), STRIKING(0.55F, 0.95F, 1.2F, 0.25F), DIVIDED(6U, 0.7F), OPENED(0.85F, 0.11F, 0.7F), ZONED(0.6F, 0.6F), .rounding = 0.12F, .rotation = 0.9F, .seed = 5U},
        {.filling = {.body = CALCITE(0.62F, 0.55F, 0.47F), .margin = CLOUDED(0.3F, 0.18F, 0.15F), .opacity = 0.85F, BANDED(0.001F, 0.5F), .batter = 0.5F},
            BRITTLE(0.012F, 0.2F), STRIKING(0.4F, 1.4F, 0.4F, 0.2F), CROSSING(2U, 0.45F), OPENED(0.4F, 0.0022F, 0.7F), ZONED(0.6F, 0.6F), .seed = 23U}}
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
