#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/solids.h"

#ifdef __METAL_VERSION__
#include "../../shading/strewing.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_leaf_meshes = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_leaf_constituent : uint32_t { material_leaf_constituent_blade, material_leaf_constituent_vein } material_leaf_constituent;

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
    float grazing PARAMETER(parameter_unit_one, 0.0F, 0.8F, "Share of the blade eaten between veins");
    float bite PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Diameter of the largest hole bitten through the blade") USUAL(0.001F, 0.008F);
    float relief PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Rise of a vein out of the upper face over its diameter, negative for a furrow");
    float relief_beneath PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Rise of a vein out of the lower face over its diameter");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the upper face");
    float roughness_beneath PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the lower face");
    uint32_t beneath PARAMETER(parameter_unit_one, 0, 1, "The upper face at 0, the lower at 1");
    STAGE
} material_leaf;

#ifdef __METAL_VERSION__

template <typename T>
struct Blade_edges {
    T level;
    T rate;
    T bend;

    [[gnu::always_inline]] static auto at(const T distance, const T width) -> Blade_edges {
        const T inverse = 1.0F / metal::max(width, 0x1p-60F);
        const T t = metal::saturate(0.5F - distance * inverse);
        return {t * t * (3.0F - 2.0F * t), -6.0F * t * (1.0F - t) * inverse, metal::select(T(0.0F), 6.0F - 12.0F * t, t > 0.0F && t < 1.0F) * inverse * inverse};
    }
};

struct Blade_shape {
    Dual<2> along;
    Dual<2> beside;
    Dual<2> run;
    Dual<2> fullness;
    float length;

    auto margin(const Dual<2> half_width) const -> Dual<2> {
        const Dual<2> from_side = abs(beside) - half_width * fullness;
        return max(from_side, max(-along, along - length));
    }

    [[gnu::always_inline]] static auto strip(const Dual<2> distance, const float2 edges) -> Dual<2> {
        const auto edge = Blade_edges<float2>::at(distance.value - edges.yx, float2(metal::length(distance.slope)));
        return distance.mapped(edge.level.x - edge.level.y, edge.rate.x - edge.rate.y, edge.bend.x - edge.bend.y);
    }

    [[gnu::always_inline]] auto area(const Dual<2> half_width) const -> Dual<2> {
        const Dual<2> radius = half_width * fullness;
        const Dual<2> left = beside - radius;
        const Dual<2> right = beside + radius;
        const auto edge = Blade_edges<float4>::at(
            float4(left.value, right.value, along.value - length, along.value), float4(metal::length(left.slope), metal::length(right.slope), float2(metal::length(along.slope))));
        const Dual<2> across = left.mapped(edge.level.x, edge.rate.x, edge.bend.x) - right.mapped(edge.level.y, edge.rate.y, edge.bend.y);
        return saturate(across) * along.mapped(edge.level.z - edge.level.w, edge.rate.z - edge.rate.w, edge.bend.z - edge.bend.w);
    }

    [[gnu::always_inline]] auto ribbing(const float radius, const float count, const float lean, const float pixel) const -> Dual<2> {
        const float spacing = safe_div(length, count);
        const float inclination = -metal::sign(beside.value) * lean;
        const float side = run.value * length + inclination * beside.value;
        const float nearest = side - metal::rint(side * count / length) * spacing;
        const float2 gradient = run.slope * length + inclination * beside.slope;
        const float4 distance = float4(beside.value, nearest, beside.value, nearest) + radius * float4(-1.0F, -0.5F, 1.0F, 0.5F);
        const auto edge = Blade_edges<float4>::at(distance, float2(metal::length(beside.slope), metal::length(gradient)).xyxy);
        const float fine = count > 0.0F ? noise_visibility(pixel * count / length) : 0.0F;
        const float2 levels = edge.level.xy - edge.level.zw;
        const float veins = metal::mix(metal::saturate(radius * count / length), levels.y, fine);
        const bool branch = veins > levels.x;
        const float2 rates = edge.rate.xy - edge.rate.zw;
        const float2 bends = edge.bend.xy - edge.bend.zw;
        const float2 slope = branch ? gradient : beside.slope;
        const float rate = branch ? fine * rates.y : rates.x;
        const float bend = branch ? fine * bends.y : bends.x;
        return {metal::max(levels.x, veins), slope * rate, beside.curvature * (branch ? inclination * rate : rate) + Dual<2>::outer(slope, slope * bend)};
    }
};

struct Blade_profile {
    float widest;
    float slimness;

    auto ends() const -> float2 { return slimness * float2(1.0F, (1.0F - widest) / widest); }

    auto mean_width() const -> float {
        const float2 taper = ends();
        const float integral = log_gamma(1.0F + taper.x) + log_gamma(1.0F + taper.y) - log_gamma(2.0F + taper.x + taper.y);
        return metal::exp(integral - metal::dot(taper, metal::log(float2(widest, 1.0F - widest))));
    }

    [[gnu::always_inline]] auto operator()(const Dual<2> along, const Dual<2> across, const float extent, const float bow) const -> Blade_shape {
        constexpr float end = 0x1p-10F;
        const float position = along.value / extent;
        const float t = metal::clamp(position, end, 1.0F - end);
        const Dual<2> run(t, along.slope * (float(t == position) / extent));
        const auto turning = Dual<2>::outer(run.slope, run.slope);
        const Dual<2> beside(across.value - 4.0F * bow * t * (1.0F - t), across.slope - 4.0F * bow * (1.0F - 2.0F * t) * run.slope, 8.0F * bow * turning);
        const float2 taper = ends();
        const float2 spans(t, 1.0F - t);
        const float2 sides = metal::powr(spans / float2(widest, 1.0F - widest), taper);
        const float level = sides.x * sides.y;
        const float2 rates = taper / spans;
        const float bend = metal::dot(rates, (taper - 1.0F) / spans) - 2.0F * rates.x * rates.y;
        const Dual<2> fullness(level, run.slope * (level * (rates.x - rates.y)), turning * (level * bend));
        return {along, beside, run, fullness, extent};
    }
};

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

struct Leaf_coordinates {
    Dual<2> along;
    Dual<2> beside;
    float outward;
    float tipward;
    float hand;
};

struct Vein_interval {
    Dual<2> below;
    Dual<2> above;
    uint name;

    static auto among(const Dual<2> place, const float disorder, const uint stream) -> Vein_interval {
        const auto stands = [&](const int index) { return float(index) + disorder * (unit_draws(int2(index, 0), stream).x - 0.5F); };
        const int whole = int(metal::floor(place.value));
        const int index = whole + int(stands(whole + 1) <= place.value) - int(stands(whole) > place.value);
        return {place - stands(index), place - stands(index + 1), branch(stream, as_type<uint>(index))};
    }

    auto nearest() const -> Dual<2> { return select(below, above, -above.value < below.value); }

    auto share() const -> Dual<2> { return below * safe_div(1.0F, below.value - above.value); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VENATION]

static inline auto sample_venation(const material_venation veins, const Surface_location at, const Leaf_coordinates place) -> Leaf_veins {
    const float pixel = at.footprint();
    const auto run = [&](const Dual<2> away, const float diameter, const float gap, const float span) {
        const float radius = 0.5F * diameter;
        const float seen = noise_visibility(pixel / span);
        const float steepness = safe_div(metal::sqrt(M_PI_2_F), radius * gap);
        const float mean = metal::min(metal::sqrt(M_PI_F) * radius / gap, 1.0F);
        return diameter > 0.0F ? Leaf_veins{
            mix(Dual<2>(metal::min(diameter / gap, 1.0F)), Blade_shape::strip(away, float2(-radius, radius)), seen),
            (mix(Dual<2>(mean), mound(away, radius, pixel), seen) + hidden(away, steepness, seen)) * diameter,
            0.0F,
            0.0F,
            metal::max(metal::abs(away.value) - radius, 0.0F)
        } : Leaf_veins{};
    };
    const auto branched = [&] {
        const float slope = 1.0F / metal::tan(veins.angle);
        const Dual<2> lean = place.beside * veins.curl + slope;
        const Dual<2> climbed = place.beside * (place.beside * (0.5F * veins.curl) + slope);
        const Dual<2> order = (place.along - climbed) / veins.spacing + 0.5F * veins.alternation * place.hand;
        const Dual<2> upright = 1.0F / sqrt(squared(lean) + 1.0F);
        const Vein_interval sides = Vein_interval::among(order, veins.disorder, branch(veins.seed, uint(place.hand)));
        const auto joined = [&] {
            const Dual<2> strayed = undulation(at, float3(veins.rung), branch(veins.seed, 2U)) * (veins.disorder / farthest_deviation);
            const Dual<2> followed = (place.beside + lean * (sides.below * veins.spacing + climbed)) * upright;
            const Vein_interval rungs = Vein_interval::among(followed / veins.rung + strayed, veins.disorder, branch(sides.name, 3U));
            return run(rungs.nearest() * veins.rung, veins.cross, veins.rung, veins.rung);
        };
        const float rooted = float(order.value > sides.nearest().value);
        const float gap = upright.value * veins.spacing;
        const float domed = noise_visibility(pixel / gap);
        const Dual<2> share = sides.share();
        const Leaf_veins side = run(sides.nearest() * upright * veins.spacing, veins.side * rooted * metal::sqrt(1.0F - place.outward), gap, gap);
        const Leaf_veins branches = side + (veins.cross * veins.rung > 0.0F ? joined() : Leaf_veins{});
        return with<&Leaf_veins::cushion, &Leaf_veins::tooth>(branches, share * (1.0F - share) * (4.0F * domed) + hidden(order, 16.0F / 3.0F, domed), squared(share) * domed + (1.0F - domed) / 3.0F);
    };
    const auto meshed = [&] {
        const Place<2, 2, true> cell{{{{place.along * (1.0F / veins.mesh), place.beside * (1.0F / veins.mesh)}}}, metal::float2x2(1.0F), int2(0), branch(veins.seed, 4U + uint(place.hand)), 0U};
        const Crack<2> wall = cracked(Cells<>{{}, 1.0F, 0.0F}, cell, veins.meshes, veins.ratio);
        const float kept = metal::powr(veins.ratio, float(wall.generation));
        const Leaf_veins net = run(wall.border * veins.mesh, veins.net * kept, veins.mesh * kept / (2.0F * float(veins.meshes)), veins.mesh * kept);
        return with<&Leaf_veins::nearest>(net, INFINITY);
    };
    const Leaf_veins ribs = run(place.beside, veins.midrib * metal::sqrt(1.0F - place.tipward), INFINITY, INFINITY);
    const Leaf_veins branches = veins.spacing * veins.angle > 0.0F ? branched() : Leaf_veins{};
    return ribs + branches + (veins.meshes > 0U && veins.mesh * veins.net * veins.ratio > 0.0F ? meshed() : Leaf_veins{});
}

// --- [TISSUE_OPTICS]

static inline auto stacked(const shading::Sheet above, const shading::Sheet below) -> shading::Sheet {
    const float3 passed = safe_div(above.transmitted, 1.0F - above.reflected * below.reflected);
    return {above.reflected + above.transmitted * passed * below.reflected, passed * below.transmitted};
}

static inline auto shade_leaf_tissue(const metal_surface_properties surface, const shading::Sheet light) -> metal_surface_properties {
    const float returned = metal::max3(light.reflected.x, light.reflected.y, light.reflected.z);
    const float passed = metal::max3(light.transmitted.x, light.transmitted.y, light.transmitted.z);
    const float share = safe_div(passed, passed + returned);
    const float held = metal::min(passed + returned, 1.0F);
    return with<&metal_surface_properties::base, &metal_surface_properties::subsurface, &metal_surface_properties::subsurface_radius, &metal_surface_properties::thin_wall>(surface,
        float4(safe_div(light.reflected, float3(returned)) * held, 1.0F),
        float4(safe_div(light.transmitted, float3(passed)) * held, share),
        float4(surface.subsurface_radius.rgb, 1.0F),
        1.0F);
}

// --- [BLADE_SURFACE]

inline auto material_leaf::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const float pixel = at.footprint();
    const float2 heading = bearing(outline.direction);
    const float2 aside(-heading.y, heading.x);
    const Dual<2> along = plane_axis(at, heading) - metal::dot(float2(outline.foot), heading);
    const Dual<2> across = plane_axis(at, aside) - metal::dot(float2(outline.foot), aside);
    const Blade_profile profile{outline.widest, outline.slimness};
    const Blade_shape blade_shape = profile(along, across, outline.length, outline.bow);
    const Dual<2> beside = abs(blade_shape.beside);
    const float half_width = 0.5F * outline.width * blade_shape.fullness.value;
    const Dual<2> within = max(beside - (0.5F * outline.width + outline.tooth), max(-along, along - outline.length));
    const Leaf_veins net = within.value > pixel
                               ? Leaf_veins{}
                               : sample_venation(veins, at, {along, beside, metal::saturate(safe_div(beside.value, half_width)), blade_shape.run.value, float(blade_shape.beside.value > 0.0F)});
    const Dual<2> radius = 0.5F * outline.width + outline.tooth * net.tooth;
    const Dual<2> blade_edge = blade_shape.margin(radius);
    const Dual<2> stalk_edge = outline.stalk * veins.midrib > 0.0F ? max(abs(across) - 0.5F * veins.midrib, max(-along - outline.stalk, along)) : Dual<2>(FLT_MAX);
    const Dual<2> edge = min(blade_edge, stalk_edge);

    struct Grazing_damage {
        Dual<2> rim = -FLT_MAX;
        float missing = 0.0F;
    };

    const auto eaten = [&] {
        const Strewing law{.share = grazing, .size = bite, .least = 0.25F, .levels = 2U, .stray = 0.3F};
        return strewn<2>(
            law,
            at,
            branch(veins.seed, 5U),
            Grazing_damage{},
            [](const Grazing_damage seen, const Strewn<2> mark) {
                const Dual<2> hole = (1.0F - length(mark.local)) * mark.radius;
                return Grazing_damage{max(seen.rim, hole), 0.0F};
            },
            [](const Grazing_damage prior, const Grazing_damage drawn, const Strewn_level level) {
                const float share = coverage(-drawn.rim).value * level.seen + level.covered().value;
                return Grazing_damage{max(prior.rim, drawn.rim), prior.missing + (1.0F - prior.missing) * share};
            });
    };
    const Grazing_damage bitten = grazing * bite > 0.0F && blade_edge.value < pixel ? eaten() : Grazing_damage{};
    const Dual<2> chewed = max(edge, min(bitten.rim, Dual<2>(net.nearest - 0.25F * bite)));
    const float grazable = coverage(Dual<2>(0.25F * bite - net.nearest), pixel).value;
    const float leaf = blade_shape.area(radius).value * (1.0F - bitten.missing * grazable);
    const float occupied = metal::max(leaf, coverage(stalk_edge).value);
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
        shade_leaf_tissue(dielectric_surface(), stacked(half_of(side), half_of(-side))), tissue.ior, metal::mix(roughness, roughness_beneath, float(beneath)), occupied, deep);
    return held
        .with<&Surface_state::surface, &Surface_state::edge, &Surface_state::constituent>(
            formed, chewed, uint(net.cover.value > 0.5F ? material_leaf_constituent_vein : material_leaf_constituent_blade))
        .raised(net.rise * metal::mix(relief, relief_beneath, float(beneath)) + net.cushion * (side * cushion));
}

#endif
