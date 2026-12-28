#pragma once

#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/textiles/cordage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "log.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/ridges.h"
#include "graphics/materials/textiles/cloth.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_stalk : uint32_t { material_stalk_internode, material_stalk_node, material_stalk_hollow } material_stalk;

typedef struct ROLE(finish, 0.3F) material_poles {
    float radius PARAMETER(parameter_unit_meter, 0.001F, 5.0F, "Radius of a pole, that of the stalk or log cut into it") USUAL(0.005F, 0.15F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Farthest a pole is thinner than that, over the radius") USUAL(0.0F, 0.3F);
    float gap PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the thickest poles, touching at 0") USUAL(0.0F, 0.005F);
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the poles run in, toward their tips");
    float bow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest a pole strays sideways, over its radius") USUAL(0.0F, 0.2F);
    float bow_length PARAMETER(parameter_unit_meter, 0.01F, 100.0F, "Length over which it strays") USUAL(0.3F, 3.0F);
    float reversed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the poles laid with their tips the other way");
    float split PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the poles split in half and laid with the hollow in view");
    float wall PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Thickness of the wall a split shows, the radius for a solid pole") USUAL(0.003F, 0.02F);
    uint32_t seed SEED("Draw of the poles");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1>;
#endif
    STAGE
} material_poles;

typedef struct material_culm_nodes {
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

typedef struct ROLE(substance, 0.3F) material_culm {
    packed_float3 skin COLOR("Color of the glassy skin, linear Rec.709");
    float skin_depth PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth it reaches, 0 for a peeled stalk") USUAL(0.0F, 0.0005F);
    float skin_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the skin") USUAL(0.15F, 0.5F);
    packed_float3 ground COLOR("Color of the soft tissue between the strands, linear Rec.709");
    packed_float3 strand COLOR("Color of the strands of fiber that run through it");
    packed_float3 lining COLOR("Color of the membrane that lines the hollow");
    material_fibers fibers;
    material_culm_nodes nodes;
    material_spots stains MEANING("Mold and lichen that spot the skin of an old stalk");
    float radius PARAMETER(parameter_unit_meter, 0.001F, 0.5F, "Radius of the skin, that of the pole it fills") USUAL(0.01F, 0.08F);
    float wall PARAMETER(parameter_unit_meter, 0.0005F, 0.5F, "Thickness of the wall under it, the radius for a solid stalk") USUAL(0.005F, 0.02F);
    float size PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Median diameter of a strand") USUAL(0.0003F, 0.0015F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Halvings and doublings their diameters reach either side of the median") USUAL(0.0F, 0.6F);
    float disorder PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Farthest a strand stands from an even grid, in spacings") USUAL(0.1F, 0.3F);
    float crowding PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Strands on a square millimeter under the skin") USUAL(0.5F, 8.0F);
    float thinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of them missing at the inner face of the wall") USUAL(0.4F, 0.8F);
    float hollow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a strand its open vessels take") USUAL(0.05F, 0.3F);
    float ground_density PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Density of the soft tissue over that of water") USUAL(0.2F, 0.5F);
    float strand_density PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Density of a strand, and of the skin, over that of water") USUAL(0.8F, 1.4F);
    float splitting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lengths between nodes that split along the grain as they dried");
    float split PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Widest such a split opens, closing toward both nodes") USUAL(0.0003F, 0.003F);
    uint32_t seed SEED("Draw of the stalks");
    STAGE
} material_culm;

typedef struct ROLE(finish, 0.5F) material_lashing {
    material_cord cord MEANING("Twine, rope, wire or peel that ties a row of poles");
    uint32_t turns PARAMETER(parameter_unit_one, 0, 64, "Turns laid side by side, 0 for none");
    uint32_t crossed PARAMETER(parameter_unit_one, 0, 1, "1 where as many turns cross back over the first");
    float spacing PARAMETER(parameter_unit_meter, 0.001F, 100.0F, "Distance from one lashing to the next along the poles") USUAL(0.2F, 1.5F);
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the poles run in");
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.4F, "Angle the turns climb at as they cross a pole") USUAL(0.0F, 0.9F);
    float stray PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Farthest a lashing sits from its line on each pole, over the width of a turn") USUAL(0.0F, 1.0F);
    uint32_t seed SEED("Draw of the lashings");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1>;
#endif
    STAGE
} material_lashing;

#ifdef __METAL_VERSION__

struct Culm_node {
    Dual<2> swell = 0.0F;
    Dual<2> ridge MEANING("Meters the skin swells above the rim") = 0.0F;
    Dual<2> rim = 0.0F;
    Dual<2> dust = 0.0F;
    Dual<2> bud = 0.0F;
    Dual<2> channel = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [POLES]

inline auto material_poles::spacings() const -> metal::array<Pattern_steps, 1> { return {{{float2(bow_length, 0.0F), float2(0.0F, 2.0F * radius + gap), heading}}}; }

[[gnu::always_inline]] inline auto material_poles::operator()(const Surface_state held) const -> Surface_state {
    constexpr float lowest = 0.05F;
    const Pattern_steps row = spacings()[0];
    const Laid_rows course = Laid_rows::fitted(row.angle, row.along.x, row.up.y, held.period);
    const float2 point = held.stock.point.xy;
    const Laid_row pole = course.row(point, course.below(point, 0.0F), 0.0F, seed);
    const metal::float2x2 steps(held.stock.dx.xy, held.stock.dy.xy);
    const Dual<2> run = pole.along.pulled_back(steps);
    const Dual<2> across = pole.across.pulled_back(steps) - 0.5F * course.pitch;
    const float4 draw = unit_draws(pole.draw);
    const float4 laid = unit_draws(pcg(pole.draw));
    const float thick = radius * (1.0F - spread * draw.x);
    const float tip = laid.x < reversed ? -1.0F : 1.0F;
    const Dual<2> beside = across - (0.5F * bow * thick) * cospi(2.0F * (run / course.step + draw.y) - 0.5F);
    const float bore = metal::max(thick - wall, 0.0F);
    const auto arched = [&](const float reach) { return sqrt(max(reach * reach - beside * beside, lowest * lowest * reach * reach)); };
    const auto opened = [&] { return metal::abs(beside.value) < bore ? -arched(bore) : Dual<2>(); };
    const Dual<2> front = laid.y < split ? opened() : arched(thick);
    const float scale = radius / thick;
    const Surface_location stock = Surface_location::of({{{(run + draw.z * course.step) * (tip * scale), beside * scale, front * scale}}});
    const float seen = frequency_clamp(held.stock.footprint() / course.pitch);
    return held
        .with<&Surface_state::stock, &Surface_state::element, &Surface_state::edge, &Surface_state::contact>(
            stock, pole.draw.x, abs(beside) - thick, metal::max(course.pitch - 2.0F * metal::abs(beside.value), 0.0F))
        .raised((front - radius) * seen + hidden(across, 1.0F, seen));
}

// --- [NODES]

[[gnu::always_inline]] inline auto material_culm_nodes::around(const Dual<2> along, const Dual<2> angle, const float radius, const Lattice_repeat beat, const float pixel, const uint stalk) const
    -> Culm_node {
    const float pitch = beat.pitch.x;
    const float first = metal::rint(along.value / pitch) - 1.0F;
    const float side = unit_draws(uint2(stalk)).y;
    return fold(Steps<3U>(), Culm_node{}, [&](const uint index, const Culm_node held) -> Culm_node {
        const float number = first + float(index);
        const int place = int(beat.wrapped(float2(number, 0.0F)).x);
        const float4 draw = unit_draws(int4(place, 1, 0, 0), stalk);
        const Dual<2> above = along - (number + stray * (2.0F * draw.x - 1.0F)) * pitch;
        const auto dusted = [&] { return shape_coverage(above) * exp(min(above, 0.0F) / dust_reach) * dusting; };
        const bool branched = draw.y < buds && bud > 0.0F;
        const Dual<2> swell = mound(above - width, 0.5F * width, pixel);
        const Culm_node ringed{
            .swell = max(held.swell, swell),
            .ridge = max(held.ridge, swell * (branched ? branched_rise : rise)),
            .rim = max(held.rim, mound(above, 0.15F * width, pixel)),
            .dust = dusting * dust_reach > 0.0F ? max(held.dust, dusted()) : held.dust,
            .bud = held.bud,
            .channel = held.channel
        };
        const auto budded = [&] {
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
    const float drawn_out = downward ? safe_div(metal::abs(at.dy.x), metal::length(held.site.dy)) : safe_div(metal::abs(at.dx.x), metal::length(held.site.dx));
    const Lattice_repeat beat =
        Lattice_repeat::fitted(Pattern_period(float2((downward ? held.period.length.y : held.period.length.x) * drawn_out, 0.0F), held.period.stretch), float2(nodes.spacing, 1.0F));
    const bool jointed = nodes.spacing * nodes.width > 0.0F;
    const Culm_node node = jointed ? nodes.around(stem[0], angle, radius, beat, at.footprint(), stalk) : Culm_node{};
    const auto crossed = [&]() -> Dual<3> {
        const float number = metal::rint(at.point.x / beat.pitch.x);
        const float stray = nodes.stray * (2.0F * unit_draws(int4(int(beat.wrapped(float2(number, 0.0F)).x), 1, 0, 0), stalk).x - 1.0F);
        const Dual<3> beyond = (Dual<3>::variable(at.point.x, 0) - ((number + stray) * beat.pitch.x + 0.5F * nodes.width)) * (1.0F / nodes.width);
        return exp(-(beyond * beyond));
    };
    const Dual<3> node_profile = jointed ? crossed() : Dual<3>();
    const Dual<2> crossing = along(node_profile, at);
    const float2 sway = crossing.value * nodes.sway > 0.0F ? nodes.sway * (2.0F * unit_draws(int4(int2(metal::floor(at.point.yz / nodes.width)), 2, 0), stalk).xy - 1.0F) : float2(0.0F);

    // --- [STRANDS]

    const float3 heading = safe_normalize(float3(1.0F, -sway * node_profile.slope.x));
    const Grain_point grain{length(stem[1], stem[2]), stem[0], stem[1] + crossing * sway.x, stem[2] + crossing * sway.y};
    const Dual<2> bundle = relief_bands(grain.position(), float3(fibers.length, fibers.bundle, fibers.bundle), fibers.persistence, branch(stalk, 3U)).height;
    const Dual<2> reach = length(grain.across, grain.through);
    const Dual<2> scale = 1.0F + bundle * fibers.fray / max(reach, fibers.bundle);
    const Grain_point frayed{grain.growth, grain.along, grain.across * scale, grain.through * scale};
    const Dual<2> depth = (radius - reach) / wall;
    const auto standing = [&](const float beyond) { return 1.0F - thinning * saturate(depth - beyond / wall); };
    const Vessel_population strands{size, crowding, spread, disorder, 0.0F};
    const Dual_vector<2, 2> facing{{{normal.y, normal.z}}};
    const auto bundled = [&] { return vessels_seen(strands, frayed, facing, fibers.length, branch(stalk, 4U), standing(0.0F), [&](const float beyond) { return standing(beyond).value; }); };
    const Lumen_sample cut = crowding * size > 0.0F ? bundled() : Lumen_sample{};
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
    const Lumen_sample pore = Lumen_sample{open, cut.depth * exposed / max(cut.share, 1.0F)}.crossed({crack, crack * metal::min(4.0F * split, wall)});
    const Dual<2> solid = saturate(mix(ground_density * (1.0F + bundle * fibers.contrast), Dual<2>(strand_density), max(share, covered)) * (1.0F / wall_density));

    // --- [COLOR]

    const float cloud = fibers.sample_mottle(grain.location(), branch(stalk, 5U));
    const float2 piece = float2(fibers.variety, fibers.soaking) * triangular_quantile(unit_draws(int4(as_type<int>(held.element), 0, 0, 0), seed).xy);
    const float shade = metal::exp(piece.x + cloud + fibers.contrast * bundle.value);
    const auto toned = [&](const packed_float3 color) { return reflectance_scaled(float3(color), float3(shade)); };
    const float3 vascular = reflectance_scaled(float3(strand), float3(shade * metal::exp(piece.y)));
    const float3 tissue = metal::mix(metal::mix(toned(ground), toned(lining), lined.value), toned(nodes.color), metal::max(crossing.value * (1.0F - lined.value), sealed.value));
    const float ridged = safe_div(node.ridge.value, metal::max(nodes.rise, nodes.branched_rise));
    const float3 bare = metal::mix(metal::mix(toned(skin), toned(nodes.color), ridged), toned(nodes.scar), metal::max(node.rim.value, node.bud.value));
    const float waxed = node.dust.value * covered.value;

    // --- [SURFACE]

    const float mouth = lumen_mouth(metal::length(normal.yz), 1.0F);
    const auto face = with<&metal_surface_properties::base, &metal_surface_properties::ior, &metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(held.surface,
        float4(metal::mix(metal::mix(metal::mix(tissue, vascular, share.value), bare, covered.value), float3(nodes.bloom), waxed), 1.0F),
        cellulose_index,
        mixed_roughness(mixed_roughness(fibers.roughness, skin_roughness, covered.value), 1.0F, waxed),
        metal::mix(fibers.diffuse_roughness, 1.0F, waxed));
    const auto lumen = with<&metal_surface_properties::base, &metal_surface_properties::specular, &metal_surface_properties::roughness>(
        face, float4(lumen_light(vascular, mouth), 1.0F), float4(face.specular.rgb, face.specular.a * mouth), 1.0F);
    const auto finished = phase_mixed(face, lumen, pore.share.value);
    const Dual<2> ridges = node.ridge + node.rim * nodes.lip + node.bud * (0.25F * nodes.bud) - node.channel * (nodes.groove * radius);
    const Dual<2> relief = ridges * outer + sealed * max(-stem[2], 0.0F) + bundle * (fibers.swelling * (1.0F - share)) - pore.depth;
    const Dual<2> walls = mix(fibers.spread(at, heading, (1.0F - share.value) * (1.0F - covered.value)), Dual<2>(), pore.share);
    const uint kind = sealed.value > 0.5F || (lined.value < 0.5F && node.swell.value > 0.5F) ? material_stalk_node : lined.value > 0.5F ? material_stalk_hollow : material_stalk_internode;
    const Surface_state cut_open = Wood_sample::celled(held.with<&Surface_state::surface, &Surface_state::constituent>(finished, kind), solid, pore).raised(relief + walls);
    const Surface_state grown = cut_open.with<&Surface_state::height>(cut_open.height + fibers.tilted(at, heading, normal) * ((1.0F - pore.share.value) * (1.0F - covered.value)));

    // --- [AGE]

    const auto spotted = [&] {
        const Surface_location unrolled = Surface_location::of({{{stem[0], angle * (math_tau * radius), Dual<2>()}}});
        return stains.settled(grown.with<&Surface_state::stock>(unrolled), covered).with<&Surface_state::stock>(at);
    };
    return covered.value > 0.0F ? spotted() : grown;
}

// --- [LASHING]

inline auto material_lashing::spacings() const -> metal::array<Pattern_steps, 1> {
    const float turning = cord.strands > 1U && cord.turn != 0.0F ? metal::abs(cord.turn) : safe_div(1.0F, metal::abs(cord.strand.ply_twist), cord.strand.reach);
    return {{{float2(turning, 0.0F), float2(0.0F, spacing), heading + M_PI_2_F}}};
}

[[gnu::always_inline]] inline auto material_lashing::operator()(const Surface_state held) const -> Surface_state {
    const auto tied = [&] {
        const Cord_form form = cord.formed();
        const float width = 2.0F * form.breadth;
        const float strand = cord.strand.diameter;
        const Pattern_steps ties = spacings()[0];
        const Laid_rows rows = Laid_rows::fitted(ties.angle, ties.along.x, ties.up.y, held.period);
        const metal::float2x2 steps(held.site.dx.xy, held.site.dy.xy);
        const float2 run = rows.axes[0] * steps;
        const float rate = safe_div(metal::dot(float2(held.stock.dx.y, held.stock.dy.y), run), metal::length_squared(run));
        const float middle = metal::dot(held.site.point.xy, rows.axes[0]) - safe_div(held.stock.point.y, rate);
        const float2 climb = bearing(lean);
        const float tangent = climb.y / climb.x;
        const float half_turns = 0.5F * float(turns);
        const auto tie_at = [&](const float2 point) { return rows.row(point, rows.below(point, 0.0F), 0.5F, seed); };

        const auto near = [&](const float2 point, const metal::float2x2 footprint) {
            const Laid_row tie = tie_at(point);
            const Dual<2> beside(metal::dot(point, rows.axes[0]) - middle, rows.axes[0]);
            const float jitter = stray * width * (2.0F * unit_draws(tie.draw.x, held.element, 1U).x - 1.0F);
            const auto wound = [&](const uint layer) {
                const float side = 1.0F - 2.0F * float(layer);
                const Dual<2> offset = tie.across - jitter - beside * (side * tangent);
                const float slot = metal::floor(offset.value / width + half_turns - 0.5F);
                const Dual<2> lift = layer == 0U && crossed != 0U ? saturate(1.0F - abs(beside) * (tangent / (half_turns * width))) * (2.0F * form.rise) : Dual<2>();
                const auto laid = [&](const float place) {
                    return place >= 0.0F && place < float(turns) ? cord.sampled(form,
                                                                       {.along = tie.along * climb.x + tie.across * (side * climb.y),
                                                                           .across = (offset - (place + 0.5F - half_turns) * width) * climb.x,
                                                                           .heading = rows.axes * float2(climb.x, side * climb.y),
                                                                           .lift = lift,
                                                                           .key = pcg(uint3(tie.draw.y, layer, uint(place))).x,
                                                                           .pitch = width},
                                                                       footprint)
                                                                 : Cloth_sample{};
                };
                return stacked(laid(slot), laid(slot + 1.0F), footprint);
            };
            return crossed != 0U ? stacked(wound(0U), wound(1U), footprint) : wound(0U);
        };
        const auto far = [&](const float pixel) {
            const float band = outline_coverage(tie_at(held.site.point.xy).across.pulled_back(steps), 2.0F * half_turns * width).value;
            return cord.averaged(form, rows.axes[0]) * metal::mix(metal::min(2.0F * half_turns * width / rows.pitch, 1.0F), band, frequency_clamp(pixel / rows.pitch));
        };
        return sample_filtered_cloth<3U>(held.site, metal::min(width, strand), near, far).bedded(held.with<&Surface_state::stock>(held.site)).with<&Surface_state::stock>(held.stock);
    };
    return turns > 0U && spacing * cord.strand.diameter > 0.0F ? tied() : held;
}

#endif
