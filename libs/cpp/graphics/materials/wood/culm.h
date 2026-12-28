#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "log.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/textiles/fibers.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_stalk : uint32_t { material_stalk_internode, material_stalk_node, material_stalk_hollow } material_stalk;

typedef struct SUBJECT(pattern) material_culm_nodes {
    packed_float3 color COLOR("Color of the tissue across a node, linear Rec.709");
    packed_float3 scar COLOR("Color of the rim the fallen sheath left and of a bud");
    packed_float3 bloom COLOR("Color of the wax that dusts the stalk below a node");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Distance from one node to the next, 0 for a stalk without") USUAL(0.1F, 0.4F);
    float stray PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Farthest a node stands from an even distance, in distances") USUAL(0.05F, 0.3F);
    float width PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance from the rim of the fallen sheath up to the ridge above it") USUAL(0.002F, 0.01F);
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height the skin swells at that ridge where no branch grew, near 0 for moso") USUAL(0.0F, 0.002F);
    float branched_rise PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height it swells above a node that carries a bud or a branch") USUAL(0.0005F, 0.003F);
    float lip PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height the rim stands") USUAL(0.0F, 0.001F);
    float sway PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance the strands stray sideways as they cross it") USUAL(0.0005F, 0.004F);
    float dusting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the skin that wax hides just below the rim");
    float dust_reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance down the stalk over which that wax thins") USUAL(0.005F, 0.08F);
    float buds PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the nodes that carry a bud or the scar of a branch, on one side of the stalk and the other in turn");
    float bud PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of a bud") USUAL(0.003F, 0.02F);
    float groove PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Depth of the channel that runs up the stalk from a bud, over the radius") USUAL(0.0F, 0.12F);
#ifdef __METAL_VERSION__
    auto around(const Dual<2> along, const Dual<2> angle, const float radius, const Lattice_repeat beat, const float pixel, const uint stalk) const -> struct Culm_node;
#endif
} material_culm_nodes;

typedef struct ROLE(substance, 0.3F) SUBJECT(form) material_culm {
    packed_float3 skin COLOR("Color of the glassy skin, linear Rec.709");
    float skin_depth PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth it reaches, 0 for a peeled stalk") USUAL(0.0F, 0.0005F);
    float skin_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the skin") USUAL(0.15F, 0.5F);
    float radius PARAMETER(parameter_unit_meter, 0.001F, 0.5F, "Radius of the skin, that of the round piece it fills") USUAL(0.01F, 0.08F);
    material_spots stains MEANING("Mold and lichen that spot the skin of an old stalk");
    packed_float3 ground COLOR("Color of the soft tissue between the strands, linear Rec.709");
    packed_float3 strand COLOR("Color of the strands of fiber that run through it");
    packed_float3 lining COLOR("Color of the membrane that lines the hollow");
    material_fibers fibers;
    material_culm_nodes nodes;
    float wall PARAMETER(parameter_unit_meter, 0.0005F, 0.5F, "Thickness of the wall under the skin, the radius for a solid stalk") USUAL(0.005F, 0.02F);
    material_vessels strands MEANING("Strands of fiber, as they crowd under the skin");
    float thinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of them missing at the inner face of the wall") USUAL(0.4F, 0.8F);
    float hollow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a strand its open vessels take") USUAL(0.05F, 0.3F);
    float ground_density PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Density of the soft tissue over that of water") USUAL(0.2F, 0.5F);
    float strand_density PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Density of a strand, and of the skin, over that of water") USUAL(0.8F, 1.4F);
    float splitting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lengths between nodes that split along the grain as they dried");
    float split PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Widest such a split opens, closing toward both nodes") USUAL(0.0003F, 0.003F);
    uint32_t seed SEED("Draw of the stalks");
    STAGE
} material_culm;

#ifdef __METAL_VERSION__

struct Culm_node {
    Dual<2> swell = 0.0F;
    Dual<2> ridge MEANING("Meters the skin swells above the rim") = 0.0F;
    Dual<2> rim = 0.0F;
    Dual<2> dust = 0.0F;
    Dual<2> bud = 0.0F;
    Dual<2> channel = 0.0F;
    Dual<2> crossing MEANING("Share of the tissue that belongs to the wall across it") = 0.0F;
    float veering MEANING("Change of that share per meter along the stalk") = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NODES]

[[gnu::always_inline]] inline auto material_culm_nodes::around(const Dual<2> along, const Dual<2> angle, const float radius, const Lattice_repeat beat, const float pixel, const uint stalk) const
    -> Culm_node {
    const float pitch = beat.pitch.x;
    const float first = metal::rint(along.value / pitch) - 1.0F;
    const float side = unit_draws(uint2(stalk)).y;
    return fold(Steps<3U>(), Culm_node{}, [&](const uint index, const Culm_node held) __attribute__((always_inline)) -> Culm_node {
        const float number = first + float(index);
        const int place = int(beat.wrapped(float2(number, 0.0F)).x);
        const float4 draw = unit_draws(int4(place, 1, 0, 0), stalk);
        const Dual<2> above = along - (number + stray * (2.0F * draw.x - 1.0F)) * pitch;
        const auto dusted = [&]() __attribute__((always_inline)) { return shape_coverage(above) * exp(min(above, 0.0F) / dust_reach) * dusting; };
        const Dual<2> beyond = above * (1.0F / width) - 0.5F;
        const Dual<2> crossing = exp(-squared(beyond));
        const bool branched = draw.y < buds && bud > 0.0F;
        const Dual<2> swell = mound(above - width, 0.5F * width, pixel);
        const Culm_node ringed = with<&Culm_node::swell, &Culm_node::ridge, &Culm_node::rim, &Culm_node::dust, &Culm_node::crossing, &Culm_node::veering>(held,
            max(held.swell, swell),
            max(held.ridge, swell * (branched ? branched_rise : rise)),
            max(held.rim, mound(above, 0.15F * width, pixel)),
            dusting * dust_reach > 0.0F ? max(held.dust, dusted()) : held.dust,
            max(held.crossing, crossing),
            crossing.value > held.crossing.value ? -2.0F / width * beyond.value * crossing.value : held.veering);
        const auto budded = [&]() __attribute__((always_inline)) {
            const Dual<2> turned = angle - (side + 0.5F * float(place & 1));
            const Dual<2> beside = (turned - metal::rint(turned.value)) * (math_tau * radius);
            const Dual<2> spear = exp(-squared((above - width - bud) / bud) - squared(beside * (2.0F / bud)));
            const Dual<2> run = shape_coverage(-above, width) * saturate(1.0F - above / pitch) * exp(-squared(beside / (0.4F * radius)));
            return with<&Culm_node::bud, &Culm_node::channel>(ringed, max(held.bud, spear), max(held.channel, run));
        };
        return branched ? budded() : ringed;
    });
}

// --- [STALK]

[[gnu::always_inline]] inline auto material_culm::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const uint stalk = branch(seed, held.element);
    const float3 normal = at.normal();
    const auto stem = at.coordinates();
    const Dual<2> angle = turn(stem[1], stem[2]);

    // --- [NODES]

    const bool downward = metal::abs(at.dy.x) > metal::abs(at.dx.x);
    const Surface_location within = held.unit.within;
    const float2 half_extent = float3(held.unit.half_extent).xy;
    const bool pieced = present(half_extent);
    const float walked = pieced ? metal::abs(downward ? within.dy.x : within.dx.x) : metal::length(downward ? held.site.dy : held.site.dx);
    const float laid = pieced ? 2.0F * half_extent.x : downward ? held.period.length.y : held.period.length.x;
    const Lattice_repeat beat =
        Lattice_repeat::fitted(Pattern_period(float2(laid * safe_div(metal::abs(downward ? at.dy.x : at.dx.x), walked), 0.0F), held.period.stretch), float2(nodes.spacing, 1.0F));
    const bool jointed = nodes.spacing * nodes.width > 0.0F;
    const Culm_node node = jointed ? nodes.around(stem[0], angle, radius, beat, at.footprint(), stalk) : Culm_node{};
    const Dual<2> crossing = node.crossing;
    const float2 sway = crossing.value * nodes.sway > 0.0F ? nodes.sway * (2.0F * unit_draws(int4(int2(metal::floor(at.point.yz / nodes.width)), 2, 0), stalk).xy - 1.0F) : float2(0.0F);

    // --- [STRANDS]

    const float3 heading = safe_normalize(float3(1.0F, -sway * node.veering));
    const Grain_point grain{length(stem[1], stem[2]), stem[0], stem[1] + crossing * sway.x, stem[2] + crossing * sway.y};
    const Dual<2> bundle = self_affine(grain.coordinates(), float3(fibers.length, fibers.bundle, fibers.bundle), fibers.hurst, branch(stalk, 3U)).height;
    const Dual<2> reach = length(grain.across, grain.through);
    const Dual<2> scale = 1.0F + bundle * fibers.fray / max(reach, fibers.bundle);
    const Grain_point frayed{grain.growth, grain.along, grain.across * scale, grain.through * scale};
    const Dual<2> depth = (radius - reach) / wall;
    const auto standing = [&](const float beyond) __attribute__((always_inline)) { return 1.0F - thinning * saturate(depth - beyond / wall); };
    const Lumen_sample cut = strands.crowding * strands.diameter > 0.0F
                                 ? strands.seen(frayed, normal.yz, fibers.length, branch(stalk, 4U), standing(0.0F), [&](const float beyond) { return standing(beyond).value; })
                                 : Lumen_sample{};
    const float inside = float(depth.value > 0.0F && depth.value < 1.0F);
    const Dual<2> share = saturate(cut.share) * inside;

    // --- [FACES]

    constexpr float membrane = 0.85F;
    constexpr float rind = 0.1F;
    const Dual<2> covered = skin_depth > 0.0F ? shape_coverage(radius - grain.growth - skin_depth) : Dual<2>();
    const Dual<2> lined = wall < radius ? smoothstep(membrane, 1.0F, depth) : Dual<2>();
    const Dual<2> outer = 1.0F - smoothstep(0.0F, rind, depth);
    const Dual<2> sealed = node.swell * lined;
    const Dual<2> exposed = hollow * inside * (1.0F - covered);
    const auto parted = [&] {
        const float number = metal::floor(at.point.x / beat.pitch.x);
        const float4 draw = unit_draws(int4(int(beat.wrapped(float2(number, 0.0F)).x), 3, 0, 0), stalk);
        const Dual<2> turned = angle - draw.y;
        const Dual<2> closing = 1.0F - squared(2.0F * (stem[0] / beat.pitch.x - number) - 1.0F);
        const Dual<2> beside = (turned - metal::rint(turned.value)) * (math_tau * radius);
        return draw.x < splitting ? outline_coverage(beside, (0.5F + 0.5F * draw.z) * split * closing) : Dual<2>();
    };
    const Dual<2> crack = jointed && splitting * split > 0.0F ? parted() : Dual<2>();
    const Dual<2> open = share * exposed;
    const Dual<2> sunken = cut.depth * exposed / max(cut.share, 1.0F);
    const Lumen_sample pore = Lumen_sample{open, sunken, lit_depth(sunken, inner_light(strands.diameter, light_spread * fibers.light_depth))}.crossed({crack, crack * metal::min(4.0F * split, wall)});
    const Dual<2> solid = saturate(mix(ground_density * (1.0F + bundle * fibers.contrast), Dual<2>(strand_density), max(share, covered)) * (1.0F / wall_density));

    // --- [COLOR]

    const float cloud = fibers.sample_mottle(grain.location(), branch(stalk, 5U));
    const float3 variety = float3(fibers.variety, fibers.soaking, fibers.hue) * triangular_quantile(unit_draws(int4(as_type<int>(held.element), 0, 0, 0), seed).xyz);
    const Dual<2> ridges = node.ridge + node.rim * nodes.lip + node.bud * (0.25F * nodes.bud) - node.channel * (nodes.groove * radius);
    const float raised = safe_div(ridges.value - pore.depth.value, strands.diameter);
    const float shade = metal::exp(variety.x + fibers.contrast * bundle.value) / surface_tone(held, fibers.cloud, raised, fibers.clouding, safe_div(cloud, fibers.clouding));
    const auto grown = [&](const packed_float3 color) { return toned(float3(color), shade, variety.z); };
    const float3 vascular = toned(float3(strand), shade * metal::exp(variety.y), variety.z);
    const float3 tissue = metal::mix(metal::mix(grown(ground), grown(lining), lined.value), grown(nodes.color), metal::max(crossing.value * (1.0F - lined.value), sealed.value));
    const float ridged = safe_div(node.ridge.value, metal::max(nodes.rise, nodes.branched_rise));
    const float3 bare = metal::mix(metal::mix(grown(skin), grown(nodes.color), ridged), grown(nodes.scar), metal::max(node.rim.value, node.bud.value));
    const float waxed = node.dust.value * covered.value;

    // --- [SURFACE]

    const float mouth = lumen_mouth(metal::length(normal.yz), 1.0F);
    const uint kind = sealed.value > 0.5F || (lined.value < 0.5F && node.swell.value > 0.5F) ? material_stalk_node : lined.value > 0.5F ? material_stalk_hollow : material_stalk_internode;
    const auto worn = with<&material_fibers::roughness, &material_fibers::diffuse_roughness>(
        fibers, mixed_roughness(mixed_roughness(fibers.roughness, skin_roughness, covered.value), 1.0F, waxed), metal::mix(fibers.diffuse_roughness, 1.0F, waxed));
    const Surface_state stalked = worn.faced(held,
        at,
        heading,
        {kind,
            {solid, pore},
            metal::mix(metal::mix(metal::mix(tissue, vascular, share.value), bare, covered.value), float3(nodes.bloom), waxed),
            lumen_light(vascular, mouth),
            mouth,
            ridges * outer + sealed * max(-stem[2], 0.0F) + bundle * (fibers.swelling * (1.0F - share)),
            1.0F - covered.value});

    // --- [AGE]

    const auto spotted = [&]() __attribute__((always_inline)) {
        const Surface_location unrolled = Surface_location::of({{{stem[0], angle * (math_tau * radius), Dual<2>()}}});
        return stains.settled(stalked.with<&Surface_state::stock>(unrolled), covered).with<&Surface_state::stock>(at);
    };
    return covered.value > 0.0F ? spotted() : stalked;
}

#endif
