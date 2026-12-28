#pragma once

#include "graphics/materials/aggregates/fibers.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/ground/bed.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/application.h"
#include "graphics/materials/structure/detachment.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/shrinkage.h"
#include "graphics/shading/parameter.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/diffuse.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_plaster_coats = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 1.0F) material_plaster_coat {
    material_matrix mix MEANING("Binder with its sand and pits, its grit the lumps a thrown coat stands in. A stated free path lets what lies beneath show wherever the coat is thin");
    material_embedded_fibers fibers MEANING("Straw, chaff or hair beaten into the mix");
    material_application tool MEANING("Passes that spread the mix, marking it wherever their plane touches");
    material_shrinkage drying MEANING("Water it lost as it set, which sinks it over the joints it fills and parts it into plates, its depth that of the coat");
    material_guide figure PARAMETER(parameter_unit_meter,
        -1.0F,
        1.0F,
        "Distance from the edge of the parts cut away while the coat was soft, below 0 inside them, where the coat beneath shows. Nothing is cut where it follows no field");
    material_detachment detachment MEANING("Where it lets go of the wall and how its broken edge looks");
    material_blisters drums MEANING("Places it stands off the wall before it falls");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Mean thickness, a coat showing what lies under it wherever its relief dips lower, 0 for no coat") USUAL(0.0003F, 0.02F);
    float leveling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the joints and hollows behind it that the coat fills, from following the wall at 0 to ruled flat over them at 1")
        USUAL(0.3F, 1.0F);
    float struck PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Depth below the highest lump of the plane the tool passes at, 0 for a coat left as thrown") USUAL(0.0F, 0.012F);
    float tear PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance the tool runs off its path when grit catches under it") USUAL(0.0F, 0.004F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between the batches of one day and the next, where the tool states how far a day reached")
        USUAL(0.0F, 0.08F);
    float age PARAMETER(parameter_unit_year, 0.0F, 10000.0F, "Years since it was laid where it is younger than its wall, as a repair is, which covers what had fallen by then, 0 for one as old")
        USUAL(0.0F, 200.0F);
#ifdef __METAL_VERSION__
    auto laid(const Surface_state ground, const Layer_loss torn) const -> struct Plaster_sample;
#endif
    STAGE
} material_plaster_coat;

typedef struct ROLE(substance, 1.0F) material_plaster {
    material_plaster_coat coats MEANING("Coats from the wall outward")[material_plaster_coats];
    material_stones dash MEANING("Stones thrown at the last coat while it is soft, their recess the depth they stand out of it");
    STAGE
} material_plaster;

#ifdef __METAL_VERSION__

struct Plaster_sample {
    Surface_state state;
    Layer_loss torn MEANING("Where the coat fell, taking every later one with it");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COAT]

static inline auto plaster_support(const Surface_state ground, const Dual<2> area) -> Dual<2> { return mix(ground.height, ground.coat, area, 1.0F); }

[[gnu::always_inline]] inline auto material_plaster_coat::laid(const Surface_state ground, const Layer_loss torn) const -> Plaster_sample {
    constexpr float softest = 0.05F;
    const auto plastered = [&] {
        const Layer_loss beneath = age > 0.0F ? Layer_loss{} : torn;
        const auto shrunk = with<&material_shrinkage::depth>(drying, thickness);
        const material_fractures checks = shrunk.active() ? shrunk.cracks() : material_fractures{};
        const Fractured split = shrunk.active() ? fractures(checks, ground.site) : Fractured{.edge = INFINITY, .stock = ground.site};
        const bool bedded = metal::isfinite(ground.bed.value);
        const Dual<2> sunk = bedded ? (ground.bed - ground.coat) * (1.0F - beneath.share) : Dual<2>();
        const Dual<2> hollow = max(sunk, 0.0F);
        const Dual<2> fill = sunk * leveling;
        const Surface_state thrown = mix(unformed(split.stock).with<&Surface_state::coat>(thickness + fill));
        const float peak = mix.crest();
        const auto dragged = [&] {
            const float2 heading = bearing(tool.direction);
            const metal::float3x3 travel(float3(heading.x, -heading.y, 0.0F), float3(heading.y, heading.x, 0.0F), float3(0.0F, 0.0F, 1.0F));
            const float grain = mix.coarsest();
            return rough(travel * split.stock, float3(metal::max(grain, tool.pass[0]), grain, grain), mix.hurst, branch(mix.seed, 3U)) * saturate(thrown.height / peak) * tear;
        };
        const Application_sample hand = tool.laid(split.stock, 0.0F, tear * peak > 0.0F ? dragged() : Dual<2>(), ground.period);
        const float level = peak - struck;
        const Dual<2> plane = hand.rise + level;
        const Dual<2> contact = struck > 0.0F ? shape_coverage(plane - thrown.height) : Dual<2>(1.0F);
        const Dual<2> struck_off = struck > 0.0F ? min(thrown.height, plane) - metal::min(level, 0.0F) : thrown.height + hand.rise;
        const Dual<2> closed = hand.closed * contact;
        const float batch = variety > 0.0F && hand.day != 0U ? lognormal(variety, normal_quantile(unit_draws(uint2(hand.day, 5U)).x)) : 1.0F;
        const auto paste = recolored(thrown.surface, thrown.surface.base.rgb * (batch * (1.0F + (hand.tone - 1.0F) * contact.value)), closed.value);
        const Dual<2> deposit = hand.load * thickness + struck_off;
        const Surface_state trowelled =
            thrown.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::constituent>(paste, deposit, deposit, ground.constituent + 1U);

        const float crumbled = material_texel_unformed().hardness / metal::max(ground.hardness.value, softest);
        const Layer_hold hold{.thickness = (deposit + fill) / thickness, .rate = metal::exp(-fibers.tie) * crumbled * thickness / (hollow + thickness)};
        const Layer_loss fallen = (detachment.age + detachment.share > 0.0F ? detachment.lost(ground, checks, split, hold) : Layer_loss{}).joined(beneath);
        const Layer_loss lifted = drums.share * drums.radius > 0.0F ? fallen.joined(drums(ground.site, metal::float3x3(0.0F), branch(mix.seed, 4U))) : fallen;
        const auto cut = [&] {
            const Dual<2> border = figure(ground.site);
            return Layer_loss{.share = shape_coverage(border), .inside = border};
        };
        const Layer_loss loss = figure.field != 0U ? lifted.joined(cut()) : lifted;
        const Surface_state cracked = shrunk.active() ? mineralized(trowelled, filled(checks, split), uint2(trowelled.constituent)) : trowelled;
        const Surface_state hardened = shrunk.active() && loss.crazed.value < 1.0F ? blended(trowelled, cracked, loss.crazed) : cracked;

        const Dual<2> dry = (hardened.height + fill) * (1.0F - drying.loss);
        const Dual<2> film = dry - ground.surroundings.worn;
        const Surface_state faced = fibers.bared(hardened.with<&Surface_state::height, &Surface_state::coat>(film, film), straight_guide(split.stock, tool.direction), dry - film);
        const auto broken = [&] {
            const Dual<2> whole = detachment.profile(loss, faced.height) + loss.lift;
            const Dual<2> clung = max(min(faced.height - loss.removed, faced.height), hollow * detachment.clinging);
            return whole + (clung - whole) * loss.share;
        };
        const Dual<2> kept = loss.share.value > 0.0F || metal::isfinite(loss.inside.value) || loss.lift.value > 0.0F ? broken() : faced.height;
        const Dual<2> span = length(length(gradient(kept.without_unresolved_variance())), Dual<2>(metal::sqrt(12.0F * kept.variance)));
        const Dual<2> fraction = span.value > 0.0F ? saturate(0.5F + kept / span) : Dual<2>(float(kept.value > 0.0F));
        const Dual<2> remaining = fraction.value == 0.0F ? Dual<2>() : fraction.value == 1.0F ? kept : 0.5F * span * powr(fraction, 2.0F);
        const Dual<2> area = fraction * hand.cover;
        const Dual<2> rise = remaining * hand.cover;
        const Surface_state coated = ground.replaced(faced.surface, area, faced.constituent);
        const float3 path(mix.body.solved().free_path);
        const auto veiled = [&] {
            const float3 color = faced.surface.base.rgb;
            const float3 turned = shading::two_stream_scattering * safe_div(remaining.value, fraction.value) * shading::scattering_albedo(color, 0.0F) / path;
            return recolored(coated.surface, metal::mix(ground.surface.base.rgb, kubelka_munk_reflectance(turned * kubelka_munk_ratio(color), turned, ground.surface.base.rgb), area.value));
        };
        const float worn = metal::saturate(safe_div(dry.value - remaining.value, metal::max(dry.value, 0.0F))) * hand.cover.value;
        const Dual<2> set = thrown.hardness + (1.0F - thrown.hardness) * thrown.hardness * closed;
        const float bared = loss.share.value > 0.5F ? metal::min(ground.age, loss.since) : ground.age;
        const Surface_state finished = coated.with<&Surface_state::surface,
            &Surface_state::height,
            &Surface_state::coat,
            &Surface_state::bed,
            &Surface_state::pores,
            &Surface_state::moisture,
            &Surface_state::deposit,
            &Surface_state::wear,
            &Surface_state::hardness,
            &Surface_state::pieces,
            &Surface_state::age>(metal::all(path > 0.0F) ? veiled() : coated.surface,
            plaster_support(ground, area) + rise,
            ground.coat + rise,
            (bedded ? ground.bed : ground.coat).without_unresolved_variance() + thickness,
            ground.pores + (thrown.pores * (1.0F - closed) - ground.pores) * area,
            max(ground.moisture.field(), thrown.moisture.field() * area),
            ground.deposit * (1.0F - area.value),
            metal::max(ground.wear, worn),
            ground.hardness + (set - ground.hardness) * area,
            shrunk.active() && area.value > 0.5F ? checks.parted(ground, split).pieces : ground.pieces,
            age > 0.0F && area.value > 0.5F ? age : bared);
        return Plaster_sample{finished, {.share = lifted.share, .inside = lifted.inside, .since = lifted.since}};
    };
    return thickness > 0.0F ? plastered() : Plaster_sample{ground, torn};
}

[[gnu::always_inline]] inline auto material_plaster_coat::operator()(const Surface_state ground) const -> Surface_state { return laid(ground, {}).state; }

// --- [PLASTER]

inline auto material_plaster::operator()(const Surface_state held) const -> Surface_state {
    const Steps<material_plaster_coats> layers;
    const auto coated = [&](const uint index, const Plaster_sample& below) {
        const float buried = fold(layers, 0.0F, [&](const uint next, const float depth) { return next > index ? depth + coats[next].thickness : depth; });
        const auto weathered = with<&Surface_surroundings::worn>(held.surroundings, max(held.surroundings.worn - buried, 0.0F));
        const Plaster_sample sample = coats[index].laid(below.state.with<&Surface_state::surroundings, &Surface_state::deposit>(weathered, held.deposit), below.torn);
        return Plaster_sample{sample.state.with<&Surface_state::deposit>(metal::min(sample.state.deposit, below.state.deposit)), sample.torn};
    };
    const Surface_state faced = fold(layers, Plaster_sample{held, {}}, coated).state.with<&Surface_state::surroundings>(held.surroundings);
    return dash.aggregate.packing.volume > 0.0F ? dash.settled({faced, {}}, dash.exposure.recess, dash.exposure.hold) : faced;
}

#endif
