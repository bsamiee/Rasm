#pragma once

#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/materials/weathering/frost.h"
#include "graphics/materials/weathering/handling.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_ice_gases = 2, material_ice_layers = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_ice_growth {
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between the way the ice grew and the way into the face, 0 for a sheet seen from above and 1.5708 for its cut edge");
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction it grew along the face, for a cut edge, 1.5708 down the picture");
#ifdef __METAL_VERSION__
    auto axis(const Surface_location at) const -> float3;
#endif
} material_ice_growth;

typedef struct material_ice_columns {
    float breadth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean breadth of a crystal across the way it grew, 0 for ice that shows none") USUAL(0.005F, 0.1F);
    float disorder PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Even crystals at 0 and strewn ones at 1");
    float parting PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width thaw opened between crystals, 0 for sound ice") USUAL(0.0001F, 0.003F);
    float groove PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of the groove along that opening") USUAL(0.0001F, 0.01F);
    float standing PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of the height a loosened crystal stands at") USUAL(0.0F, 0.01F);
    float whitening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light the air between loosened crystals turns back");
    uint32_t seed MEANING("Draw of the crystals");
} material_ice_columns;

typedef struct material_ice_gas {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between the places gas rose at, 0 for none") USUAL(0.01F, 1.0F);
    float diameter PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Median breadth of a bubble") USUAL(0.0005F, 0.4F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings the breadth reaches either side of the median");
    float stretch PARAMETER(parameter_unit_one, -0.98F, 100.0F, "Further length of a bubble the way the ice grew over its breadth, below 0 for discs pressed flat under the ice") USUAL(-0.95F, 20.0F);
    uint32_t layers PARAMETER(parameter_unit_one, 0, material_ice_layers, "Bubbles caught one after another as the ice grew past each place");
    float shallowest PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Growth at which the first was caught, over the whole");
    float deepest PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Growth at which the last was caught, over the whole");
    float drift PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Farthest a bubble lies from the line of its train") USUAL(0.0F, 0.1F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of an outline over its radius, where bubbles ran together");
    float frosting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light the frost on a bubble's wall turns back, 0 for a clear one");
    uint32_t seed MEANING("Draw of the places");
} material_ice_gas;

typedef struct material_ice_tubes {
    material_strands strands MEANING("Tubes of air drawn out behind the freezing front, along the way it moved");
    float from PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Clear ice the front left behind before the first of them") USUAL(0.002F, 0.02F);
    float to PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Ice it had left when the last of them closed") USUAL(0.005F, 0.1F);
    float frosting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a tube turns back");
} material_ice_tubes;

typedef struct material_ice_glaze {
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Water that froze again on every part of the face, 0 for none") USUAL(0.0001F, 0.001F);
    float level PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Height over the mean face up to which it filled the hollows and cuts");
    material_swell swell MEANING("Waves it froze in");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its face");
    uint32_t seed MEANING("Draw of its waves");
} material_ice_glaze;

typedef struct ROLE(substance, 0.5F) material_ice {
    material_units blocks MEANING("Cubes or blocks it froze or was sawn in, a sheet without end where no size is given");
    material_solid body MEANING("Clear and white ice, dirt, cracks and faces");
    material_ice_growth growth MEANING("Way the ice grew");
    material_ice_gas gas MEANING("Bubbles in trains and stacks, along the way it grew")[material_ice_gases];
    material_ice_tubes tubes;
    material_ice_columns columns;
    packed_float3 below COLOR("Color of what lies under the ice, linear Rec.709");
    float backing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light through the ice that lands on it, 0 leaving the ice clear to see through");
    material_scratches cuts MEANING("Cuts of skates and sleds");
    material_ice_glaze glaze MEANING("Melt that froze again over the cuts");
    material_frost frost;
    STAGE
} material_ice;

#ifdef __METAL_VERSION__

#include "embedded.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/relief.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/random/hash.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_ice_growth::axis(const Surface_location at) const -> float3 {
    const float2 turn = bearing(lean);
    return turn.x * at.normal() + turn.y * float3(bearing(heading), 0.0F);
}

// --- [CAUGHT_GAS]

static inline auto caught(const material_ice_gas gas, const material_ice_growth growth, const Surface_state held, const Embedded_body over) -> Embedded_body {
    const Surface_location at = held.stock;
    const float body = held.surface.thickness;
    const float index = held.surface.ior;
    const float2 turn = bearing(growth.lean);
    const float2 heading = bearing(growth.heading);
    const float drawn_out = 1.0F + gas.stretch;
    const float across_view = metal::length(float2(turn.x, turn.y * drawn_out));
    const float along_view = metal::length(float2(turn.x * drawn_out, turn.y));
    const float travel = turn.y * body;
    const auto risen = [&] {
        const uint field = branch(gas.seed, held.element);
        const float extent = 0.5F * (gas.diameter * metal::exp2(gas.spread) * metal::max(across_view, 1.0F) * (1.0F + gas.raggedness) + travel) + gas.drift;
        const Dual<2> uneven_rim = gas.raggedness > 0.0F ? undulation(at, float3(0.5F * gas.diameter), branch(field, 1U)) * (gas.raggedness / farthest_deviation) : Dual<2>();
        const auto train = [&](const Embedded_body above, const Boolean_element<2> seep) {
            const auto from_seep = seep.local * seep.radius;
            return fold(Steps<material_ice_layers>(gas.layers), above, [&](const uint layer, const Embedded_body found) {
                const float4 draw = unit_draws(pcg(uint4(seep.words.xy, layer, 2U)));
                const float grown = metal::mix(gas.shallowest, gas.deepest, (float(layer) + draw.x) / float(gas.layers));
                const float radius = 0.5F * gas.diameter * metal::exp2(gas.spread * (2.0F * draw.y - 1.0F));
                const auto offset = from_seep - (heading * (travel * (grown - 0.5F)) + gas.drift * (2.0F * draw.zw - 1.0F));
                const Dual<2> rim = length(dot(offset, heading) / (radius * across_view), dot(offset, float2(-heading.y, heading.x)) / radius) + uneven_rim;
                const float inside = metal::min(rim.value, 0.999F);
                const float mirrored = air_gap_reflectance(along_view * inside * metal::rsqrt(1.0F - inside * inside), index);
                const float share = coverage(rim - 1.0F).value * (1.0F - (1.0F - gas.frosting) * (1.0F - mirrored));
                return share > 0.0F ? found.behind(float3(1.0F), share, body * metal::mix(seep.draw.y, grown, turn.x)) : found;
            });
        };
        const float octaves = 2.0F * M_LN2_F * gas.spread;
        const float widened = octaves > 0.0F ? metal::sinh(octaves) / octaves : 1.0F;
        const float ratio = gas.diameter / gas.spacing;
        const float filled = metal::min(M_PI_4_F * float(gas.layers) * across_view * ratio * ratio * widened, 1.0F);
        const float middle = 0.5F * body * (gas.shallowest + gas.deepest);
        const auto joined = [&](const Embedded_body held_so_far, const Embedded_body next, const Boolean_level sieve) {
            return held_so_far.over(next, sieve.seen).behind(float3(1.0F), (1.0F - sieve.seen) * filled * gas.frosting, middle);
        };
        return over.over(boolean_fold<2>(Boolean_model{.share = 0.0F, .size = 2.0F * extent, .spacing = gas.spacing}, at, branch(field, 3U), Embedded_body{}, train, joined), 1.0F);
    };
    return gas.layers > 0U && metal::min3(gas.spacing, gas.diameter, body) > 0.0F ? risen() : over;
}

static inline auto drawn_behind(const material_ice_tubes held_air, const material_ice_growth growth, const Surface_state held, const Embedded_body over) -> Embedded_body {
    const Surface_location at = held.stock;
    const auto piped = [&] {
        const float2 heading = bearing(growth.heading);
        const float2 inward = growth.lean > 0.0F ? heading : -planar_normal(at, held.edge);
        const Dual<2> passed = growth.lean > 0.0F ? plane_axis(held.unit.within, float2(heading.x, -heading.y)) + metal::dot(metal::abs(heading), float3(held.unit.half_extent).xy) : -held.edge;
        const Strand_guide path{passed, plane_axis(at, float2(-inward.y, inward.x)), false};
        const float window =
            smootherstep(held_air.from, metal::mix(held_air.from, held_air.to, 0.25F), passed.value) * (1.0F - smootherstep(metal::mix(held_air.from, held_air.to, 0.75F), held_air.to, passed.value));
        const auto contact = [&] { return held_air.strands.drawn<material_strand_tooled, Strand_contact>(path).coverage(); };
        return window > 0.0F ? over.behind(float3(1.0F), window * held_air.frosting * contact(), held_air.from) : over;
    };
    return held_air.strands.active() && held_air.to > held_air.from && metal::isfinite(float(held.unit.half_extent.x)) ? piped() : over;
}

// --- [CRYSTALS]

struct Ice_crystal {
    Dual<2> wall;
    float run;
    float slope;
    uint key;
    float draw;

    static auto of(const material_ice_columns columns, const material_ice_growth growth, const Surface_state held) -> Ice_crystal {
        const Surface_location at = held.stock;
        const float3 along = growth.axis(at);
        const float3 pole = at.normal();
        const float3 side = safe_normalize(metal::cross(along, metal::abs(along.x) < 0.9F ? float3(1.0F, 0.0F, 0.0F) : float3(0.0F, 1.0F, 0.0F)));
        const float3 beside = metal::cross(along, side);
        const auto axis = [&](const float3 heading) { return Dual<2>(metal::dot(at.point, heading), at.differential(heading)) / columns.breadth; };
        const Place<2, 2, true> place{{{{axis(side), axis(beside)}}}, metal::float2x2(1.0F), int2(0), branch(columns.seed, held.element), 0U};
        const auto crystal = Cells<>{{}, columns.disorder, 0.0F}(place);
        const auto gap = crystal.nearest_wall().gap;
        const float closing = -metal::dot(gap.slope.x * side + gap.slope.y * beside, pole);
        return {
            .wall = crystal.border() * columns.breadth,
            .run = closing > 0x1p-7F ? metal::max(gap.value, 0.0F) * columns.breadth / closing : INFINITY,
            .slope = metal::sqrt(metal::max(1.0F - closing * closing, 0.0F)) / metal::max(closing, 0x1p-7F),
            .key = crystal.identity(),
            .draw = normal_quantile(unit_draws(uint2(branch(crystal.identity(), 4U))).x)
        };
    }

    auto seen_through(const material_ice_columns columns, const Surface_state held, const Embedded_body over) const -> Embedded_body {
        return run < held.surface.thickness ? over.behind(float3(1.0F), columns.whitening * air_gap_reflectance(slope, held.surface.ior), run) : over;
    }

    auto loosened(const material_ice_columns columns, const Surface_state held) const -> Surface_state {
        const float pixel = held.stock.footprint();
        const float seen = noise_visibility(pixel / columns.breadth);
        const Dual<2> mouth = mix(Dual<2>(metal::min(2.0F * columns.parting / columns.breadth, 1.0F)), coverage(wall - 0.5F * columns.parting), seen);
        const Dual<2> relief = (columns.standing * draw - exp(-squared(wall / columns.parting)) * columns.groove) * seen;
        const auto frosted = with<&metal_surface_properties::roughness>(beneath(held.surface, float3(1.0F)), 1.0F);
        return held.replaced(frosted, mouth * columns.whitening, held.constituent).with<&Surface_state::pieces>(held.pieces.parted(key, 0.0F)).raised(relief);
    }
};

// --- [WATER]

static inline auto afloat(const Surface_state held, const float3 color, const float share) -> Surface_state {
    const auto lit_below = [&] {
        const auto& ice = held.surface;
        const float landed = ice.transmission.a * share;
        const float4 passed = material_medium::of(ice).transmitted(2.0F * ice.thickness);
        const auto rest = with<&metal_surface_properties::transmission>(ice, float4(ice.transmission.rgb, safe_div(ice.transmission.a - landed, 1.0F - landed)));
        const auto water = overlaid(beneath(ice, color), passed.rgb, ice.ior, ice.roughness, ice.thickness);
        const Surface_state solid = held.with<&Surface_state::surface>(rest);
        return solid.replaced(water, landed, held.constituent).with<&Surface_state::height>(select(held.height, held.coat - ice.thickness, landed > 0.5F));
    };
    return share > 0.0F && held.surface.thickness > 0.0F ? lit_below() : held;
}

static inline auto refrozen(const Surface_state held, const material_ice_glaze glaze, const material_medium ice) -> Surface_state {
    const auto flooded = [&] {
        const Dual<2> top = max(held.coat + glaze.film, swelled(held.site, 0.0F, glaze.swell, leveled_melt, glaze.seed) + glaze.level);
        const Dual<2> depth = top - held.coat;
        const auto joined = with<&metal_surface_properties::specular>(held.surface, float4(held.surface.specular.rgb, 0.0F));
        const auto covered = overlaid(joined, ice.transmitted(2.0F * depth.value).rgb, ice.ior, glaze.roughness, metal::max((top - held.height).value, 0.0F));
        return held.with<&Surface_state::surface, &Surface_state::coat>(covered, top);
    };
    return glaze.film > 0.0F ? flooded() : held;
}

// --- [LAYERING]

inline auto material_ice::operator()(const Surface_state held) const -> Surface_state {
    const bool sawn = blocks.size.x > 0.0F;
    const Laid_unit laid = sawn ? blocks.laid(held) : Laid_unit{.state = held, .within = held.stock};
    const Surface_state frozen = laid.state >> body;
    const bool grained = columns.breadth > 0.0F;
    const bool loose = grained && columns.parting > 0.0F;
    const Ice_crystal crystal = loose ? Ice_crystal::of(columns, growth, frozen) : Ice_crystal{};
    const Embedded_body bubbles =
        fold(Steps<material_ice_gases>(), drawn_behind(tubes, growth, frozen, {}), [&](const uint index, const Embedded_body found) { return caught(gas[index], growth, frozen, found); });
    const Embedded_body within = loose ? crystal.seen_through(columns, frozen, bubbles) : bubbles;
    const Surface_state floating = within.seen_in(afloat(frozen, float3(below), backing), uint(material_solid_constituent_inclusion));
    const Surface_state thawed = loose ? crystal.loosened(columns, floating) : floating;
    const Surface_state skated = cuts.strokes.active() ? thawed >> cuts : thawed;
    const Surface_state finished = refrozen(skated, glaze, body.matrix) >> frost;
    return sawn ? laid.clipped(finished) : finished;
}

#endif
