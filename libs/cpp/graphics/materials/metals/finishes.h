#pragma once

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/tool_marks.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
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
    float loss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Fraction of the clean metal's reflected light lost in the grooves, 0 for a bright finish") USUAL(0.0F, 0.4F);
    float rebound PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Times light strikes the metal again among the grooves before it leaves, each deepening the color as gold, copper and titanium show")
        USUAL(0.0F, 0.8F);
    float etch PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the grain relief the pass leaves open, 0 smearing the grains under");
    uint32_t seed SEED("Draw of the pass");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1> { return {{tool.steps()}}; }
#endif
    WEAR
} material_metal_finish;

typedef struct ROLE(finish, 0.1F) SUBJECT(form) material_parting_line {
    material_waviness waver MEANING("Stray of the line, its waves measured along it. Their length is also the distance over which a torn flash rises and falls");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the flash at its foot, 0 for none") USUAL(0.001F, 0.006F);
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height of the flash where the halves of a mold met") USUAL(0.0002F, 0.002F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance from one line to the next, 0 for a single one");
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of the line, to the right and down") USUAL(-0.5F, 0.5F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of a line that ends, as around an insert, 0 for lines that run on");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the line runs in");
    float torn PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of the height along the line, 0 where it was trimmed") USUAL(0.0F, 0.8F);
    float mismatch PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Step between the two halves of the mold, down again at the next line") USUAL(0.0F, 0.0001F);
    uint32_t seed SEED("Draw of the stray");
#ifdef __METAL_VERSION__
    auto rise() const -> float { return width > 0.0F ? metal::max(height, metal::abs(mismatch)) : 0.0F; }

    auto flash(const struct Surface_location at, const Pattern_period period) const -> Dual<2>;

    auto spacings() const -> metal::array<Pattern_steps, 1> {
        return {{Pattern_steps{float2(rise() > 0.0F ? (mismatch != 0.0F ? 2.0F : 1.0F) * pitch : 0.0F, 0.0F), float2(0.0F), direction + M_PI_2_F}}};
    }
#endif
    STAGE
} material_parting_line;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PASS]

inline auto material_metal_finish::lost(const Surface_state held) const -> Dual<2> {
    const auto cut = [&] {
        const Worked_relief met = Worked_relief::found(held);
        const Dual<2> left = tool.over(Tool_contact(met).grained(held), tool.path(held, held.stock, held.period, seed), held.stock).relief.height;
        const Dual<2> gone = max(met.height - left, 0.0F);
        return Dual<2>(gone.value, gone.slope, gone.curvature, metal::fdim(left.variance, met.height.variance));
    };
    return tool.share > 0.0F ? cut() : Dual<2>();
}

[[gnu::always_inline]] inline auto material_metal_finish::operator()(const Surface_state held, const Dual<2> taken) const -> Surface_state {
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
    const auto worked = [&] {
        const Surface_location at = held.stock;
        const metal_surface_properties surface = held.surface;
        const float metallic = surface.conductor.a;
        const float film = micrometer * surface.film_thickness;
        const Worked_relief met = Worked_relief::found(held);
        const Worked_face contact = tool.over(Tool_contact(met).grained(held), tool.path(held, at, held.period, seed), at, film);

        const Striking blows = fold(Steps<field_rows_limit>(dents.count), Striking{}, [&](const uint index, const Striking before) -> Striking {
            const device material_marks& cause = dents.first[index];
            const float narrowing = metal::exp2(cause.stretch);
            const float deep = metal::abs(cause.depth) * cause.size / narrowing;
            const float unseen = 1.0F - frequency_clamp(at.footprint() / cause.size);
            return {
                metal::max(before.depth, deep),
                deep > before.depth ? cause.size : before.size,
                metal::max(before.raised, cause.depth < 0.0F ? deep : 0.0F),
                before.light + cause.share,
                before.flicker + cause.share * unseen * unseen * M_PI_4_F * cause.size * cause.size / narrowing
            };
        });
        const bool striking = blows.depth > 0.0F;
        const Impression struck = striking ? landed(dents, rolled(at, tool.lay), tool.lay.direction) : Impression{};
        const Dual<2> covered(tool.share, float2(0.0F), metal::float2x2(0.0F), tool.share * (1.0F - tool.share));
        const Dual<2> landing = striking ? loaded(contact.relief.standing(blows.size), metal::max(blows.depth, finest)) * covered : Dual<2>();
        const float beaten = landing.value * struck.pressed.value;
        const bool marking = tool.cut.feed > 0.0F || tool.grit.active() || !striking;
        const float area = metal::max(marking ? contact.area : 0.0F, beaten);
        const float trapped = metal::saturate(safe_div(contact.pressed.value * contact.grooved, area));
        const float intact = contact.intact * (blows.depth > film ? 1.0F - beaten : 1.0F);
        const float opened = metal::saturate(safe_div(1.0F - intact, area));

        const auto mottled = [&] {
            const float stretch = metal::mix(1.0F, patch_stretch, tool.grit.alignment() * metal::abs(metal::cos(tool.grit.grooves.crossing)));
            const Dual<2> patches = undulating(at, tool.lay.direction + tool.grit.grooves.orientation, mottle_size, stretch, branch(seed, 16U), held.period) * mottle;
            return metal::saturate(roughness * metal::exp2(patches.value + 2.0F * M_LN2_F * patches.variance));
        };
        const float smooth = mottle > 0.0F && mottle_size > 0.0F ? mottled() : roughness;
        const float bared = surface.roughness * surface.roughness * metallic * etch;
        const float uncoated = 1.0F - surface.coat.a;
        const float3 clean = held.conductor.total() > 0.0F ? held.conductor.color() : float3(surface.conductor.rgb);
        const float3 bare = metal::max(metal::mix(clean, surface.conductor.rgb, metal::saturate(metal::max(surface.film_weight, held.oxide)) * (1.0F - opened)), 0.0F);
        const auto tooled = with<&metal_surface_properties::conductor,
            &metal_surface_properties::conductor_weight,
            &metal_surface_properties::roughness,
            &metal_surface_properties::anisotropy,
            &metal_surface_properties::coat_roughness,
            &metal_surface_properties::coat_anisotropy,
            &metal_surface_properties::film_weight>(surface,
            float4(metal::mix(surface.conductor.rgb, metal::powr(bare, 1.0F + rebound * trapped), uncoated), metallic),
            metallic > 0.0F ? metal::mix(surface.conductor_weight, 1.0F - loss * trapped, uncoated) : surface.conductor_weight,
            mixed_roughness(surface.roughness, smooth, uncoated),
            surface.anisotropy * surface.coat.a,
            smooth,
            float2(0.0F),
            surface.film_weight * (1.0F - opened));
        const Dual<2> relief = contact.relief.height + struck.rise * landing;
        const auto finished = widened(hazed(tooled, haze, haze_spread), metric_relief(at, relief).slope_covariance * safe_div(1.0F, area) + metal::float2x2(0.5F * bared * bared));
        const auto shown = phase_mixed(surface, finished, area);

        const Dual<2> form = fold(Steps<field_rows_limit>(waves.count), Dual<2>(), [&](const uint index, const Dual<2> sum) {
            return sum + undulating(at, tool.lay.direction, waves.first[index], branch(seed, 32U + index), held.period);
        });
        const Worked_relief made = contact.relief.marked(Dual<2>(relief.value, relief.slope, relief.curvature, relief.variance), 0.0F, blows.raised * tool.share, blows.depth * tool.share, blows.size);
        const Dual<2> moved = (form + made.height + held.recess + taken).without_unresolved_variance();
        const float hidden = metal::max(form.variance + made.height.variance - held.recess.variance - taken.variance, 0.0F);
        const float removed = metallic > 0.0F ? (1.0F - intact) * metal::min(held.oxide, 1.0F - metallic) : 0.0F;
        return made.left(held)
            .with<&Surface_state::surface, &Surface_state::oxide, &Surface_state::taken, &Surface_state::leveled, &Surface_state::flakes>(
                with<&metal_surface_properties::conductor>(shown, float4(shown.conductor.rgb, metallic + removed)),
                held.oxide - removed,
                held.taken.field() + min(met.height - contact.relief.height, 0.0F),
                held.leveled.field() - contact.relief.crest,
                held.flakes.mixed(shading::Flakes::of(safe_div(blows.light * blows.light, blows.flicker), smooth), area))
            .raised(with<&Dual<2>::variance, &Dual<2>::slope_covariance>(moved, hidden, form.slope_covariance));
    };
    return tool.share > 0.0F ? worked() : held;
}

// --- [PARTING_LINE]

inline auto material_parting_line::flash(const Surface_location at, const Pattern_period period) const -> Dual<2> {
    const auto flashed = [&] {
        const auto axes = metal::transpose(repeating(spacings()[0], period).stated);
        const Surface_location from = with<&Surface_location::point>(at, float3(from_nearest(in_plane(at) - float2(center), period.length).value(), at.point.z));
        const Dual<2> across = plane_axis(from, axes[0]) + undulating(at, direction + M_PI_2_F, waver, seed, period);
        const float number = metal::rint(safe_div(across.value, pitch));
        const float odd = float(int(number) & 1);
        const Dual<2> step = (shape_coverage(number * pitch - across, width) * (1.0F - 2.0F * odd) + odd) * mismatch;
        const Dual<2> whole = length > 0.0F ? shape_coverage(abs(plane_axis(from, axes[1])) - 0.5F * length, width) : Dual<2>(1.0F);
        return (Crease_profile{.width = 0.5F * width, .repeat = pitch}(across)*uneven(at, waver.wavelength, torn, branch(seed, 1U)) * height + step) * whole;
    };
    return rise() > 0.0F ? flashed() : Dual<2>();
}

inline auto material_parting_line::operator()(const Surface_state held) const -> Surface_state {
    const Dual<2> standing = flash(held.stock, held.period);
    const Worked_relief met = Worked_relief::found(held);
    return met.marked(met.height + standing.without_unresolved_variance(), 0.0F, rise(), rise(), width).left(held).raised(standing);
}

#endif
