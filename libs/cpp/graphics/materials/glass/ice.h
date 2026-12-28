#pragma once

#include "graphics/materials/layouts/units.h"
#include "graphics/materials/loss.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/embedded.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/materials/weathering/handling.h"
#include "graphics/materials/weathering/liquids.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_ice_swarms = 2, material_ice_layers = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_ice_growth {
    float lean PARAMETER(parameter_unit_radian,
        0.0F,
        1.5708F,
        "Angle between the way the ice grew and the way into its stock, 0 for a sheet seen from above and 1.5708 for its sawn edge. A placement that turns the stock leaves it alone");
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction it grew along that face, 1.5708 down the picture");
#ifdef __METAL_VERSION__
    auto axis() const -> float3;
    auto frame() const -> metal::float3x3;
    auto grown(const Surface_state held) const -> Dual<2>;
#endif
} material_ice_growth;

typedef struct ROLE(finish, 0.3F) material_ice_bubbles {
    material_ice_growth growth MEANING("Way the ice grew past them");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between the places gas rose at, 0 for none") USUAL(0.01F, 1.0F);
    float diameter PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Median breadth of a bubble") USUAL(0.0005F, 0.4F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings the breadth reaches either side of the median");
    float stretch PARAMETER(parameter_unit_one, -0.98F, 100.0F, "Further length of a bubble the way the ice grew over its breadth, below 0 for discs pressed flat under the ice") USUAL(-0.95F, 20.0F);
    uint32_t layers PARAMETER(parameter_unit_one, 0, material_ice_layers, "Bubbles caught one after another as the ice grew past each place");
    float shallowest PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Ice grown when the first was caught") USUAL(0.0F, 0.3F);
    float deepest PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Ice grown when the last was caught") USUAL(0.02F, 0.8F);
    float drift PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Farthest a bubble lies from the line of its train") USUAL(0.0F, 0.1F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of an outline over its radius, where bubbles ran together");
    float frosting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light the frost on a bubble's wall turns back, 0 for a clear one");
    uint32_t seed MEANING("Draw of the places");
    STAGE
} material_ice_bubbles;

typedef struct ROLE(finish, 0.05F) material_ice_tubes {
    material_ice_growth growth MEANING("Way the front moved, a lean of 0 taking it inward from every side of the piece");
    material_strands strands MEANING("Tubes of air drawn out behind the freezing front, along the way it moved");
    float from PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Clear ice the front left behind before the first of them") USUAL(0.002F, 0.02F);
    float to PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Ice it had left when the last of them closed") USUAL(0.005F, 0.1F);
    float frosting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a tube turns back");
    STAGE
} material_ice_tubes;

typedef struct ROLE(wear, 0.3F) material_ice_candling {
    material_ice_growth growth MEANING("Way the crystals grew");
    float breadth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean breadth of a crystal across the way it grew") USUAL(0.005F, 0.1F);
    float disorder PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Even crystals at 0 and strewn ones at 1");
    float parting PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width thaw opened between crystals, 0 for sound ice") USUAL(0.0001F, 0.003F);
    float groove PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of the groove along that opening") USUAL(0.0001F, 0.01F);
    float standing PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of the height a loosened crystal stands at") USUAL(0.0F, 0.01F);
    float whitening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light the air between loosened crystals turns back");
    uint32_t seed MEANING("Draw of the crystals");
    STAGE
} material_ice_candling;

typedef struct ROLE(substance, 0.5F) material_ice {
    material_units blocks MEANING("Cubes or blocks it froze or was sawn in, a sheet without end where no size is given");
    material_solid body MEANING("Clear and white ice, dirt, cracks and faces");
    material_ice_tubes tubes;
    material_ice_bubbles bubbles MEANING("Trains, stacks and scattered bubbles")[material_ice_swarms];
    material_ice_candling candling;
    material_backing below MEANING("Water, pad or bed under the ice");
    material_scratches cuts MEANING("Cuts of skates and sleds");
    material_liquid glaze MEANING("Melt that froze again over the cuts, none where its body is not stated");
    STAGE
} material_ice;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/relief.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GROWTH]

inline auto material_ice_growth::axis() const -> float3 {
    const float2 turn = bearing(lean);
    return float3(turn.y * bearing(heading), turn.x);
}

inline auto material_ice_growth::frame() const -> metal::float3x3 {
    const float3 along = axis();
    const float3 side = metal::normalize(metal::cross(along, metal::abs(along.x) < 0.9F ? float3(1.0F, 0.0F, 0.0F) : float3(0.0F, 1.0F, 0.0F)));
    return metal::float3x3(side, metal::cross(along, side), along);
}

[[gnu::always_inline]] inline auto material_ice_growth::grown(const Surface_state held) const -> Dual<2> {
    constexpr float3 inward(1.0F, -1.0F, -1.0F);
    const float3 along = axis();
    const float3 half_extent(held.unit.half_extent);
    return present(half_extent.xy) ? (held.unit.within * inward).along(along) + metal::dot(metal::abs(along.xy), half_extent.xy) : held.stock.along(along);
}

// --- [CAUGHT_GAS]

[[gnu::always_inline]] inline auto material_ice_bubbles::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint visits = 512U;
    constexpr uint lanes = 4U;
    constexpr float level = 0x1p-7F;
    const Surface_location at = held.stock;
    const float body = held.surface.thickness;
    const float index = held.surface.ior;
    const auto risen = [&] {
        const float pixel = at.footprint();
        const metal::float3x3 frame = growth.frame();
        const float3 pole = at.normal();
        const float3 way = pole * frame;
        const float turned = metal::length(way.xy);
        const float3 heading = turned > level ? (frame[2] - way.z * pole) / turned : frame[0];
        const float3 across = metal::cross(pole, heading);
        const float drawn_out = 1.0F + stretch;
        const float across_view = metal::length(float2(way.z, turned * drawn_out));
        const float along_view = metal::length(float2(way.z * drawn_out, turned));
        const float largest = 0.5F * diameter * metal::exp2(spread) * (1.0F + raggedness);

        const float2 start = (at.point * frame).xy;
        const float2 end = start + body * way.xy;
        const float reach = largest + drift + pixel;
        const Cell_window<2> window = Cell_window<2>::between(int2(metal::floor((metal::min(start, end) - reach) / spacing)), int2(metal::floor((metal::max(start, end) + reach) / spacing)), visits);
        const int2 last = window.low + int2(window.extent) - 1;
        const uint field = branch(seed, held.element);
        const float front = growth.grown(held).value;
        const float seen = frequency_clamp(pixel / diameter);
        const Wander outline = raggedness > 0.0F && seen > 0.0F ? wander(at.point, 0.5F * diameter, brownian, 1.0F, pixel, branch(field, 1U)) : Wander{};

        const auto train = [&](const uint place, const Embedded_body before) {
            const int2 step = window[place];
            const int2 cell = metal::select(step, window.low + last - step, way.xy < 0.0F);
            const uint4 words = hashed(cell, field);
            const float2 seep = (float2(cell) + unit_draws(words).xy) * spacing - start;
            return fold(Steps<material_ice_layers>(layers), before, [&](const uint layer, const Embedded_body found) {
                const float4 draw = unit_draws(words.x, words.y, layer, 2U);
                const float caught = metal::mix(shallowest, deepest, (float(layer) + draw.x) / float(layers));
                const float radius = 0.5F * diameter * metal::exp2(spread * (2.0F * draw.y - 1.0F));
                const float3 middle = frame * float3(seep + drift * (2.0F * draw.zw - 1.0F), caught - front);
                const float below = metal::dot(middle, pole);
                const auto offset = [&](const float3 side) { return with<&Dual<2>::value>(at.along(side), -metal::dot(middle, side)); };
                const auto rim_of = [&] {
                    const Dual<2> round = length(offset(heading) / (radius * across_view), offset(across) / radius);
                    return raggedness > 0.0F ? round + along(outline.relief(int((words.z + layer) % lanes)), at) * (raggedness / (farthest_deviation * outline.deviation)) : round;
                };
                const auto lit = [&] {
                    const Dual<2> rim = rim_of();
                    const float inside = metal::clamp(rim.value, 0.0F, 0.999F);
                    const float mirrored = air_gap_reflectance(along_view * inside * metal::rsqrt(1.0F - inside * inside), index);
                    return found.behind(float3(1.0F), coverage(rim - 1.0F).value * (1.0F - (1.0F - frosting) * (1.0F - mirrored)), below);
                };
                return below > 0.0F && below < body ? lit() : found;
            });
        };
        const Embedded_body drawn = seen > 0.0F ? fold(Steps<visits>(window.count()), Embedded_body{}, train) : Embedded_body{};

        const float octaves = 2.0F * M_LN2_F * spread;
        const float widened = octaves > 0.0F ? metal::sinh(octaves) / octaves : 1.0F;
        const float span = deepest - shallowest;
        const float passed = float(layers) * metal::min(safe_div(body, span, float(INFINITY)), 1.0F / metal::max(metal::abs(way.z), FLT_EPSILON));
        const float ratio = diameter / spacing;
        const float filled = 1.0F - metal::exp(-M_PI_4_F * passed * across_view * ratio * ratio * widened);
        const float middle = metal::clamp((0.5F * (shallowest + deepest) - front) / metal::max(way.z, level), 0.0F, 0.5F * body);
        return Embedded_body{}.over(drawn, seen).behind(float3(1.0F), (1.0F - seen) * filled * frosting, middle).seen_in(held, uint(material_solid_constituent_inclusion));
    };
    return layers > 0U && metal::min3(spacing, diameter, body) > 0.0F ? risen() : held;
}

[[gnu::always_inline]] inline auto material_ice_tubes::operator()(const Surface_state held) const -> Surface_state {
    constexpr float eased = 0.25F;
    const auto piped = [&] {
        const Surface_location at = held.stock;
        const bool one_way = growth.lean > 0.0F;
        const Dual<2> passed = one_way ? growth.grown(held) : -held.edge;
        const float2 inward = one_way ? bearing(growth.heading) : -planar_normal(at, held.edge);
        const float window = smootherstep(from, metal::mix(from, to, eased), passed.value) * (1.0F - smootherstep(metal::mix(to, from, eased), to, passed.value));
        const auto drawn = [&] {
            const Strand_guide path{passed, plane_axis(at, float2(-inward.y, inward.x)), false};
            const float share = window * frosting * strands.drawn<material_strand_tooled, Strand_contact>(path).coverage();
            return Embedded_body{}.behind(float3(1.0F), share, metal::min(from, held.surface.thickness)).seen_in(held, uint(material_solid_constituent_inclusion));
        };
        return window > 0.0F ? drawn() : held;
    };
    return strands.active() && to > from && (growth.lean > 0.0F || held.edge.value > -FLT_MAX) ? piped() : held;
}

// --- [THAW]

[[gnu::always_inline]] inline auto material_ice_candling::operator()(const Surface_state held) const -> Surface_state {
    constexpr float level = 0x1p-7F;
    const auto loosened = [&] {
        const Surface_location at = held.stock;
        const metal::float3x3 frame = growth.frame();
        const Place<2, 2, true> place{{{{at.along(frame[0]) / breadth, at.along(frame[1]) / breadth}}}, metal::float2x2(1.0F), int2(0), branch(seed, held.element), 0U};
        const auto crystal = Cells<>{{}, disorder, 0.0F}(place);
        const auto gap = crystal.nearest_wall().gap;
        const float closing = -metal::dot(frame[0] * gap.slope.x + frame[1] * gap.slope.y, at.normal());
        const float run = closing > level ? metal::max(gap.value, 0.0F) * breadth / closing : INFINITY;
        const float slope = metal::sqrt(metal::max(1.0F - closing * closing, 0.0F)) / metal::max(closing, level);
        const Embedded_body through = run < held.surface.thickness ? Embedded_body{}.behind(float3(1.0F), whitening * air_gap_reflectance(slope, held.surface.ior), run) : Embedded_body{};
        const Surface_state deep = through.seen_in(held, uint(material_solid_constituent_inclusion));

        const uint key = crystal.identity();
        const Dual<2> wall = crystal.border() * breadth;
        const float seen = frequency_clamp(at.footprint() / breadth);
        const Dual<2> mouth = mix(Dual<2>(metal::min(2.0F * parting / breadth, 1.0F)), coverage(wall - 0.5F * parting), seen);
        const Dual<2> relief = (standing * normal_quantile(unit_draws(key, 4U).x) - exp(-squared(wall / parting)) * groove) * seen;
        const auto frosted = with<&metal_surface_properties::roughness>(beneath(deep.surface, float3(1.0F)), 1.0F);
        return deep.replaced(frosted, mouth * whitening, held.constituent).with<&Surface_state::pieces>(held.pieces.parted(key, 0.0F)).raised(relief);
    };
    return metal::min(breadth, parting) > 0.0F ? loosened() : held;
}

// --- [LAYERING]

[[gnu::always_inline]] inline auto material_ice::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state frozen = recessed(blocks.laid(held)) >> body >> tubes >> bubbles >> candling >> below;
    const Surface_state cut = cuts.strokes.active() ? worn_by(frozen, cuts) : frozen;
    return pierced(glaze.body.ior > 0.0F ? cut >> glaze : cut);
}

#endif
