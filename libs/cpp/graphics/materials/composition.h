#pragma once

#include "graphics/shading/primitives.h"
#include "stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(join, 1.0F) material_mixture {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area the second material takes");
    float contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Sharpness of the border, from a gradual blend at 0 to a cut at 1");
    float relief PARAMETER(parameter_unit_per_meter, 0.0F, 100000.0F, "Share the higher surface gains per meter it stands above the other") USUAL(0.0F, 1000.0F);
    uint32_t reserved;
    JOIN
} material_mixture;

typedef struct ROLE(join, 1.0F) material_layer {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area the second material covers");
    float thickness PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Height of the second material over what it lies on") USUAL(-0.02F, 0.02F);
    float leveling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the second material fills the relief below, from following it at 0 to a level surface at 1");
    float blend PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height over which one surface gives way to the other") USUAL(0.0F, 0.005F);
    JOIN
} material_layer;

static_assert(sizeof(material_mixture) == 16U && sizeof(material_layer) == 16U);

#ifdef __METAL_VERSION__

#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto blended(const Surface_state first, const Surface_state second, const Dual<2> share, const float carried = 0.0F) -> Surface_state {
    const auto mean = [t = share.value](const auto a, const auto b) { return metal::mix(a, b, t); };
    const auto weighed = [&](const float x, const float y) { return Mixture::of(share.value, {first.surface.opacity * x, second.surface.opacity * y}); };
    const auto held_by = [&](const float x, const float y) {
        const float whole = mean(x, y);
        const auto carried_share = [&] {
            const float rate = x * y / (whole * whole);
            return share.mapped(y * share.value / whole, rate, 2.0F * rate * (x - y) / whole);
        };
        return whole > FLT_MIN ? carried_share() : share;
    };
    const Dual<2> solid = held_by(first.surface.opacity, second.surface.opacity);
    const Dual<2> open = held_by(first.pores.value, second.pores.value);
    const thread Surface_state& seen = first.dominated_by(second.surface, share.value) ? second : first;
    const auto borne = [](const thread Surface_state& held) { return held.body_hardness > 0.0F ? held.body_hardness : held.hardness.value; };
    const auto alloyed = [&] { return mix(first.metal_bands(), second.metal_bands(), weighed(first.surface.conductor.a, second.surface.conductor.a).weights.y); };
    const float density = mean(first.glint_density, second.glint_density);
    const float width = safe_div(mean(first.glint_density * first.glint_roughness * first.glint_roughness, second.glint_density * second.glint_roughness * second.glint_roughness), density);
    const auto& a = first.surroundings;
    const auto& b = second.surroundings;
    const auto blended_field = [&](const Differential x, const Differential y, const Dual<2>& by) { return Differential(mix(x.field(), y.field(), by)); };
    const auto around = with<&Surface_surroundings::sky,
        &Surface_surroundings::visibility,
        &Surface_surroundings::runoff,
        &Surface_surroundings::loose,
        &Surface_surroundings::water,
        &Surface_surroundings::worn,
        &Surface_surroundings::washed,
        &Surface_surroundings::matter,
        &Surface_surroundings::facing,
        &Surface_surroundings::flow,
        &Surface_surroundings::rain,
        &Surface_surroundings::splash>(seen.surroundings,
        mean(a.sky, b.sky),
        blended_field(a.visibility, b.visibility, share),
        metal::array<Differential, 2>{{blended_field(a.runoff[0], b.runoff[0], share), blended_field(a.runoff[1], b.runoff[1], share)}},
        mix(a.loose, b.loose, share),
        mix(a.water, b.water, share),
        mix(a.worn, b.worn, share),
        mean(a.washed, b.washed),
        weighed(a.loose.value, b.loose.value).mean(a.matter, b.matter),
        mean(a.facing, b.facing),
        mean(a.flow, b.flow),
        mean(a.rain, b.rain),
        mean(a.splash, b.splash));
    return seen.with<&Surface_state::surface,
        &Surface_state::surroundings,
        &Surface_state::height,
        &Surface_state::coat,
        &Surface_state::displacement,
        &Surface_state::recess,
        &Surface_state::recess_extent,
        &Surface_state::conductor,
        &Surface_state::pores,
        &Surface_state::pore_depth,
        &Surface_state::moisture,
        &Surface_state::moisture_ior,
        &Surface_state::hardness,
        &Surface_state::body_hardness,
        &Surface_state::heat,
        &Surface_state::oxide,
        &Surface_state::deposit,
        &Surface_state::wear,
        &Surface_state::taken,
        &Surface_state::leveled,
        &Surface_state::local_visibility,
        &Surface_state::glint_density,
        &Surface_state::glint_roughness>(phase_mixed(first.surface, second.surface, share.value),
        around,
        mix(first.height, second.height, share),
        mix(first.coat, second.coat, share, carried),
        mean(first.displacement, second.displacement),
        mix(first.recess, second.recess, share),
        (1.0F - share.value) * first.recess_extent.x < share.value * second.recess_extent.x ? second.recess_extent : first.recess_extent * float(share.value < 1.0F),
        first.surface.conductor.a + second.surface.conductor.a > 0.0F ? alloyed() : seen.conductor,
        mix(first.pores, second.pores, share),
        mix(first.pore_depth, second.pore_depth, open),
        blended_field(first.moisture, second.moisture, open),
        Mixture::of(share.value, {first.pores.value * first.moisture.value, second.pores.value * second.moisture.value}).mean(first.moisture_ior, second.moisture_ior),
        mix(first.hardness, second.hardness, solid),
        first.body_hardness + second.body_hardness > 0.0F ? metal::mix(borne(first), borne(second), solid.value) : 0.0F,
        weighed(float(first.heat > 0.0F), float(second.heat > 0.0F)).mean(first.heat, second.heat),
        mean(first.oxide, second.oxide),
        mean(first.deposit, second.deposit),
        mean(first.wear, second.wear),
        mean(first.taken, second.taken),
        blended_field(first.leveled, second.leveled, share),
        mean(first.local_visibility, second.local_visibility),
        density,
        metal::sqrt(width));
}

[[gnu::always_inline]] static inline auto covered(const Surface_state first, const Surface_state second, const Dual<2> area, const float carried = 0.0F) -> Surface_state {
    return blended(first, second, with<&Dual<2>::variance>(area, area.value * (1.0F - area.value)), carried);
}

inline auto material_mixture::operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const -> Surface_state {
    const Dual<2> offset = area - 0.5F;
    const auto raised = [&] {
        const Dual<2> rise = (second.coat - held.coat) * (4.0F * relief);
        const Dual<2> shifted = offset + rise * (0.25F - squared(offset));
        const float shared = 4.0F * rise.value * offset.value;
        const auto crossing = Dual<2>::outer(offset.slope, rise.slope * offset.variance);
        return with<&Dual<2>::variance, &Dual<2>::slope_covariance>(
            shifted, metal::fdim(shifted.variance, shared * offset.variance), shifted.slope_covariance + shared * (crossing + metal::transpose(crossing) - offset.slope_covariance));
    };
    const Dual<2> centered = relief > 0.0F ? raised() : offset;
    const float width = metal::max(metal::length(float3(1.0F - contrast, metal::length(centered.slope), metal::sqrt(12.0F * area.variance))), metal::sqrt(FLT_MIN));
    const Dual<2> taken = saturate(centered * (1.0F / width) + 0.5F);
    const float occupancy = taken.value * (1.0F - taken.value);
    return blended(held, second, with<&Dual<2>::variance>(taken, metal::mix(taken.variance, occupancy, contrast)));
}

inline auto material_layer::operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const -> Surface_state {
    const float carried = 1.0F - leveling;
    const Dual<2> left = thickness - held.surroundings.worn;
    const Dual<2> distance = held.coat * leveling - second.coat - left;
    const Surface_state laid = second.raised(held.coat * carried + left);
    const auto closed = with<&metal_surface_properties::opacity>(laid.surface, 1.0F);
    return covered(held, laid.with<&Surface_state::surface>(closed), area * coverage(distance, blend) * laid.surface.opacity, carried);
}

#endif
