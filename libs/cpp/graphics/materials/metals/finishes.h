#pragma once

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/tooling/tool_marks.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) SUBJECT(relief) material_metal_finish {
    material_waviness_rows waves MEANING("Waves the rolls, the mold or the mop left, which every later tool follows");
    material_tool_marks tool;
    material_marks_rows dents MEANING("Hammer, shot, grit, sand grains and gas pores, struck once the tool has cut");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness inside the finest mark") USUAL(0.03F, 0.6F);
    float mottle PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings of that roughness between patches") USUAL(0.0F, 0.3F);
    float mottle_size PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between patches across the lay, up to 3 times that along a single direction of work") USUAL(0.005F, 0.1F);
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a wider lobe scatters");
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe between the roughness and 1");
    float lane PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of a band of grit wearing together across the path of the tool, 0 for even work") USUAL(0.0002F, 0.002F);
    float loss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Fraction of the clean metal's reflected light lost in grooves and dents, 0 for a bright finish") USUAL(0.0F, 0.4F);
    float rebound PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Times light strikes the metal again inside grooves and dents before it leaves, each deepening the color as gold, copper and titanium show")
        USUAL(0.0F, 0.8F);
    float etch PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the grain relief the pass leaves open, 0 smearing the grains under");
    uint32_t seed SEED("Draw of the pass");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<shading_pattern_steps, 1> { return {{tool.steps()}}; }
#endif
    MARKS
} material_metal_finish;

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

template <>
inline constexpr constant bool separate_formation<material_metal_finish> = false;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_metal_finish::lost(const Surface_state held) const -> Surface_loss {
    const auto cut = [&]() __attribute__((always_inline)) -> Surface_loss {
        const Worked_relief met = Worked_relief::found(held);
        const Worked_face made = tool.over(Tool_contact(met).grained(held), tool.path(held, held.stock, seed), held.stock);
        const Dual<2> gone = max(met.height - made.relief.height, 0.0F);
        return {Dual<2>(gone.value, gone.slope, gone.curvature, metal::fdim(made.relief.height.variance, met.height.variance)), made.area};
    };
    return tool.share > 0.0F ? by_reference<true>(cut) : Dual<2>();
}

[[gnu::always_inline]] inline auto material_metal_finish::operator()(const Surface_state held, const Local_loss taken) const -> Surface_state {
    struct Striking {
        float depth = 0.0F;
        float size = 0.0F;
        float raised = 0.0F;
        float light MEANING("Share of the face its marks light") = 0.0F;
        float flicker MEANING("Square meters over which that light changes from mark to mark, 0 where the pixel shows each one") = 0.0F;
    };

    constexpr float finest = 1.0e-7F;
    constexpr float micrometer = 1.0e-6F;
    constexpr float patch_stretch = 3.0F;
    const auto worked = [&]() __attribute__((always_inline)) {
        const Surface_location at = held.stock;
        const shading_surface_properties surface = held.surface;
        const float metallic = surface.conductor.a;
        const float film = micrometer * surface.film_thickness;
        const Worked_relief met = Worked_relief::found(held);
        const Tool_path path = tool.path(held, at, seed);
        const Worked_face contact = tool.over(Tool_contact(met).grained(held), path, at, film);

        const float pixel = at.footprint();
        const Striking blows = fold(Steps<field_rows_limit>(dents.count), Striking{}, [&](const uint index, const Striking before) -> Striking {
            const device material_marks& cause = dents.first[index];
            const float width = cause.size * metal::exp2(-cause.stretch);
            const float deep = metal::abs(cause.depth) * width;
            const float unseen = 1.0F - frequency_clamp(safe_div(pixel, cause.size));
            return cause.active() ? Striking{
                metal::max(before.depth, deep),
                deep > before.depth ? cause.size : before.size,
                metal::max(before.raised, cause.depth < 0.0F ? deep : 0.0F),
                before.light + cause.share,
                before.flicker + cause.share * unseen * unseen * M_PI_4_F * cause.size * width
            } : before;
        });
        const bool striking = blows.depth > 0.0F;
        const Impression struck = striking ? landed(dents, tool.lay.rolled(at), tool.lay.direction) : Impression{};
        const Dual<2> covered(tool.share, float2(0.0F), metal::float2x2(0.0F), tool.share * (1.0F - tool.share));
        const Dual<2> landing = striking ? loaded(contact.relief.standing(blows.size), metal::max(blows.depth, finest)) * covered : Dual<2>();
        const float beaten = landing.value * struck.pressed.value;
        const bool marking = tool.cut.feed > 0.0F || tool.grit.active() || !striking;
        const float area = metal::max(marking ? contact.area : 0.0F, beaten);
        const float scored = metal::saturate(safe_div(contact.pressed.value * contact.grooved, area));
        const float hollow = metal::saturate(safe_div(-struck.rise.value * landing.value, blows.depth * area));
        const auto band = [&] {
            const Strand_guide guide = path.guide;
            const Strand_guide straight = guide.closed ? Strand_guide{0.0F, guide.across, false} : guide;
            const float length = metal::max(lane, tool.grit.grooves.length);
            return undulation(straight.location(), float3(length, lane, lane), branch(seed, 17U)) * path.seen;
        };
        const Dual<2> wear = lane > 0.0F ? band() : Dual<2>();
        const float track = lane > 0.0F ? metal::saturate(scored + (1.0F - scored) * (0.5F + wear.value)) : scored;
        const float trapped = metal::mix(track, 1.0F, hollow);
        const float intact = contact.intact * (blows.depth > film ? 1.0F - beaten : 1.0F);
        const float opened = metal::saturate(safe_div(1.0F - intact, area));

        const auto mottled = [&]() __attribute__((always_inline)) {
            const float stretch = metal::mix(1.0F, patch_stretch, tool.grit.alignment() * metal::abs(metal::cos(tool.grit.grooves.crossing)));
            const Dual<2> patches = material_waviness{mottle, mottle_size, stretch}(at, tool.lay.direction + tool.grit.grooves.orientation, branch(seed, 16U));
            return metal::saturate(roughness * metal::exp2(wear.value * mottle + patches.value + 2.0F * M_LN2_F * patches.variance));
        };
        const float smooth = mottle > 0.0F && mottle_size > 0.0F ? mottled() : roughness;
        const float bared = surface.roughness * surface.roughness * metallic * etch;
        const float uncoated = 1.0F - surface.coat.a;
        const float3 clean = held.conductor.total() > 0.0F ? held.conductor.color() : surface.conductor.rgb;
        const float3 bare = metal::max(metal::mix(clean, surface.conductor.rgb, metal::saturate(metal::max(surface.film_weight, held.oxide)) * (1.0F - opened)), 0.0F);
        const auto tooled = with<&shading_surface_properties::conductor,
            &shading_surface_properties::conductor_weight,
            &shading_surface_properties::roughness,
            &shading_surface_properties::anisotropy,
            &shading_surface_properties::coat_roughness,
            &shading_surface_properties::coat_anisotropy,
            &shading_surface_properties::film_weight>(surface,
            float4(metal::mix(surface.conductor.rgb, metal::powr(bare, 1.0F + rebound * trapped), uncoated), metallic),
            metallic > 0.0F ? metal::mix(surface.conductor_weight, 1.0F - loss * trapped, uncoated) : surface.conductor_weight,
            mixed_roughness(surface.roughness, smooth, uncoated),
            surface.anisotropy * surface.coat.a,
            smooth,
            float2(0.0F),
            surface.film_weight * (1.0F - opened));
        const float cut = lane > 0.0F ? metal::max(tool.depth(), metal::abs(tool.grit.scored().depth)) * tool.grit.unevenness : 0.0F;
        const Dual<2> relief = contact.relief.height + struck.rise * landing - wear * (cut * area);
        const auto finished = widened(hazed(tooled, haze, haze_spread), metric_relief(at, relief).slope_covariance * safe_div(1.0F, area) + metal::float2x2(0.5F * bared * bared));
        const float share = taken.over(area);
        const auto shown = phase_mixed(surface, finished, share);

        const Dual<2> form =
            fold(Steps<field_rows_limit>(waves.count), Dual<2>(), [&](const uint index, const Dual<2> sum) { return sum + waves.first[index](at, tool.lay.direction, branch(seed, 32U + index)); });
        const Worked_relief made = contact.relief.marked(with<&Dual<2>::slope_covariance>(relief, metal::float2x2(0.0F)), 0.0F, blows.raised * tool.share, blows.depth * tool.share, blows.size);
        const Dual<2> moved = (form + made.height + held.recess + taken.depth).without_unresolved_variance();
        const float hidden = metal::max(form.variance + made.height.variance - held.recess.variance - taken.depth.variance, 0.0F);
        const float removed = metallic > 0.0F ? taken.over(1.0F - intact) * metal::min(held.oxide, 1.0F - metallic) : 0.0F;
        return made.left(held)
            .with<&Surface_state::surface, &Surface_state::oxide, &Surface_state::taken, &Surface_state::leveled, &Surface_state::flakes>(
                with<&shading_surface_properties::conductor>(shown, float4(shown.conductor.rgb, metallic + removed)),
                held.oxide - removed,
                held.taken.field() + min(met.height - contact.relief.height, 0.0F),
                held.leveled.field() - contact.relief.crest,
                held.flakes.mixed(graphics::shading::Flakes::of(safe_div(blows.light * blows.light, blows.flicker), smooth), share))
            .raised(with<&Dual<2>::variance, &Dual<2>::slope_covariance>(moved, hidden, form.slope_covariance));
    };
    return tool.share > 0.0F ? worked() : held;
}

#endif
