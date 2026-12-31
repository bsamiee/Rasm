#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/heap.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/organic/leaf.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/fibers/blades.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) material_fallen_leaf {
    material_leaf leaf MEANING("The leaf as it left its tree, a needle or a blade of grass being one without side veins");
    material_heap heap MEANING("How many lie there, and how they lie on one another");
    material_guide pace PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Times faster leaves turned and rotted here, as in damp shade or on a dry crown, once where it follows no field");
    float curl PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn of a margin toward the upper face once the leaf is dry, past a quarter turn rolling over it") USUAL(0.2F, 2.0F);
    float lift PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Largest height of a dry tip above the foot, over the length") USUAL(0.02F, 1.0F);
    float turned PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share that lies with the lower face up, arched where the others are cupped");
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its tissue that air fills once dry, which water can take") USUAL(0.4F, 0.8F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of the pace at which leaves turn and rot") USUAL(0.2F, 0.8F);
    float light PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Daylight needed for the full number of leaves, over 90 Mlx h a year, 0 where shade costs none");
#ifdef __METAL_VERSION__
    auto reach(const float beyond) const -> Heap_reach;

    auto over(const Surface_state& beneath, const Heaped piece, const struct Fallen fallen) const -> Surface_state;

    struct Shape {
        Heaped_section lying;
        material_leaf_form form;
        Dual_vector<2, 2> own MEANING("Place on the blade in view here, along and across from its foot");
        bool under MEANING("Its lower face is in view");
    };

    auto rested(const Heaped piece, const Dual<2> along, const Dual<2> across, const float dryness, const float width) const -> Shape;

private:
    auto behind() const -> float;
#endif
} material_fallen_leaf;

ROWS(material_fallen_leaf);

typedef struct SUBJECT(form) material_debris {
    material_piece piece MEANING("Twig, scrap of bark, chip, straw or husk");
    material_matrix matrix MEANING("What it is made of, its figure drawn along the piece");
    material_heap heap MEANING("How many lie there, and how they lie on one another");
    field_response color COLOR("Color of its face, by the years it has lain there. That of the matrix where it holds no point") FOLLOWS(parameter_unit_year, 0.0F, 100.0F);
    float grain PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Length of its figure along the piece over its width") USUAL(1.0F, 20.0F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of tone between pieces") USUAL(0.05F, 0.4F) COLOR_SPREAD;
#ifdef __METAL_VERSION__
    auto reach(const float beyond) const -> Heap_reach {
        const Heap_reach bounds = piece.reach(beyond);
        const float bow = piece.length * piece.bow;
        return piece.width > 0.0F ? with<&Heap_reach::width, &Heap_reach::stray>(bounds, piece.length * piece.width, bounds.stray + bow) : bounds;
    }

    auto over(const Surface_state& beneath, const Heaped own, const struct Fallen fallen) const -> Surface_state;
#endif
} material_debris;

ROWS(material_debris);

typedef struct ROLE(wear, 0.5F) SUBJECT(pattern) material_litter {
    material_fallen_leaf_rows leaves MEANING("Kinds of leaf, needle and grass, each with its own share of the ground");
    material_debris_rows debris MEANING("Kinds of twig, bark, chip and straw among them");
    float age PARAMETER(parameter_unit_year, -100.0F, 100.0F, "Years since the first of them fell, those on top having come last, below 0 while they are yet to") USUAL(0.0F, 3.0F);
    float moisture PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of their pores water fills. Wet ones lie flat on what is beneath, dry ones curl away from it");
    float blown PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the leaves wind or a broom took away again, leaving their stain");
    packed_float3 tannin COLOR("Color a white ground takes from what leaches out of them");
    float staining PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Depth of that stain, 1 for the color itself") USUAL(0.0F, 1.0F);
    float leaching PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance past a leaf over which stain and damp fall to a third") USUAL(0.0F, 0.01F);
    float daylight PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Light reaching the open face over 90 Mlx h a year, before shelter");
    uint32_t reserved;
    STAGE
} material_litter;

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Fallen {
    float moisture;
    float age;
    float seen;
    float width;
    float spread MEANING("Share of the pixel taken by pieces too small to tell apart, 0 for one piece");
    Dual<2> ground;
    Dual<2> stray;

    auto years(const material_heap& heap, const Heaped piece) const -> float { return age * (1.0F - safe_div(piece.foot, heap.depth)); }

    [[gnu::always_inline]] auto laid(const Surface_state& beneath, const Surface_state& top, const Heaped piece, const material_heap& heap, const Heaped_section lying, const float body) const
        -> Surface_state {
        return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
            const Dual<2> outline = shape_coverage(lying.edge);
            const Dual<2> area = spread > 0.0F ? Dual<2>(spread) : with<&Dual<2>::value>(outline, metal::min(outline.value, top.surface.opacity)) * seen;
            const float gap = metal::max(piece.standoff + piece.foot * (1.0F - moisture) + lying.rise.value, body);
            const float beside = metal::max(lying.edge.value, 0.0F) + 0.5F * beneath.stock.footprint();
            const float shade = 0.5F * (1.0F - safe_div(beside, metal::length(float2(beside, gap)))) * area.value;
            const float passed = metal::dot(graphics::shading::sheet_light(top.surface).transmitted, float3(1.0F / 3.0F));
            const auto shaded = beneath.with<&Surface_state::local_visibility>(beneath.local_visibility * (1.0F - shade * (1.0F - passed)));
            const auto face = top.surface.thin_wall > 0.0F ? material_leaf::backed(top.surface, beneath.surface) : with<&shading_surface_properties::opacity>(top.surface, 1.0F);
            const Surface_state solid =
                top.with<&Surface_state::surface, &Surface_state::color_ior, &Surface_state::soaked, &Surface_state::moisture, &Surface_state::age, &Surface_state::constituent>(
                    face, 1.0F, graphics::shading::Soaked_face{}, Dual<2>(moisture), years(heap, piece), 1U + piece.kind);
            return piece.over(shaded, solid, heap, lying, area, moisture, body, ground);
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LEAF]

inline auto material_fallen_leaf::behind() const -> float {
    const material_leaf_form form = leaf.form;
    return metal::max(form.stalk, form.length * metal::max(-form.lobe(0.0F).x, 0.0F) + 0.5F * form.width * float(form.lobes > 1U));
}

inline auto material_fallen_leaf::reach(const float beyond) const -> Heap_reach {
    const material_leaf_form form = leaf.form;
    const float2 spread = fold(Steps<material_leaf_lobes>(form.last_lobe() + 1.0F), float2(0.0F), [&](const uint index, const float2 held) {
        const float2 lobe = form.lobe(float(index));
        return float2(metal::max(held.x, metal::abs(lobe.y)), held.y + metal::length_squared(lobe));
    });
    const float area = Blade_profile{form.widest, form.slimness}.mean_width() * form.width * form.length * spread.y;
    const float span = metal::max(form.length * spread.x, heap.blades > 1U ? 0.5F * form.width : 0.0F);
    const float stray = metal::max3(span, metal::abs(form.bow), metal::abs(form.stalk_end().y)) - span;
    return {behind() + form.length, form.width + 2.0F * span, area, form.tooth + stray, beyond};
}

[[gnu::always_inline]] inline auto material_fallen_leaf::rested(const Heaped piece, const Dual<2> along, const Dual<2> across, const float dryness, const float width) const -> Shape {
    return by_reference([&]() __attribute__((always_inline)) -> Shape {
        struct Rolled {
            Dual<2> across MEANING("Meters over the blade itself");
            Dual<2> rise;
            float drawn = 0.0F;
            bool over = false;
        };

        constexpr float steepest = 1.5F;
        const float4 draw = piece.drawn(1U);
        const float inverse = 1.0F / piece.size;
        const float swung = 2.0F * piece.drawn(2U).y - 1.0F;
        const auto form = with<&material_leaf_form::bow, &material_leaf_form::cup, &material_leaf_form::ripple, &material_leaf_form::stalk_bend>(
            leaf.form, leaf.form.bow * (2.0F * draw.z - 1.0F), leaf.form.cup * dryness, leaf.form.ripple * dryness, leaf.form.stalk_bend * swung);
        const bool fallen = draw.x < turned;
        const float turn = curl * dryness * metal::mix(0.5F, 1.0F, draw.y);
        const float radius = safe_div(0.5F * width, turn);
        const Dual<2> run = along * inverse - behind();
        const Dual<2> aside = across * inverse;
        const auto rolled = [&] {
            const float quarter = metal::min(turn, M_PI_2_F);
            const float stretch = quarter / metal::sin(quarter);
            const float side = metal::copysign(1.0F, aside.value);
            const Dual<2> out = abs(aside);
            const float2 facing = bearing(metal::min(out.value * stretch / radius, steepest));
            const float slope = facing.y / facing.x;
            const float bend = 1.0F / (radius * facing.x * facing.x * facing.x);
            const Dual<2> lapped = (M_PI_F * radius - out * stretch) * side;
            const bool over = !fallen && turn > M_PI_2_F && form.laid(run, lapped, leaf.veins.midrib).margin.value < 0.0F;
            const float way = over ? -1.0F : 1.0F;
            const Dual<2> cupped = out.mapped(radius * (1.0F - way * facing.x), way * slope, way * bend);
            return Rolled{over ? lapped : aside * stretch, fallen ? radius * (1.0F - metal::cos(quarter)) - cupped : cupped, side * metal::max(radius * facing.y - out.value, 0.0F), over};
        };
        const Rolled lying = radius > 0.0F ? rolled() : Rolled{aside, Dual<2>()};
        const Leaf_place blade = form.laid(run, lying.across, leaf.veins.midrib);
        const Dual<2> bladed = radius > 0.0F ? max(blade.margin, abs(aside) - radius) : blade.margin;
        const Dual<2> climbed = heap.blades > 1U ? domed(blade.run) : squared(blade.run);
        const bool whole = blade.outward.value < 1.0F - form.notch && leaf.whole();
        const Heaped_section section{
            .edge = min(bladed, blade.stalk.edge()) * piece.size,
            .rise = (lying.rise + climbed * (lift * dryness * draw.w * form.length)) * piece.size,
            .whole = whole,
            .drawn = float2(-piece.heading.y, piece.heading.x) * (lying.drawn * piece.size)
        };
        return {section, form, {{{run, lying.across}}}, fallen || lying.over};
    });
}

[[gnu::always_inline]] inline auto material_fallen_leaf::over(const Surface_state& beneath, const Heaped piece, const Fallen fallen) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        constexpr float damp = 0.005F;
        const Surface_location at = beneath.stock;
        const float dryness = 1.0F - fallen.moisture;
        const Shape rest = rested(piece, piece.along(at), piece.across(at), dryness, fallen.width);
        const float low = damp / (damp + metal::max(rest.lying.rise.value, 0.0F));
        const float hurried = guided(pace, at.point, at.footprint(), 1.0F);
        const bool blended = fallen.spread > 0.0F;
        const float pace_of_leaf = blended ? 1.0F : lognormal(variety, normal_quantile(piece.drawn(2U).x));
        const float exposed = hurried * fallen.years(heap, piece) * pace_of_leaf * (1.0F + low);
        const auto veins = with<&material_venation::seed>(leaf.veins, branch(leaf.veins.seed, piece.name));
        const float run = metal::saturate(rest.own[0].value / rest.form.length);
        const float growth = blended ? metal::saturate(0.5F + fallen.stray.value * metal::rsqrt(12.0F)) : metal::saturate(piece.drawn(2U).z + 0.5F - run);
        const float youth = heap.blades > 1U ? leaf.youth * growth : leaf.youth;
        const auto own = with<&material_leaf::form, &material_leaf::veins, &material_leaf::beneath, &material_leaf::youth>(leaf, rest.form, veins, uint(rest.under), youth);
        const Surface_state top =
            own.grown(beneath.with<&Surface_state::height, &Surface_state::coat, &Surface_state::age, &Surface_state::part, &Surface_state::pores>(Dual<2>(), Dual<2>(), exposed, 0U, porosity),
                rest.own,
                piece.size);
        const float steepness = (lift * lift + curl * curl) * dryness * dryness / 3.0F;
        const float rise = lift * dryness * piece.size * leaf.form.length * (heap.blades > 1U ? 1.0F / 3.0F : 1.0F / 6.0F);
        const Dual<2> tips = rise * max(1.0F + fallen.stray * metal::rsqrt(3.0F), 0.0F);
        const Heaped_section lying =
            with<&Heaped_section::edge, &Heaped_section::rise>(rest.lying, max(top.edge * piece.size, rest.lying.edge), blended ? grain_height(at, tips, steepness) : rest.lying.rise);
        return fallen.laid(beneath, top, piece, heap, lying, leaf.thickness);
    });
}

// --- [DEBRIS]

[[gnu::always_inline]] inline auto material_debris::over(const Surface_state& beneath, const Heaped own, const Fallen fallen) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        constexpr float apart = 10.0F;
        constexpr float thinnest = 0.0002F;
        const Surface_location at = beneath.stock;
        const Dual<2> along = own.along(at);
        const Dual<2> across = own.across(at);
        const Heaped_section shape = piece.section(own, along, across);
        const Surface_location figured = Surface_location::of({{{along / metal::max(grain, 1.0F), across, Dual<2>()}}}).shifted(apart * own.drawn(4U).xyz);
        const float3 face = color.knots.count > 0U ? color(fallen.years(heap, own)).rgb : float3(matrix.body.solved().color);
        const float tone = fallen.spread > 0.0F ? metal::exp(variety * fallen.stray.value) : lognormal(variety, normal_quantile(own.drawn(2U).y));
        const Surface_state bare = beneath.with<&Surface_state::stock, &Surface_state::height, &Surface_state::coat, &Surface_state::wear>(figured, Dual<2>(), Dual<2>(), 0.0F);
        const float2 slopes(piece.tilt, 2.0F * safe_div(piece.thickness, piece.width * piece.length));
        const Dual<2> mean = saturate(0.5F + fallen.stray * metal::rsqrt(12.0F)) * (own.size * piece.thickness);
        const Heaped_section lying = with<&Heaped_section::edge, &Heaped_section::rise>(
            shape, shape.edge + piece.broken(own, figured), fallen.spread > 0.0F ? grain_height(at, mean, metal::length_squared(slopes) / 3.0F) : shape.rise);
        return fallen.laid(beneath, matrix.colored(tinted(face, float3(tone)))(bare), own, heap, lying, metal::max(0.25F * piece.thickness * own.size, thinnest));
    });
}

// --- [LITTER]

[[gnu::always_inline]] inline auto material_litter::operator()(const Surface_state substrate) const -> Surface_state {
    struct Litter {
        Heap heap;
        float2 load MEANING("Unresolved area still lying here and the area that left a stain");
    };

    struct Laying {
        Surface_state state;
        float covered;
    };

    constexpr float faintest = 0.001F;
    const Surface_state ground = substrate.with<&Surface_state::stock>(substrate.site);
    const float beyond = 2.0F * leaching;
    const float dryness = 1.0F - moisture;
    const uint species = leaves.count;
    constexpr uint most = 2U * field_rows_limit;
    const Steps<most> kinds(species + debris.count);
    const auto chosen = [&](const uint kind, const auto read) __attribute__((always_inline)) { return kind < species ? read(leaves.first[kind]) : read(debris.first[kind - species]); };
    const auto heap_of = [&](const uint kind) -> const device material_heap& { return kind < species ? leaves.first[kind].heap : debris.first[kind - species].heap; };
    const auto reach_of = [&](const uint kind) { return chosen(kind, [&](const device auto& matter) { return matter.reach(beyond); }); };
    const float lit = daylight * ground.sky_visibility().value;
    const auto grown = [&](const uint kind) { return kind < species ? metal::saturate(safe_div(lit, leaves.first[kind].light, 1.0F)) : 1.0F; };
    const auto left = [&](const uint kind, const Heap_reach reach, const float share) { return heap_of(kind).unseen(ground.stock, reach, share * (kind < species ? 1.0F - blown : 1.0F)); };
    const Litter litter = fold(kinds, Litter{}, [&](const uint kind, const Litter& held) __attribute__((always_inline)) {
        const Heap_reach reach = reach_of(kind);
        const float share = grown(kind);
        const float kept = left(kind, reach, share);
        const float2 load(kept, kind < species && blown > 0.0F ? heap_of(kind).unseen(ground.stock, reach, share) : kept);
        const auto broken = [&] {
            const device auto& form = debris.first[kind - species].piece;
            return 0.5F * farthest_deviation * form.raggedness * form.length * form.width;
        };
        const float margin = kind < species ? leaves.first[kind].leaf.form.tooth : broken();
        const auto section = [&](const Heaped& piece, const Dual<2> along, const Dual<2> across) __attribute__((always_inline)) {
            const float2 chance = piece.drawn(3U).xy;
            const auto present = [&]() __attribute__((always_inline)) {
                const Heaped_section shape =
                    kind < species ? leaves.first[kind].rested(piece, along, across, dryness, reach.width).lying : debris.first[kind - species].piece.section(piece, along, across);
                return with<&Heaped_section::lies>(shape, (kind >= species || chance.x >= blown) && shape.edge.value < 0.5F * ground.stock.footprint() + piece.size * margin);
            };
            return chance.y < share ? by_reference(present) : Heaped_section{.edge = INFINITY, .lies = false};
        };
        return Litter{heap_of(kind).laid(held.heap, ground.stock, reach, kind, section), held.load + load};
    });
    const Heap& heap = litter.heap;
    const uint count = heap.shown();
    const float2 hidden_area = -expm1(-litter.load);
    const uint spreads = litter.load.x > faintest && !heap.sealed(count) ? kinds.count : 0U;
    const float halo = leaching > 0.0F ? metal::exp(-metal::max(heap.edge, 0.0F) / leaching) : float(heap.edge < 0.0F);
    const float soaked = metal::max(halo, hidden_area.y);
    const Band_spectrum leached = Pigment::from(float3(tannin)).absorption * (staining * soaked);
    const Surface_state damp = (staining * soaked > 0.0F ? redyed(ground, [&](const Band_spectrum own) { return own + leached; }) : ground)
                                   .with<&Surface_state::moisture>(max(ground.moisture.field(), Dual<2>(moisture * soaked)));
    const auto laying = [&](const uint index, const Laying& held) __attribute__((always_inline)) {
        const bool spread = index < spreads;
        const uint rank = count + spreads - 1U - index;
        const uint kind = spread ? index : heap.pieces[rank].kind;
        const Heap_reach reach = reach_of(kind);
        const Heaped piece = spread ? heap_of(kind).typical(ground.stock, reach, kind) : heap.pieces[rank];
        const float portion = spread ? hidden_area.x * left(kind, reach, grown(kind)) / litter.load.x : 0.0F;
        const float seen = reach.seen(ground.stock);
        const Fallen fallen{
            moisture,
            age,
            seen,
            reach.width,
            portion / metal::max(1.0F - hidden_area.x + held.covered + portion, FLT_MIN),
            ground.coat,
            spread ? reach.grain(ground.stock, heap_of(piece.kind), seen).stray : Dual<2>()
        };
        const auto laid = [&]() __attribute__((always_inline)) {
            return chosen(piece.kind, [&](const device auto& matter) __attribute__((always_inline)) { return matter.over(held.state, piece, fallen); });
        };
        return Laying{spread && portion <= 0.0F ? held.state : laid(), held.covered + portion};
    };
    return age < 0.0F ? substrate : fold(Steps<most + Heap::layers>(spreads + count), Laying{damp, 0.0F}, laying).state.with<&Surface_state::stock>(substrate.stock);
}

#endif
