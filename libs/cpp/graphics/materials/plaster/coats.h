#pragma once

#include "data/parameters/parameter.h"
#include "graphics/materials/aggregates/embedded_fibers.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/breakage/detachment.h"
#include "graphics/materials/breakage/fractures.h"
#include "graphics/materials/ground/bed.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/tooling/application.h"
#include "graphics/shading/fields/field.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/texel.h"
#include "graphics/materials/tooling/tool_marks.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(relief) material_plaster_coat {
    material_mix mix MEANING("Binder, sand and the lumps of a thrown coat, its spots pits of air, its skin the fines a trowel brought up. With a free path, what lies beneath shows where it is thin");
    material_embedded_fibers fibers MEANING("Straw, chaff or hair beaten into the mix, which ties its flakes together");
    material_application tool MEANING("Passes that spread the mix, marking it wherever their plane touches");
    material_roughness waves MEANING("Waves of the wall the rule, the darby or the arm left in its face, none for a wall ruled true") PER_SURFACE;
    material_shrinkage cracks
        MEANING("Cracks it opened as it set, farther apart the thicker the coat. Their depth is how far they reach in, 0 for all the way through. What it lost also sinks it over the joints it fills");
    material_detachment loss MEANING("Where it lets go of the wall and how its broken edge looks");
    material_blisters blisters MEANING("Places it stands off the wall before it falls");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Mean thickness, a coat showing what lies under it wherever its relief dips lower, 0 for no coat") USUAL(0.0003F, 0.05F);
    float leveling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the joints and hollows behind it that it fills, from following the wall at 0 to ruled flat over them at 1") USUAL(0.3F, 1.0F);
    float struck PARAMETER(parameter_unit_one, 0.0F, 2.0F, "How far the tool knocks its sand and lumps down, from as thrown at 0 over struck to its binder at 1 to flat at 2") USUAL(0.0F, 1.6F);
    float tear PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance the tool runs off its path when grit catches under it") USUAL(0.0F, 0.004F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between batches, where the tool states how far a day reached") USUAL(0.0F, 0.08F);
    float mended PARAMETER(parameter_unit_year, 0.0F, 10000.0F, "Years since it mended the coats before it, filling their loss flush with the face, 0 for one over all the wall") USUAL(0.0F, 200.0F);
    float lap PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance such a mend runs out over the plaster that still held around it, thinning to nothing") USUAL(0.0F, 0.08F);
#ifdef __METAL_VERSION__
    auto laid(const Surface_state& ground, const Layer_loss torn, const uint kind) const -> struct Plaster_sample;

private:
    auto worked(const Surface_state& ground, const Surface_location stock, const Dual<2> filled) const -> struct Plaster_face;
#endif
} material_plaster_coat;

ROWS(material_plaster_coat);

typedef struct ROLE(substance, 1.0F) material_plaster {
    material_plaster_coat_rows coats MEANING("Coats from the wall outward, each of its own mix, tool, age and loss. A mend is a coat too");
    material_stones dash MEANING("Stones thrown at the last coat while it is soft, their recess the depth they stand out of it");
    STAGE
} material_plaster;

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Plaster_face {
    Surface_state state MEANING("Its matter as the tool left it, its height the meters it stands over the level it was laid to");
    Dual<2> cover MEANING("Share of the wall the tool touched");
};

struct Plaster_sample {
    Surface_state state;
    Layer_loss torn MEANING("Where this coat or one beneath it fell, taking every later one with it");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAYING]

[[gnu::always_inline]] inline auto material_plaster_coat::worked(const Surface_state& ground, const Surface_location stock, const Dual<2> filled) const -> Plaster_face {
    return by_reference([&]() __attribute__((always_inline)) -> Plaster_face {
        enum Stream : uint { catching = 3U, waving = 5U, batches = 6U };

        const Surface_state thrown = mix.formed(unformed(stock, ground.surroundings, ground.period).with<&Surface_state::coat>(filled)).raised(mix.exposure.recess);
        const float peak = mix.crest() + mix.exposure.recess;
        const float grain = metal::max(mix.matrix.pitch, mix.aggregate.packing.grading.coarsest());
        const auto dragged = [&]() __attribute__((always_inline)) {
            return rough(lay_axes(tool.direction, tool.pass[0] / grain) * stock, float3(grain), mix.matrix.hurst, branch(mix.matrix.seed, catching)) * saturate(thrown.height / peak) * tear;
        };
        const Application_sample hand = tool.laid(stock, 0.0F, tear * peak * grain > 0.0F ? dragged() : Dual<2>(), ground.period, Application_ground::under(ground));
        const Dual<2> wall = waves(stock, branch(mix.matrix.seed, waving));
        const float level = peak * (1.0F - struck);
        const Dual<2> plane = hand.rise + level;
        const Planed_relief cut = Worked_relief{.height = thrown.height}.planed(1.0F, -plane);
        const Dual<2> contact = struck > 0.0F ? positive_share(cut.above) : Dual<2>(1.0F);
        const Dual<2> closed = hand.closed * contact;
        const Dual<2> deposit = hand.load * thickness + wall + (struck > 0.0F ? cut.height - metal::min(level, 0.0F) : thrown.height + hand.rise);
        const float batch = variety > 0.0F && hand.day != 0U ? lognormal(variety, normal_quantile(unit_draws(hand.day, batches).x)) : 1.0F;
        const float tone = surface_tone(ground, grain, safe_div(hand.rise.value, peak), mix.matrix.mottle * contact.value);
        const auto paste = recolored(thrown.surface, thrown.surface.base.rgb * (tone * batch * (1.0F + (hand.tone - 1.0F) * contact.value)), closed.value);
        const auto set = thrown.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat>(paste, deposit, deposit)
                             .with<&Surface_state::pores, &Surface_state::hardness>(thrown.pores * (1.0F - closed), thrown.hardness + (1.0F - thrown.hardness) * thrown.hardness * closed)
                             .with<&Surface_state::pore_depth, &Surface_state::pore_light>(struck > 0.0F ? positive_part(plane - thrown.height) : Dual<2>(), Dual<2>());
        return {set, hand.cover};
    });
}

// --- [COAT]

[[gnu::always_inline]] inline auto material_plaster_coat::laid(const Surface_state& ground, const Layer_loss torn, const uint kind) const -> Plaster_sample {
    return by_reference([&]() __attribute__((always_inline)) -> Plaster_sample {
        enum Stream : uint { drumming = 4U };

        constexpr float softest = 0.05F;
        const auto plastered = [&]() __attribute__((always_inline)) {
            const bool mending = mended > 0.0F;
            const Layer_loss beneath = mending ? Layer_loss{} : torn;
            const bool faced = metal::isfinite(ground.bed.value);
            const Dual<2> behind = faced ? (ground.bed - ground.coat) * (1.0F - beneath.share) : Dual<2>();
            const Dual<2> hollow = max(behind, 0.0F);
            const Dual<2> fill = (behind - (mending ? thickness : 0.0F)) * leveling;

            const Dried_layer dry = Dried_layer::of(cracks, ground, ground.site, thickness, ground.surroundings.worn);
            const Plaster_face face = worked(ground, dry.crack.stock, fill + thickness);
            const Dual<2> standing = face.state.height + fill;
            const Dual<2> whole = standing * (1.0F - dry.shrunk * cracks.loss);

            const auto failing =
                with<&material_detachment::age, &material_detachment::scatter>(loss, mending ? metal::min(loss.age, mended) : loss.age, metal::length(float2(loss.scatter, fibers.grip())));
            const float crumbled = material_texel_unformed().hardness / metal::max(ground.hardness.value, softest);
            const Layer_hold hold{.thickness = standing / thickness, .rate = metal::exp(-fibers.tie) * crumbled * thickness / (hollow + thickness)};
            const Layer_remains remains = dry.left(failing, blisters, ground, whole, hold, beneath, INFINITY, branch(mix.matrix.seed, drumming));
            const Layer_loss& gone = remains.gone;

            const Strand_guide lie = straight_guide(dry.crack.stock, tool.direction, ground.period);
            const Surface_state set = face.state.with<&Surface_state::height, &Surface_state::coat, &Surface_state::constituent>(remains.height, remains.height, kind);
            const Surface_state shown = fibers.bared(dry.cracked ? mineralized(set, dry.shown(remains.crazed), uint2(kind)) : set, lie, ground.surroundings.worn);
            const auto patched = [&]() __attribute__((always_inline)) {
                const float pace = safe_div(metal::max(-torn.inside.value, 0.0F), torn.since);
                const Dual<2> border = torn.inside + pace * mended - lap;
                return lap > 0.0F ? saturate(border * (-1.0F / lap)) : shape_coverage(border);
            };
            const Dual<2> kept = !mending ? Dual<2>(1.0F) : metal::isfinite(torn.inside.value) ? patched() : Dual<2>();
            const Dual<2> placed = lap > 0.0F ? positive_share(kept) : kept;
            const Layer_loss own = placed.value > 0.0F ? gone : Layer_loss{};
            const Dual<2> height = shown.height + dry.lifted(remains);
            const Layer_section section = Layer_section::remaining(lap > 0.0F ? height * kept : height);

            const float3 path(mix.matrix.body.solved().free_path);
            const auto covering = [&](const Dual<2> area, const Dual<2> depth) __attribute__((always_inline)) {
                return by_reference([&]() __attribute__((always_inline)) {
                    const auto veiled = [&]() __attribute__((always_inline)) {
                        const material_constituent paste{.color = shown.surface.base.rgb, .free_path = path, .ior = 1.0F};
                        return recolored(shown.surface, paste.over(shading_surface_color(ground.surface), depth.value));
                    };
                    const Dual<2> edge = metal::isfinite(gone.inside.value) ? -gone.inside : Dual<2>(material_texel_unformed().edge_distance);
                    const Surface_state coat =
                        ground.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat>(metal::all(path > 0.0F) ? veiled() : shown.surface, ground.coat + depth, ground.coat + depth)
                            .with<&Surface_state::color_ior, &Surface_state::pores, &Surface_state::pore_depth, &Surface_state::pore_light, &Surface_state::moisture, &Surface_state::soaked>(
                                shown.color_ior, shown.pores, shown.pore_depth, shown.pore_light, max(ground.moisture.field(), shown.moisture.field()), shown.soaked)
                            .with<&Surface_state::hardness, &Surface_state::body_hardness, &Surface_state::constituent>(shown.hardness, shown.body_hardness, shown.constituent)
                            .with<&Surface_state::constituent_edge, &Surface_state::constituent_breadth, &Surface_state::constituent_cleavage>(
                                shown.constituent_edge, shown.constituent_breadth, shown.constituent_cleavage)
                            .with<&Surface_state::edge, &Surface_state::deposit, &Surface_state::wear>(edge, 0.0F, metal::saturate(safe_div(whole.value - depth.value, whole.value)))
                            .with<&Surface_state::pieces, &Surface_state::age>(dry.plates, mending ? mended : ground.age);
                    return area.value < 1.0F ? covered(ground, coat, area, 1.0F) : coat;
                });
            };
            const Dual<2> area = section.area * face.cover * (lap > 0.0F ? Dual<2>(1.0F) : kept);
            const Surface_state sealed = area.value > 0.0F ? covering(area, section.thickness) : ground;
            const Dual<2> opened = loss.bared(own, whole);
            const auto fallen = [&]() __attribute__((always_inline)) {
                const Layer_section keys = Layer_section::remaining(hollow * loss.clinging);
                const Dual<2> stayed = keys.area * face.cover * placed;
                const Surface_state bared = stayed.value > 0.0F ? covering(stayed, keys.thickness) : ground;
                return covered(sealed, bared.with<&Surface_state::age>(placed.value > 0.5F ? metal::min(ground.age, own.since) : ground.age), opened);
            };
            const Surface_state tied = fibers.spanning(opened.value > 0.0F ? fallen() : sealed, lie, own.inside, 0.5F * standing);
            const Dual<2> plane = (faced ? ground.bed : ground.coat).without_unresolved_variance() + (mending ? 0.0F : thickness);
            return Plaster_sample{tied.with<&Surface_state::bed>(plane), mending ? torn.joined(own) : own};
        };
        return thickness > 0.0F ? plastered() : Plaster_sample{ground, torn};
    });
}

// --- [PLASTER]

[[gnu::always_inline]] inline auto material_plaster::operator()(const Surface_state held) const -> Surface_state {
    const Steps<field_rows_limit> layers(coats.count);
    const auto coated = [&](const uint index, const Plaster_sample& below) __attribute__((always_inline)) {
        const uint above = index + 1U;
        const float buried = fold(Steps<field_rows_limit>(layers.count - above), 0.0F, [&](const uint next, const float depth) {
            const device material_plaster_coat& later = coats.first[above + next];
            return later.mended == 0.0F ? depth + later.thickness : depth;
        });
        const auto weathered = with<&Surface_surroundings::worn>(held.surroundings, max(held.surroundings.worn - buried, 0.0F));
        const material_plaster_coat coat = coats.first[index];
        const Surface_state ground = below.state.with<&Surface_state::surroundings, &Surface_state::edge, &Surface_state::deposit>(weathered, held.edge, held.deposit);
        const Plaster_sample sample = coat.laid(ground, below.torn, held.constituent + 1U + 2U * index);
        const bool bare = sample.state.coat.value <= ground.coat.value;
        return Plaster_sample{
            sample.state.with<&Surface_state::edge, &Surface_state::deposit>(bare ? below.state.edge : sample.state.edge, metal::min(sample.state.deposit, below.state.deposit)), sample.torn
        };
    };
    const Surface_state faced = fold(layers, Plaster_sample{held, {}}, coated).state.with<&Surface_state::surroundings>(held.surroundings);
    return dash.aggregate.packing.volume > 0.0F ? dash.settled({.state = faced, .host = faced.surface.base.rgb}, dash.exposure.recess, dash.exposure.hold) : faced;
}

#endif
