#pragma once

#include "graphics/materials/aggregates/fibers.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/ground/bed.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/application.h"
#include "graphics/materials/structure/detachment.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/structure/shrinkage.h"
#include "graphics/materials/structure/tool_marks.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/diffuse.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_plaster_coat {
    material_mix mix MEANING(
        "Binder with its sand and the lumps a thrown coat stands in, its spots the pits air left and its skin the fines a trowel brought up, which rain takes first. A stated free path lets what "
        "lies beneath show wherever the coat is thin");
    material_embedded_fibers fibers MEANING("Straw, chaff or hair beaten into the mix, which ties its flakes together");
    material_application tool MEANING("Passes that spread the mix, marking it wherever their plane touches");
    material_roughness waves MEANING("Waves of the wall the rule, the darby or the arm left in its face, none for a wall ruled true");
    material_shrinkage drying MEANING("Water it lost as it set, which sinks it over the joints it fills and parts it into plates, its depth that of the coat");
    material_guide figure PARAMETER(parameter_unit_meter,
        -1.0F,
        1.0F,
        "Distance from the edge of the parts cut away while the coat was soft, below 0 inside them, where the coat beneath shows. Nothing is cut where it follows no field");
    material_detachment detachment MEANING("Where it lets go of the wall and how its broken edge looks");
    material_blisters drums MEANING("Places it stands off the wall before it falls");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Mean thickness, a coat showing what lies under it wherever its relief dips lower, 0 for no coat") USUAL(0.0003F, 0.05F);
    float leveling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the joints and hollows behind it that the coat fills, from following the wall at 0 to ruled flat over them at 1")
        USUAL(0.3F, 1.0F);
    float struck PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Depth below the highest lump of the plane the tool passes at, 0 for a coat left as thrown") USUAL(0.0F, 0.012F);
    float tear PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance the tool runs off its path when grit catches under it") USUAL(0.0F, 0.004F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between the batches of one day and the next, where the tool states how far a day reached")
        USUAL(0.0F, 0.08F);
    float mended PARAMETER(
        parameter_unit_year, 0.0F, 10000.0F, "Years since it mended the coats before it, filling what they had lost by then flush with their face, 0 for a coat over all of the wall")
        USUAL(0.0F, 200.0F);
    float lap PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance such a mend runs out over the plaster that still held around it, thinning to nothing") USUAL(0.0F, 0.08F);
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto worked(const Surface_state ground, const Surface_location stock, const Dual<2> filled) const -> struct Plaster_face;
    auto fallen(const Surface_state ground, const thread material_fractures& checks, const thread Fractured& crack, const Dual<2> standing, const Dual<2> hollow) const -> Layer_loss;
    auto laid(const Surface_state ground, const Layer_loss torn, const uint kind) const -> struct Plaster_sample;
#endif
} material_plaster_coat;

ROWS(material_plaster_coat);

typedef struct ROLE(substance, 1.0F) material_plaster {
    material_plaster_coat_rows coats MEANING("Coats from the wall outward, each of its own mix, tool, age and loss. A mend is a coat too");
    material_stones dash MEANING("Stones thrown at the last coat while it is soft, their recess the depth they stand out of it");
    STAGE
} material_plaster;

#ifdef __METAL_VERSION__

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

[[gnu::always_inline]] inline auto material_plaster_coat::worked(const Surface_state ground, const Surface_location stock, const Dual<2> filled) const -> Plaster_face {
    enum Stream : uint { catching = 3U, waving = 5U, batches = 6U };

    const Surface_state thrown = mix.formed(unformed(stock).with<&Surface_state::coat>(filled), {.lost = max(ground.surroundings.worn, 0.0F)});
    const float peak = mix.crest();
    const auto dragged = [&] {
        const float grain = metal::max(mix.matrix.pitch, mix.aggregate.packing.grading.coarsest());
        return rough(lay_axes(tool.direction, tool.pass[0] / grain) * stock, float3(grain), mix.matrix.hurst, branch(mix.matrix.seed, catching)) * saturate(thrown.height / peak) * tear;
    };
    const Application_sample hand = tool.laid(stock, 0.0F, tear * peak > 0.0F ? dragged() : Dual<2>(), ground.period, Application_ground::under(ground));
    const Dual<2> ridden = hand.rise + waves(stock, branch(mix.matrix.seed, waving));
    const float level = peak - struck;
    const Dual<2> plane = ridden + level;
    const Planed_relief cut = Worked_relief{.height = thrown.height}.planed(1.0F, -plane);
    const Dual<2> contact = struck > 0.0F ? positive_share(cut.above) : Dual<2>(1.0F);
    const Dual<2> closed = hand.closed * contact;
    const Dual<2> deposit = hand.load * thickness + (struck > 0.0F ? cut.height - metal::min(level, 0.0F) : thrown.height + ridden);
    const float batch = variety > 0.0F && hand.day != 0U ? lognormal(variety, normal_quantile(unit_draws(hand.day, batches).x)) : 1.0F;
    const auto paste = recolored(thrown.surface, thrown.surface.base.rgb * (batch * (1.0F + (hand.tone - 1.0F) * contact.value)), closed.value);
    const auto set = thrown.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::pores, &Surface_state::pore_depth, &Surface_state::hardness>(paste,
        deposit,
        deposit,
        thrown.pores * (1.0F - closed),
        struck > 0.0F ? positive_part(plane - thrown.height) : Dual<2>(),
        thrown.hardness + (1.0F - thrown.hardness) * thrown.hardness * closed);
    return {set, hand.cover};
}

// --- [LOSS]

[[gnu::always_inline]] inline auto material_plaster_coat::fallen(
    const Surface_state ground, const thread material_fractures& checks, const thread Fractured& crack, const Dual<2> standing, const Dual<2> hollow) const -> Layer_loss {
    enum Stream : uint { drumming = 4U };

    constexpr float softest = 0.05F;
    const auto failing = with<&material_detachment::age, &material_detachment::scatter>(
        detachment, mended > 0.0F ? metal::min(detachment.age, mended) : detachment.age, metal::length(float2(detachment.scatter, fibers.grip())));
    const float crumbled = material_texel_unformed().hardness / metal::max(ground.hardness.value, softest);
    const Layer_hold hold{.thickness = standing / thickness, .rate = metal::exp(-fibers.tie) * crumbled * thickness / (hollow + thickness)};
    const Layer_loss gone = failing.age + failing.share > 0.0F ? failing.lost(ground, checks, crack, hold) : Layer_loss{};
    return drums.share * drums.radius > 0.0F ? gone.joined(drums(ground.site, branch(mix.matrix.seed, drumming))) : gone;
}

// --- [COAT]

[[gnu::always_inline]] inline auto material_plaster_coat::laid(const Surface_state ground, const Layer_loss torn, const uint kind) const -> Plaster_sample {
    const auto plastered = [&] {
        const bool mending = mended > 0.0F;
        const Layer_loss beneath = mending ? Layer_loss{} : torn;
        const bool faced = metal::isfinite(ground.bed.value);
        const Dual<2> behind = faced ? (ground.bed - ground.coat) * (1.0F - beneath.share) : Dual<2>();
        const Dual<2> hollow = max(behind, 0.0F);
        const Dual<2> fill = (behind - (mending ? thickness : 0.0F)) * leveling;

        const bool checked = drying.active(thickness);
        const Dual<2> shrunk = checked ? drying.reached(ground) : Dual<2>();
        const material_fractures checks = checked ? drying.cracks(thickness) : material_fractures{};
        const Fractured crack = checked ? fractures(checks, Fracture_ground{ground, ground.site}, shrunk) : Fractured{.edge = INFINITY, .stock = ground.site};

        const Plaster_face face = worked(ground, crack.stock, fill + thickness);
        const Surface_state whole = face.state.with<&Surface_state::constituent>(kind);
        const Dual<2> standing = whole.height + fill;
        const Layer_loss lifted = fallen(ground, checks, crack, standing, hollow).joined(beneath);
        const auto cut = [&] {
            const Dual<2> border = figure(ground.site);
            return Layer_loss{.share = shape_coverage(border), .inside = border};
        };
        const Layer_loss loss = figure.stated() ? lifted.joined(cut()) : lifted;

        // --- [SECTION]

        const Surface_state cracked = checked ? mineralized(whole, filled(checks, crack, shrunk), uint2(kind)) : whole;
        const Surface_state set = checked && loss.crazed.value < 1.0F ? blended(whole, cracked, loss.crazed) : cracked;
        const Dual<2> dry = (set.height + fill) * (1.0F - shrunk * drying.loss);
        const Dual<2> film = dry - ground.surroundings.worn;
        const Strand_guide lie = straight_guide(crack.stock, tool.direction, ground.period);
        const Surface_state shown = fibers.bared(set.with<&Surface_state::height, &Surface_state::coat>(film, film), lie, ground.surroundings.worn);
        const auto broken = [&] {
            const Dual<2> edged = detachment.profile(loss, shown.height) + loss.lift;
            const Dual<2> clung = max(min(shown.height - loss.removed, shown.height), hollow * detachment.clinging - finest_relief);
            return edged + (clung - edged) * loss.share;
        };
        const auto patched = [&](const Dual<2> depth) {
            const float pace = safe_div(metal::max(-torn.inside.value, 0.0F), torn.since);
            const Dual<2> border = torn.inside + pace * mended - lap;
            return (depth + finest_relief) * (lap > 0.0F ? saturate(border * (-1.0F / lap)) : shape_coverage(border)) - finest_relief;
        };
        const Dual<2> kept = loss.share.value > 0.0F || metal::isfinite(loss.inside.value) || loss.lift.value > 0.0F ? broken() : shown.height;
        const Dual<2> left = mending && metal::isfinite(torn.inside.value) ? patched(kept) : kept;
        const Dual<2> share = positive_share(left);
        const Dual<2> depth = safe_div(positive_part(left), share);
        const Dual<2> area = share * face.cover;

        // --- [LAYER]

        const float3 path(mix.matrix.body.solved().free_path);
        const auto veiled = [&] {
            const float3 color = shown.surface.base.rgb;
            const float3 turned = shading::two_stream_scattering * depth.value * shading::scattering_albedo(color, 0.0F) / path;
            return recolored(shown.surface, kubelka_munk_reflectance(turned * kubelka_munk_ratio(color), turned, ground.surface.base.rgb));
        };
        const auto covering = [&] {
            const Surface_state coat = ground.with<&Surface_state::surface,
                &Surface_state::height,
                &Surface_state::coat,
                &Surface_state::edge,
                &Surface_state::pores,
                &Surface_state::pore_depth,
                &Surface_state::moisture,
                &Surface_state::deposit,
                &Surface_state::wear,
                &Surface_state::hardness,
                &Surface_state::body_hardness,
                &Surface_state::constituent,
                &Surface_state::constituent_edge,
                &Surface_state::constituent_breadth,
                &Surface_state::constituent_cleavage,
                &Surface_state::pieces,
                &Surface_state::age>(metal::all(path > 0.0F) ? veiled() : shown.surface,
                ground.coat + depth,
                ground.coat + depth,
                metal::isfinite(loss.inside.value) ? -loss.inside : Dual<2>(material_texel_unformed().edge_distance),
                shown.pores,
                shown.pore_depth,
                max(ground.moisture.field(), shown.moisture.field()),
                0.0F,
                metal::saturate(safe_div(dry.value - depth.value, dry.value)),
                shown.hardness,
                shown.body_hardness,
                shown.constituent,
                shown.constituent_edge,
                shown.constituent_breadth,
                shown.constituent_cleavage,
                checked ? parted_by(checks, ground.pieces, crack) : ground.pieces,
                mending ? mended : ground.age);
            return area.value < 1.0F ? covered(ground, coat, area, 1.0F) : coat;
        };
        const Surface_state bare = loss.share.value > 0.5F ? ground.with<&Surface_state::age>(metal::min(ground.age, loss.since)) : ground;
        const Surface_state seen = area.value > 0.0F ? covering() : bare;
        const Surface_state tied = fibers.spanning(seen, lie, lifted.inside, 0.5F * standing);
        const Dual<2> plane = (faced ? ground.bed : ground.coat).without_unresolved_variance() + (mending ? 0.0F : thickness);
        return Plaster_sample{tied.with<&Surface_state::bed>(plane), mending ? torn.joined(lifted) : lifted};
    };
    return thickness > 0.0F ? plastered() : Plaster_sample{ground, torn};
}

// --- [PLASTER]

inline auto material_plaster::operator()(const Surface_state held) const -> Surface_state {
    const Steps<field_rows_limit> layers(coats.count);
    const auto coated = [&](const uint index, const Plaster_sample& below) {
        const float buried = fold(layers, 0.0F, [&](const uint next, const float depth) {
            const device material_plaster_coat& later = coats.first[next];
            return next > index && later.mended == 0.0F ? depth + later.thickness : depth;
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
    return dash.aggregate.packing.volume > 0.0F ? dash.settled({faced, {}}, dash.exposure.recess, dash.exposure.hold) : faced;
}

#endif
