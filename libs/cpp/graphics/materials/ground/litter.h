#pragma once

#include "graphics/materials/aggregates/heap.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/organic/leaf.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/response.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/blades.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_fallen_leaf {
    material_leaf leaf MEANING("The leaf as it left its tree, a needle or a blade of grass being one without side veins");
    material_heap heap MEANING("How many lie there, and how they lie on one another");
    field_response fading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its green gone, by the years since it fell. That of the leaf where it holds no point")
        FOLLOWS(parameter_unit_year, 0.0F, 100.0F);
    field_response dying PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it dead and brown, by those years. That of the leaf where it holds no point") FOLLOWS(parameter_unit_year, 0.0F, 100.0F);
    field_response rotting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tissue between its finest veins gone, by those years. That of the leaf where it holds no point")
        FOLLOWS(parameter_unit_year, 0.0F, 100.0F);
    material_guide pace PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Times faster leaves turned and rotted here, as in damp shade or on a dry crown, once where it follows no field");
    float curl PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn of a margin toward the upper face once the leaf is dry, past a quarter turn rolling over it") USUAL(0.2F, 2.0F);
    float lift PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Largest height of a dry tip above the foot, over the length") USUAL(0.02F, 1.0F);
    float turned PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share that lies with the lower face up, arched where the others are cupped");
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its tissue that air fills once dry, which water can take") USUAL(0.4F, 0.8F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of the pace at which leaves turn and rot") USUAL(0.2F, 0.8F);
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto behind() const -> float;

    auto reach(const float beyond) const -> Heap_reach;

    auto rested(const Heaped piece, const Dual<2> along, const Dual<2> across, const float dryness) const -> struct Fallen_shape;

    auto over(const Surface_state beneath, const Heaped piece, const struct Fallen fallen) const -> Surface_state;
#endif
} material_fallen_leaf;

ROWS(material_fallen_leaf);

typedef struct material_debris {
    material_piece piece MEANING("Twig, scrap of bark, chip, straw or husk");
    material_matrix matrix MEANING("What it is made of, its figure drawn along the piece");
    material_heap heap MEANING("How many lie there, and how they lie on one another");
    field_response color COLOR("Color of its face, by the years it has lain there. That of the matrix where it holds no point") FOLLOWS(parameter_unit_year, 0.0F, 100.0F);
    float grain PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Length of its figure along the piece over its width") USUAL(1.0F, 20.0F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of tone between pieces") USUAL(0.05F, 0.4F);
#ifdef __METAL_VERSION__
    auto over(const Surface_state beneath, const Heaped piece, const struct Fallen fallen) const -> Surface_state;
#endif
} material_debris;

ROWS(material_debris);

typedef struct ROLE(wear, 0.5F) material_litter {
    material_fallen_leaf_rows leaves MEANING("Kinds of leaf, needle and grass, each with its own share of the ground");
    material_debris_rows debris MEANING("Kinds of twig, bark, chip and straw among them");
    float age PARAMETER(parameter_unit_year, 0.0F, 100.0F, "Years since the first of them fell, those on top having come last") USUAL(0.0F, 3.0F);
    float moisture PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of their pores water fills. Wet ones lie flat on what is beneath, dry ones curl away from it");
    float blown PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the leaves wind or a broom took away again, leaving their stain");
    packed_float3 tannin COLOR("Color a white ground takes from what leaches out of them");
    float staining PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Depth of that stain, 1 for the color itself") USUAL(0.0F, 1.0F);
    float leaching PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance past a leaf over which stain and damp fall to a third") USUAL(0.0F, 0.01F);
    STAGE
} material_litter;

#ifdef __METAL_VERSION__

struct Fallen_shape {
    material_leaf_outline outline;
    Surface_location own;
    Dual<2> edge;
    Dual<2> rise;
    bool under;
    bool whole;
};

struct Fallen {
    float moisture;
    float age;
    float seen;
    float spread;

    auto dryness() const -> float { return 1.0F - moisture; }

    auto years(const material_heap heap, const Heaped piece) const -> float { return age * (1.0F - safe_div(piece.foot, heap.depth)); }

    auto laid(const Surface_state beneath, const Surface_state top, const Heaped piece, const material_heap heap, const Dual<2> edge, const Dual<2> rise, const float body) const -> Surface_state {
        constexpr float overhang = 0.004F;
        const Surface_location at = beneath.stock;
        const Dual<2> resting = beneath.coat * metal::mix(heap.draping, 1.0F, moisture) + heap.standoff + piece.foot * dryness() + rise;
        const float gap = metal::max(resting.value - beneath.coat.value, 0.0F);
        const float lip = metal::min(0.5F * gap, overhang);
        const float2 outward = planar_normal(at, edge) * (lip * metal::exp(metal::min(safe_div(edge.value, lip), 0.0F)));
        const float2 shifted(metal::dot(outward, safe_normalize(at.dx.xy)), metal::dot(outward, safe_normalize(at.dy.xy)));
        const Dual<2> height = max(resting, beneath.coat + body) + top.height;
        const Dual<2> area = spread > 0.0F ? Dual<2>(spread) : with<&Dual<2>::value>(shape_coverage(edge), top.surface.opacity) * seen;
        const Surface_state piled = top.with<&Surface_state::surface,
            &Surface_state::stock,
            &Surface_state::height,
            &Surface_state::coat,
            &Surface_state::edge,
            &Surface_state::displacement,
            &Surface_state::contact,
            &Surface_state::moisture,
            &Surface_state::age,
            &Surface_state::element,
            &Surface_state::constituent>(
            with<&metal_surface_properties::opacity>(top.surface, 1.0F), at, height, height, edge, shifted, gap, Dual<2>(moisture), years(heap, piece), piece.name, 1U + piece.kind);
        return area.value > 0.0F ? covered(beneath, piled, area) : beneath;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LEAF]

inline auto material_fallen_leaf::behind() const -> float {
    const material_leaf_outline outline = leaf.outline;
    const float outermost = 0.5F * float(metal::max(outline.lobes, 1U) - 1U) * outline.spread;
    return metal::max(outline.stalk, outline.length * metal::max(-metal::cos(outermost), 0.0F) + 0.5F * outline.width * float(outermost > 0.0F));
}

inline auto material_fallen_leaf::reach(const float beyond) const -> Heap_reach {
    const material_leaf_outline outline = leaf.outline;
    const float middle = 0.5F * float(metal::max(outline.lobes, 1U) - 1U);
    const float aside = outline.length * metal::sin(metal::min(middle * outline.spread, M_PI_2_F));
    const float lobes = fold(Steps<material_leaf_lobes>(outline.lobes), 0.0F, [&](const uint lobe, const float held) {
        return held + metal::powr(outline.dwindling, 2.0F * metal::floor(metal::abs(float(lobe) - middle)));
    });
    const float area = Blade_profile{outline.widest, outline.slimness}.mean_width() * outline.width * outline.length * metal::max(lobes, 1.0F);
    return {behind() + outline.length, outline.width + 2.0F * (metal::max3(aside, metal::abs(outline.bow), outline.stalk_swing()) + outline.tooth), area, outline.tooth, beyond};
}

inline auto material_fallen_leaf::rested(const Heaped piece, const Dual<2> along, const Dual<2> across, const float dryness) const -> Fallen_shape {
    struct Rolled {
        Dual<2> across;
        Dual<2> rise;
        bool over;
    };

    constexpr float steepest = 0.998F;
    const float4 draw = piece.drawn(1U);
    const float inverse = 1.0F / piece.size;
    const float swung = 2.0F * piece.drawn(2U).y - 1.0F;
    const auto outline = with<&material_leaf_outline::foot, &material_leaf_outline::direction, &material_leaf_outline::bow, &material_leaf_outline::stalk_bend>(
        leaf.outline, float2(0.0F), 0.0F, leaf.outline.bow * (2.0F * draw.z - 1.0F), leaf.outline.stalk_bend * swung);
    const bool fallen = draw.x < turned;
    const float turn = curl * dryness * metal::mix(0.5F, 1.0F, draw.y);
    const float radius = safe_div(0.5F * reach(0.0F).width, turn);
    const Dual<2> run = along * inverse - behind();
    const Dual<2> aside = across * inverse;
    const auto rolled = [&] {
        const Dual<2> sine = min(abs(aside) * (1.0F / radius), steepest);
        const float cosine = metal::sqrt(1.0F - sine.value * sine.value);
        const float bend = 1.0F / (cosine * cosine * cosine);
        const Dual<2> angle = sine.mapped(metal::asin(sine.value), 1.0F / cosine, sine.value * bend);
        const Dual<2> level = sine.mapped(cosine, -sine.value / cosine, -bend);
        const float side = metal::copysign(1.0F, aside.value);
        const Dual<2> lapped = (M_PI_F - angle) * (radius * side);
        const bool over = !fallen && turn > M_PI_2_F && outline.laid(flat_location(run, lapped)).margin.value < 0.0F;
        const float ridge = 1.0F - metal::cos(metal::min(turn, M_PI_2_F));
        const Dual<2> cupped = over ? 1.0F + level : 1.0F - level;
        return Rolled{over ? lapped : angle * (radius * side), (fallen ? ridge - cupped : cupped) * radius, over};
    };
    const Rolled lying = radius > 0.0F ? rolled() : Rolled{aside, Dual<2>(), false};
    const Surface_location own = flat_location(run, lying.across);
    const Leaf_place blade = outline.laid(own);
    const Dual<2> bladed = radius > 0.0F ? max(blade.margin, abs(aside) - steepest * radius) : blade.margin;
    const Dual<2> edge = outline.stalk * leaf.veins.midrib > 0.0F ? min(bladed, blade.stalk(leaf.veins.midrib)) : bladed;
    const Dual<2> climbed = heap.blades > 1U ? blade.run * (2.0F - blade.run) : squared(blade.run);
    const bool whole = blade.outward.value < 1.0F - outline.notch && leaf.damage.grazing + leaf.damage.skeleton <= 0.0F && rotting.knots.count == 0U;
    return {outline, own, edge * piece.size, (lying.rise + climbed * (lift * dryness * draw.w * outline.length)) * piece.size, fallen || lying.over, whole};
}

inline auto material_fallen_leaf::over(const Surface_state beneath, const Heaped piece, const Fallen fallen) const -> Surface_state {
    constexpr float damp = 0.005F;
    const Surface_location at = beneath.stock;
    const float dryness = fallen.dryness();
    const Fallen_shape rest = rested(piece, piece.along(at), piece.across(at), dryness);
    const float low = damp / (damp + metal::max(rest.rise.value, 0.0F));
    const float hurried = guided(pace, at.point.xy, at.footprint(), 1.0F);
    const float exposed = hurried * fallen.years(heap, piece) * lognormal(variety, normal_quantile(piece.drawn(2U).x)) * (1.0F + low);
    const auto answered = [&](const field_response answer, const float otherwise) { return answer.knots.count > 0U ? metal::saturate(answer(exposed).x) : otherwise; };
    const auto veins = with<&material_venation::seed>(leaf.veins, branch(leaf.veins.seed, piece.name));
    const auto form = with<&material_leaf_form::cup, &material_leaf_form::ripple>(leaf.form, leaf.form.cup * dryness, leaf.form.ripple * dryness);
    const auto turning = with<&material_senescence::fading, &material_senescence::dying>(leaf.senescence, answered(fading, leaf.senescence.fading), answered(dying, leaf.senescence.dying));
    const auto damage = with<&material_leaf_damage::skeleton>(leaf.damage, answered(rotting, leaf.damage.skeleton));
    const auto own = with<&material_leaf::outline, &material_leaf::veins, &material_leaf::form, &material_leaf::senescence, &material_leaf::damage, &material_leaf::beneath>(
        leaf, rest.outline, veins, form, turning, damage, uint(rest.under));
    const Surface_state formed = own(beneath.with<&Surface_state::stock, &Surface_state::height, &Surface_state::coat>(rest.own, Dual<2>(), Dual<2>()));
    const Surface_state top = formed.with<&Surface_state::height, &Surface_state::pores>(formed.height * piece.size, porosity);
    const float steepness = (lift * lift + curl * curl) * dryness * dryness / 3.0F;
    return fallen.laid(beneath, top, piece, heap, max(formed.edge * piece.size, rest.edge), fallen.spread > 0.0F ? at.hidden(steepness) : rest.rise, leaf.thickness);
}

// --- [DEBRIS]

inline auto material_debris::over(const Surface_state beneath, const Heaped piece, const Fallen fallen) const -> Surface_state {
    constexpr float apart = 10.0F;
    constexpr float thinnest = 0.0002F;
    const Surface_location at = beneath.stock;
    const Dual<2> along = piece.along(at);
    const Dual<2> across = piece.across(at);
    const Heaped_section shape = this->piece.section(piece, along, across);
    const float4 draw = piece.drawn(2U);
    const float3 shift = apart * piece.drawn(4U).xyz;
    const Surface_location own = flat_location(along * (1.0F / grain), across, shift);
    const float3 face = color.knots.count > 0U ? color(fallen.years(heap, piece)).rgb : float3(matrix.body.solved().color);
    const float tone = lognormal(variety, normal_quantile(draw.y));
    const auto made = with<&material_matrix::body>(matrix, with<&material_constituent::color>(matrix.body, metal::saturate(face * tone)));
    const Surface_state formed =
        made.formed(beneath.with<&Surface_state::stock, &Surface_state::height, &Surface_state::coat, &Surface_state::wear>(own, Dual<2>(), Dual<2>(), 0.0F), Matrix_face{}).surface();
    const float2 slopes(this->piece.tilt, 2.0F * safe_div(this->piece.thickness, this->piece.width * this->piece.length));
    const Dual<2> rise = fallen.spread > 0.0F ? at.hidden(metal::length_squared(slopes) / 3.0F) : shape.rise;
    return fallen.laid(beneath, formed, piece, heap, shape.edge + this->piece.broken(piece, own), rise, metal::max(0.25F * this->piece.thickness * piece.size, thinnest));
}

// --- [LITTER]

inline auto material_litter::operator()(const Surface_state ground) const -> Surface_state {
    struct Laying {
        Surface_state state;
        float covered;
    };

    constexpr float faintest = 0.001F;
    const Surface_location at = ground.stock;
    const float beyond = 2.0F * leaching;
    const uint species = leaves.count;
    const Steps<field_rows_limit> kinds(species + debris.count);
    const auto chosen = [&](const uint kind, const auto fallen_leaf, const auto fallen_piece) { return kind < species ? fallen_leaf(leaves.first[kind]) : fallen_piece(debris.first[kind - species]); };
    const auto heap_of = [&](const uint kind) {
        return chosen(kind, [](const device material_fallen_leaf& leaf) { return material_heap(leaf.heap); }, [](const device material_debris& scrap) { return material_heap(scrap.heap); });
    };
    const auto reach_of = [&](const uint kind) {
        return chosen(kind, [&](const device material_fallen_leaf& leaf) { return leaf.reach(beyond); }, [&](const device material_debris& scrap) { return scrap.piece.reach(beyond); });
    };
    const auto section = [&](const Heaped piece, const Dual<2> along, const Dual<2> across) {
        const auto rested = [&](const device material_fallen_leaf& leaf) {
            const Fallen_shape shape = leaf.rested(piece, along, across, 1.0F - moisture);
            return Heaped_section{shape.edge, shape.rise, piece.drawn(3U).x >= blown, shape.whole};
        };
        return chosen(piece.kind, rested, [&](const device material_debris& scrap) { return scrap.piece.section(piece, along, across); });
    };
    const auto left = [&](const uint kind) { return heap_of(kind).unseen(at, reach_of(kind)) * (kind < species ? 1.0F - blown : 1.0F); };
    const Heap heap = fold(kinds, Heap{}, [&](const uint kind, const Heap held) { return heap_of(kind).laid(held, at, reach_of(kind), kind, section); });
    const uint count = heap.shown();
    const float load = fold(kinds, 0.0F, [&](const uint kind, const float held) { return held + left(kind); });
    const float hidden_area = -expm1(-load);
    const uint spreads = load > faintest && !heap.sealed(count) ? kinds.count : 0U;
    const float halo = leaching > 0.0F ? metal::exp(-metal::max(heap.edge, 0.0F) / leaching) : float(heap.edge < 0.0F);
    const float soaked = metal::max(halo, hidden_area);
    const auto stained = [&] {
        const Pigment dissolved{Pigment::from(float3(tannin)).absorption * (staining * soaked), 0.0F};
        const float3 color = (Pigment::from(ground.surface.base.rgb) + dissolved).opaque().color();
        return with<&metal_surface_properties::base>(ground.surface, float4(color, ground.surface.base.a));
    };
    const Surface_state damp =
        ground.with<&Surface_state::surface, &Surface_state::moisture>(staining * soaked > 0.0F ? stained() : ground.surface, max(ground.moisture.field(), Dual<2>(moisture * soaked)));
    const auto laying = [&](const uint index, const Laying held) {
        const bool spread = index < spreads;
        const Heaped piece = spread ? heap_of(index).typical(reach_of(index), index) : heap.pieces[count + spreads - 1U - index];
        const float portion = spread ? hidden_area * left(index) / load : 0.0F;
        const Fallen fallen{moisture, age, reach_of(piece.kind).seen(at), portion / metal::max(1.0F - hidden_area + held.covered + portion, FLT_MIN)};
        const auto laid = [&] {
            return chosen(
                piece.kind,
                [&](const device material_fallen_leaf& leaf) { return leaf.over(held.state, piece, fallen); },
                [&](const device material_debris& scrap) { return scrap.over(held.state, piece, fallen); });
        };
        return Laying{spread && portion <= 0.0F ? held.state : laid(), held.covered + portion};
    };
    return fold(Steps<field_rows_limit>(spreads + count), Laying{damp, 0.0F}, laying).state;
}

#endif
