#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/solids.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_leaf_meshes = 4 };

typedef enum material_leaf_constituent : uint32_t { material_leaf_constituent_blade, material_leaf_constituent_vein } material_leaf_constituent;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_leaf_outline {
    packed_float2 foot PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Place where the blade meets its stalk");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction from there to the tip");
    float length PARAMETER(parameter_unit_meter, 0.001F, 5.0F, "Length of the blade") USUAL(0.02F, 0.3F);
    float width PARAMETER(parameter_unit_meter, 0.001F, 5.0F, "Greatest width of the blade") USUAL(0.01F, 0.2F);
    float widest PARAMETER(parameter_unit_one, 0.05F, 0.95F, "Place of that width over the length") USUAL(0.3F, 0.6F);
    float slimness PARAMETER(parameter_unit_one, 0.1F, 4.0F, "Round ends below 1, drawn-out ones above") USUAL(0.5F, 1.5F);
    float bow PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Sideways bend of the midrib at half its length");
    float stalk PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of the stalk, 0 for none");
    float tooth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the tooth where a side vein meets the margin, 0 for a smooth one");
} material_leaf_outline;

typedef struct material_venation {
    float midrib PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Diameter of the midrib at the foot") USUAL(0.0005F, 0.004F);
    float spacing PARAMETER(parameter_unit_meter, 0.0005F, 1.0F, "Distance between side veins along the midrib") USUAL(0.004F, 0.02F);
    float side PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Diameter of a side vein where it leaves") USUAL(0.0002F, 0.001F);
    float angle PARAMETER(parameter_unit_radian, 0.1F, 1.5F, "Angle a side vein leaves the midrib at") USUAL(0.6F, 1.2F);
    float curl PARAMETER(parameter_unit_per_meter, 0.0F, 200.0F, "Turn of a side vein toward the tip for each meter it runs out");
    float alternation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Side veins in pairs at 0, taking turns at 1");
    float rung PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance between the veins that join two side veins") USUAL(0.001F, 0.005F);
    float cross PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Diameter of a joining vein");
    float mesh PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Width of the coarsest field of the net between them") USUAL(0.0005F, 0.003F);
    float net PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Diameter of a vein around such a field");
    uint32_t meshes PARAMETER(parameter_unit_one, 0, material_leaf_meshes, "Nets within each other, 0 for none");
    float ratio PARAMETER(parameter_unit_one, 0.1F, 0.9F, "Width and diameter each finer net keeps");
    float disorder PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of a vein from its place over the distance to the next");
    uint32_t seed MEANING("Draw of the veins");
} material_venation;

typedef struct ROLE(substance, 0.25F) material_leaf {
    material_leaf_outline outline;
    material_venation veins;
    material_medium blade MEANING("Tissue of the blade");
    material_medium withered MEANING("The same once its green has gone");
    material_medium wood MEANING("Tissue of the veins");
    float thickness PARAMETER(parameter_unit_meter, 0.00005F, 0.01F, "Thickness of the blade between its veins") USUAL(0.0001F, 0.0005F);
    float grading PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Pigment the upper half holds beyond the mean and scattering it lacks, a paler lower face following");
    float fading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the blade that has lost its green");
    float guard PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from the larger veins over which green lasts");
    float mottling PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Spread of the logarithm of that loss between places");
    float mottle PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Size of such a place");
    float cushion PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Rise of the blade between side veins above its veins, seen from above");
    float relief PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Rise of a vein out of the upper face over its diameter, negative for a furrow");
    float relief_beneath PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Rise of a vein out of the lower face over its diameter");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the upper face");
    float roughness_beneath PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the lower face");
    uint32_t beneath PARAMETER(parameter_unit_one, 0, 1, "The upper face at 0, the lower at 1");
    STAGE
} material_leaf;

#ifdef __METAL_VERSION__

struct Leaf_veins {
    Dual<2> cover = 0.0F;
    Dual<2> rise = 0.0F;
    Dual<2> cushion = 0.0F;
    Dual<2> tooth = 0.0F;
    float nearest = INFINITY;

    friend auto operator+(const Leaf_veins large, const Leaf_veins small) -> Leaf_veins {
        const Dual<2> open = 1.0F - large.cover;
        return {large.cover + small.cover * open, large.rise + small.rise * open, large.cushion + small.cushion, large.tooth + small.tooth, metal::min(large.nearest, small.nearest)};
    }
};

struct Leaf_place {
    Dual<2> along;
    Dual<2> beside;
    float outward;
    float tipward;
    float hand;
};

struct Ranked {
    Dual<2> below;
    Dual<2> above;
    uint name;

    static auto among(const Dual<2> place, const float disorder, const uint stream) -> Ranked {
        const auto stands = [&](const int index) { return float(index) + disorder * (unit_draws(int2(index, 0), stream).x - 0.5F); };
        const int whole = int(metal::floor(place.value));
        const int index = whole - int(stands(whole) > place.value);
        return {place - stands(index), place - stands(index + 1), branch(stream, as_type<uint>(index))};
    }

    auto nearest() const -> Dual<2> { return select(below, above, -above.value < below.value); }

    auto share() const -> Dual<2> { return below / (below - above); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto veined(const material_venation veins, const Surface_location at, const Leaf_place place) -> Leaf_veins {
    constexpr float finest = 0x1p-20F;
    const float pixel = at.footprint();
    const auto run = [&](const Dual<2> away, const float diameter, const float gap, const float span) {
        const float radius = 0.5F * diameter;
        const float seen = noise_visibility(pixel / span);
        const Dual<2> fall = away * (1.0F / metal::max(radius, finest));
        const float steepness = metal::sqrt(M_PI_2_F) / (metal::max(radius, finest) * gap);
        return Leaf_veins{mix(Dual<2>(metal::min(diameter / gap, 1.0F)), coverage(away - radius) - coverage(away + radius), seen), (exp(-(fall * fall)) * seen + at.hidden(steepness, seen)) * diameter, 0.0F, 0.0F, metal::max(metal::abs(away.value) - radius, 0.0F)};
    };
    const Dual<2> lean = place.beside * veins.curl + 1.0F / metal::tan(veins.angle);
    const Dual<2> climbed = place.beside * (place.beside * (0.5F * veins.curl) + 1.0F / metal::tan(veins.angle));
    const Dual<2> order = (place.along - climbed) * (1.0F / veins.spacing) + 0.5F * veins.alternation * place.hand;
    const Dual<2> upright = 1.0F / sqrt(lean * lean + 1.0F);
    const Ranked sides = Ranked::among(order, veins.disorder, branch(veins.seed, uint(place.hand)));
    const Dual<2> strayed = undulation(at, float3(veins.rung), branch(veins.seed, 2U)) * (veins.disorder / farthest_deviation);
    const Dual<2> followed = (place.beside + lean * (sides.below * veins.spacing + climbed)) * upright;
    const Ranked rungs = Ranked::among(followed * (1.0F / veins.rung) + strayed, veins.disorder, branch(sides.name, 3U));
    const auto meshed = [&] {
        const Place<2, 2, true> cell{{{{place.along * (1.0F / veins.mesh), place.beside * (1.0F / veins.mesh)}}}, metal::float2x2(1.0F), int2(0), branch(veins.seed, 4U + uint(place.hand)), 0U};
        const Crack<2> wall = cracked(Cells<>{{}, 1.0F, 0.0F}, cell, veins.meshes, veins.ratio);
        const float kept = metal::powr(veins.ratio, float(wall.generation));
        const Leaf_veins net = run(wall.border * veins.mesh, veins.net * kept, veins.mesh * kept / (2.0F * float(veins.meshes)), veins.mesh * kept);
        return with<&Leaf_veins::nearest>(net, INFINITY);
    };
    const float rooted = float(order.value > sides.nearest().value);
    const float domed = noise_visibility(pixel / veins.spacing);
    const Dual<2> share = sides.share();
    const Leaf_veins ribs = run(place.beside, veins.midrib * metal::sqrt(1.0F - place.tipward), INFINITY, INFINITY);
    const Leaf_veins branches = run(sides.nearest() * upright * veins.spacing, veins.side * rooted * metal::sqrt(1.0F - place.outward), veins.spacing, veins.spacing);
    const Leaf_veins joined = run(rungs.nearest() * veins.rung, veins.cross, veins.rung, veins.rung);
    const Leaf_veins all = ribs + branches + joined + (veins.meshes > 0U ? meshed() : Leaf_veins{});
    return with<&Leaf_veins::cushion, &Leaf_veins::tooth>(all, share * (1.0F - share) * (4.0F * domed) + at.hidden(16.0F / (3.0F * veins.spacing * veins.spacing), domed), share * share * domed + (1.0F - domed) / 3.0F);
}

static inline auto stacked(const shading::Sheet above, const shading::Sheet below) -> shading::Sheet {
    const float3 passed = above.transmitted / (1.0F - above.reflected * below.reflected);
    return {above.reflected + above.transmitted * passed * below.reflected, passed * below.transmitted};
}

static inline auto thin_walled(const metal_surface_properties surface, const shading::Sheet light) -> metal_surface_properties {
    const float returned = metal::max3(light.reflected.x, light.reflected.y, light.reflected.z);
    const float passed = metal::max3(light.transmitted.x, light.transmitted.y, light.transmitted.z);
    const float share = safe_div(passed, passed + returned);
    return with<&metal_surface_properties::base, &metal_surface_properties::subsurface, &metal_surface_properties::subsurface_radius, &metal_surface_properties::thin_wall>(
        surface, float4(safe_div(light.reflected, float3(1.0F - share)), 1.0F), float4(safe_div(light.transmitted, float3(share)), share), float4(surface.subsurface_radius.rgb, 1.0F), 1.0F);
}

inline auto material_leaf::operator()(const Surface_state held) const -> Surface_state {
    constexpr float end = 0x1p-10F;
    const Surface_location at = held.stock;
    const float pixel = at.footprint();
    const float2 heading = bearing(outline.direction);
    const float2 aside(-heading.y, heading.x);
    const Dual<2> along = plane_axis(at, heading) - metal::dot(float2(outline.foot), heading);
    const Dual<2> run = min(max(along * (1.0F / outline.length), end), 1.0F - end);
    const Dual<2> across = plane_axis(at, aside) - metal::dot(float2(outline.foot), aside) - run * (1.0F - run) * (4.0F * outline.bow);
    const Dual<2> beside = abs(across);
    const float2 ends = outline.slimness * float2(1.0F, (1.0F - outline.widest) / outline.widest);
    const Dual<2> fullness = powr(run * (1.0F / outline.widest), ends.x) * powr((1.0F - run) * (1.0F / (1.0F - outline.widest)), ends.y);
    const float half_width = 0.5F * outline.width * fullness.value;
    const Leaf_veins net = veined(veins, at, {along, beside, metal::saturate(beside.value / half_width), run.value, float(across.value > 0.0F)});
    const Dual<2> margin = fullness * (0.5F * outline.width + outline.tooth * net.tooth);
    const float steepness = half_width * (ends.x / run.value - ends.y / (1.0F - run.value)) / outline.length;
    const Dual<2> blade_edge = max((beside - margin) * metal::rsqrt(1.0F + steepness * steepness), max(-along, along - outline.length));
    const Dual<2> stalk_edge = max(beside - 0.5F * veins.midrib, max(-along - outline.stalk, along));
    const Dual<2> edge = min(blade_edge, stalk_edge);
    const float lost = metal::saturate(fading * uneven(at.point, mottle, brownian, mottling, pixel, branch(veins.seed, 1U)));
    const float turned = lost * (1.0F - (1.0F - fading) * metal::exp(-safe_div(net.nearest, guard, INFINITY)));
    const material_medium tissue = blended(blended(blade, withered, turned), wood, net.cover.value);
    const float deep = metal::max(thickness + (relief + relief_beneath) * net.rise.value, 0.0F);
    const auto half_of = [&](const float way) {
        const float3 absorption = (1.0F + way * grading) * float3(tissue.absorption);
        const float3 scattering = (1.0F - way * grading) * float3(tissue.scattering);
        return shading::Scattering_body{absorption + scattering, safe_div(scattering, absorption + scattering), tissue.asymmetry}.sheet(0.5F * deep);
    };
    const float side = 1.0F - 2.0F * float(beneath);
    const auto formed = with<&metal_surface_properties::ior, &metal_surface_properties::roughness, &metal_surface_properties::opacity, &metal_surface_properties::thickness>(
        thin_walled(dielectric_surface(), stacked(half_of(side), half_of(-side))), tissue.ior, metal::mix(roughness, roughness_beneath, float(beneath)), coverage(edge).value, deep);
    return held.with<&Surface_state::surface, &Surface_state::edge, &Surface_state::constituent>(formed, edge, uint(net.cover.value > 0.5F ? material_leaf_constituent_vein : material_leaf_constituent_blade))
        .raised(net.rise * metal::mix(relief, relief_beneath, float(beneath)) + net.cushion * (side * cushion));
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_medium material_medium_leaf_wood = {.absorption = {700.0F, 520.0F, 2200.0F}, .scattering = {2600.0F, 2700.0F, 2000.0F}, .ior = 1.45F};
PRESET material_medium material_medium_chestnut_leaf = {.absorption = {5421.0F, 4199.0F, 12132.0F}, .scattering = {1601.0F, 2535.0F, 644.0F}, .ior = 1.45F};
PRESET material_medium material_medium_laurel_leaf = {.absorption = {3307.0F, 2344.0F, 8903.0F}, .scattering = {2002.0F, 2931.0F, 342.0F}, .ior = 1.45F};
PRESET material_medium material_medium_yellowed_leaf = {.absorption = {1102.0F, 1400.0F, 5568.0F}, .scattering = {3691.0F, 3610.0F, 642.0F}, .ior = 1.45F};

PRESET material_leaf_outline material_leaf_outline_chestnut = {.foot = {0.125F, 0.225F}, .direction = -1.5708F, .length = 0.2F, .width = 0.068F, .widest = 0.52F, .slimness = 0.75F, .bow = 0.004F, .stalk = 0.02F, .tooth = 0.0035F};
PRESET material_leaf_outline material_leaf_outline_laurel = {.foot = {0.125F, 0.2F}, .direction = -1.5708F, .length = 0.15F, .width = 0.052F, .widest = 0.55F, .slimness = 0.7F, .bow = -0.002F, .stalk = 0.012F, .tooth = 4.0e-4F};

PRESET material_venation material_venation_chestnut = {.midrib = 0.0018F, .spacing = 0.0095F, .side = 6.0e-4F, .angle = 0.9F, .curl = 12.0F, .alternation = 0.8F, .rung = 0.0024F, .cross = 1.4e-4F, .mesh = 0.0011F, .net = 6.0e-5F, .meshes = 2U, .ratio = 0.45F, .disorder = 0.25F, .seed = 3U};
PRESET material_venation material_venation_laurel = {.midrib = 0.0021F, .spacing = 0.0125F, .side = 4.0e-4F, .angle = 1.05F, .curl = 38.0F, .alternation = 0.6F, .rung = 0.004F, .cross = 1.2e-4F, .mesh = 0.0019F, .net = 8.0e-5F, .meshes = 2U, .ratio = 0.45F, .disorder = 0.45F, .seed = 5U};

PRESET material_leaf material_leaf_chestnut = {.outline = material_leaf_outline_chestnut, .veins = material_venation_chestnut, .blade = material_medium_chestnut_leaf, .withered = material_medium_yellowed_leaf, .wood = material_medium_leaf_wood, .thickness = 2.0e-4F, .grading = 0.3F, .cushion = 5.0e-4F, .relief = -0.12F, .relief_beneath = 0.75F, .roughness = 0.38F, .roughness_beneath = 0.62F};
PRESET material_leaf material_leaf_chestnut_beneath = {.outline = material_leaf_outline_chestnut, .veins = material_venation_chestnut, .blade = material_medium_chestnut_leaf, .withered = material_medium_yellowed_leaf, .wood = material_medium_leaf_wood, .thickness = 2.0e-4F, .grading = 0.3F, .cushion = 5.0e-4F, .relief = -0.12F, .relief_beneath = 0.75F, .roughness = 0.38F, .roughness_beneath = 0.62F, .beneath = 1U};
PRESET material_leaf material_leaf_chestnut_autumn = {.outline = material_leaf_outline_chestnut, .veins = material_venation_chestnut, .blade = material_medium_chestnut_leaf, .withered = material_medium_yellowed_leaf, .wood = material_medium_leaf_wood, .thickness = 2.0e-4F, .grading = 0.3F, .fading = 0.8F, .guard = 0.0012F, .mottling = 0.5F, .mottle = 0.03F, .cushion = 6.0e-4F, .relief = -0.12F, .relief_beneath = 0.75F, .roughness = 0.45F, .roughness_beneath = 0.65F};
PRESET material_leaf material_leaf_laurel = {.outline = material_leaf_outline_laurel, .veins = material_venation_laurel, .blade = material_medium_laurel_leaf, .withered = material_medium_yellowed_leaf, .wood = material_medium_leaf_wood, .thickness = 3.4e-4F, .grading = 0.3F, .cushion = 3.0e-4F, .relief = -0.1F, .relief_beneath = 0.5F, .roughness = 0.16F, .roughness_beneath = 0.5F};
