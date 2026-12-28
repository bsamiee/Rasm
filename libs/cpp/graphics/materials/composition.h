#pragma once

#include "graphics/shading/fields/combination.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "stage.h"
#include "texel.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_contribution {
    material_property property MEANING("Stored property the second surface gives. A slope comes with its height, and a distance or an identity is taken as it is");
    field_operation operation MEANING("How it meets what the first surface holds");
#ifdef __METAL_VERSION__
    auto joined(const Surface_state held, const Surface_state second, const Dual<2> share, const Dual<2> lift) const -> Surface_state;
#endif
} material_contribution;

ROWS(material_contribution);

typedef struct ROLE(join, 1.0F) material_mixture {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area the second material takes");
    float contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Sharpness of the border, from a gradual blend at 0 to a cut at 1");
    float relief PARAMETER(parameter_unit_per_meter, 0.0F, 100000.0F, "Share the higher surface gains per meter it stands above the other") USUAL(0.0F, 1000.0F);
    uint32_t reserved;
    material_contribution_rows gives MEANING("What the second surface gives, so a smudge can change the gloss alone and an emboss the relief alone. Without any it gives all it holds");
    JOIN
} material_mixture;

typedef struct ROLE(join, 1.0F) material_layer {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area the second material covers");
    float thickness PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Height of the second material over what it lies on") USUAL(-0.02F, 0.02F);
    float leveling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the second material fills the relief below, from following it at 0 to a level surface at 1");
    float blend PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height over which one surface gives way to the other") USUAL(0.0F, 0.005F);
    material_contribution_rows gives MEANING("What the second surface gives. Without any it gives all it holds");
    JOIN
} material_layer;

static_assert(sizeof(material_contribution) == 8U && sizeof(material_mixture) == 32U && sizeof(material_layer) == 32U);

#ifdef __METAL_VERSION__

#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/sample.h"
#include "graphics/shading/fields/site.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/properties.h"

struct Sample_meeting {
    Field_sample first;
    Field_sample second;
    Field_sample share;

    auto before(const uint index) const -> Field_sample { return index == 1U ? first : index == 2U ? second : share; }

    auto linked() const -> bool { return false; }
};

struct Surface_rows {
    metal::array<float4, sizeof(metal_surface_properties) / sizeof(float4)> held;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONTRIBUTIONS]

static inline auto surface_lanes(const uint property) -> uint {
    switch (property) {
    case material_property_base:
    case material_property_conductor:
    case material_property_specular:
    case material_property_transmission:
    case material_property_subsurface:
    case material_property_coat:
    case material_property_fuzz:
    case material_property_emission:
    case material_property_haze:
    case material_property_fluorescence:
    case material_property_metamerism:
        return 4U;
    case material_property_edge_tint:
    case material_property_scattering:
    case material_property_subsurface_radius:
        return 3U;
    case material_property_anisotropy:
    case material_property_haze_anisotropy:
    case material_property_coat_anisotropy:
    case material_property_fluorescence_band:
    case material_property_fuzz_lean:
        return 2U;
    }
    return 1U;
}

[[gnu::always_inline]] inline auto material_contribution::joined(const Surface_state held, const Surface_state second, const Dual<2> share, const Dual<2> lift) const -> Surface_state {
    constexpr uint lanes = sizeof(float4) / sizeof(float);
    const uint named = uint(property);
    const bool replaces = operation == field_operation_over;
    const bool counted = operation == field_operation_sum || operation == field_operation_difference;
    const bool relief = named == uint(material_property_height);
    const auto meeting = [&](const Field_sample own, const Field_sample other, const Field_sample by) {
        const field_combination met{
            .operation = operation, .first = 1U, .second = 2U, .mask = 3U, .first_lane = field_lane_each, .second_lane = field_lane_each, .mask_lane = field_lane_each, .share = 1.0F
        };
        return met(Field_site(held.site), Sample_meeting{own, other, by});
    };
    const auto mixed_by = [&](const Dual<2> own, const Dual<2> other) { return replaces ? mix(own, other, share) : meeting(own, other, share).lane(field_lane_x); };
    const auto field = [&](const uint wanted, const Dual<2> own, const Dual<2> other) { return named == wanted ? mixed_by(own, other) : own; };
    const auto taken = [&](const uint wanted, const auto own, const auto other) { return named == wanted && share.value > 0.5F ? other : own; };
    const auto faced = [&] {
        const uint row = named / lanes;
        const uint4 lane = uint4(0U, 1U, 2U, 3U) + row * lanes;
        const bool4 given = lane >= named && lane < named + surface_lanes(named);
        Surface_rows rows = *reinterpret_cast<const thread Surface_rows*>(&held.surface);
        const float4 own = rows.held[row];
        const float4 other = reinterpret_cast<const thread Surface_rows*>(&second.surface)->held[row];
        rows.held[row] = metal::select(own, replaces ? other : meeting(Field_sample(own), Field_sample(other), Field_sample(float4(1.0F))).value, given);
        return phase_mixed(held.surface, *reinterpret_cast<const thread metal_surface_properties*>(&rows), share.value);
    };
    const auto banded = [&] {
        const bool measured = replaces && held.conductor.total() + second.conductor.total() > 0.0F;
        return measured ? mix(held.metal_bands(), second.metal_bands(), share.value) : Band_spectrum();
    };
    const Dual<2> raised = second.height + (counted ? Dual<2>() : lift);
    const Dual<2> height = field(material_property_height, held.height, raised);
    const auto filmed = [&] { return counted ? mixed_by(held.coat, raised) : height + (held.coat - held.height).without_unresolved_variance(); };
    const auto way = [](const float2 moved) { return Field_sample(float4(moved, 0.0F, 0.0F)); };
    const auto moved = [&] { return replaces ? metal::mix(held.displacement, second.displacement, share.value) : meeting(way(held.displacement), way(second.displacement), share).value.xy; };
    const auto varied = [&](const uint wanted, const auto number, const auto variance) {
        const auto sampled = [&](const thread Surface_state& side) { return Dual<2>(side.*number, float2(0.0F), metal::float2x2(0.0F), side.spread.*variance); };
        return field(wanted, sampled(held), sampled(second));
    };
    const Dual<2> oxide = varied(material_property_oxide, &Surface_state::oxide, &Surface_spread::oxide);
    const Dual<2> deposit = varied(material_property_deposit, &Surface_state::deposit, &Surface_spread::deposit);
    const Dual<2> wear = varied(material_property_wear, &Surface_state::wear, &Surface_spread::wear);
    const Dual<2> heat = varied(material_property_heat, &Surface_state::heat, &Surface_spread::heat);
    const auto given = [&](const uint fine, const uint coarse, const float2 own, const float2 other) { return float2(field(fine, own.x, other.x).value, field(coarse, own.y, other.y).value); };
    const shading::Flakes flakes{
        given(material_property_glint_density, material_property_coarse_glint_density, held.flakes.density, second.flakes.density),
        given(material_property_glint_roughness, material_property_coarse_glint_roughness, held.flakes.roughness, second.flakes.roughness),
        field(material_property_coarse_glint_share, held.flakes.coarse, second.flakes.coarse).value
    };
    return held.with<&Surface_state::surface,
        &Surface_state::conductor,
        &Surface_state::height,
        &Surface_state::coat,
        &Surface_state::recess,
        &Surface_state::recess_extent,
        &Surface_state::displacement,
        &Surface_state::pores,
        &Surface_state::cells,
        &Surface_state::pore_depth,
        &Surface_state::moisture,
        &Surface_state::moisture_ior,
        &Surface_state::hardness,
        &Surface_state::oxide,
        &Surface_state::deposit,
        &Surface_state::wear,
        &Surface_state::heat,
        &Surface_state::spread,
        &Surface_state::age,
        &Surface_state::edge,
        &Surface_state::gap,
        &Surface_state::leveled,
        &Surface_state::element,
        &Surface_state::constituent,
        &Surface_state::lot,
        &Surface_state::flakes>(named < uint(material_property_height) ? faced() : held.surface,
        named == uint(material_property_conductor) ? banded() : held.conductor,
        height,
        relief ? filmed() : field(material_property_coat_height, held.coat, second.coat + (counted ? Dual<2>() : lift)),
        relief && replaces ? mix(held.recess, second.recess, share) : field(material_property_recess, held.recess, second.recess),
        relief && replaces && share.value > 0.5F ? second.recess_extent : held.recess_extent,
        named == uint(material_property_displacement) ? moved() : held.displacement,
        field(material_property_pores, held.pores, second.pores),
        field(material_property_pores, held.cells.field(), second.cells.field()),
        field(material_property_pore_depth, held.pore_depth, second.pore_depth),
        field(material_property_moisture, held.moisture.field(), second.moisture.field()),
        taken(material_property_moisture, held.moisture_ior, second.moisture_ior),
        field(material_property_hardness, held.hardness, second.hardness),
        oxide.value,
        deposit.value,
        wear.value,
        heat.value,
        Surface_spread{oxide.variance, deposit.variance, wear.variance, heat.variance},
        taken(material_property_age, held.age, second.age),
        taken(material_property_edge_distance, held.edge, second.edge),
        taken(material_property_joint_width, held.gap, second.gap),
        field(material_property_leveled, held.leveled.field(), second.leveled.field()),
        taken(material_property_element, held.element, second.element),
        taken(material_property_constituent, held.constituent, second.constituent),
        taken(material_property_lot, held.lot, second.lot),
        flakes);
}

[[gnu::always_inline]] static inline auto contributed(const material_contribution_rows gives, const Surface_state held, const Surface_state second, const Dual<2> share, const Dual<2> lift = 0.0F)
    -> Surface_state {
    return fold(Steps<field_rows_limit>(gives.count), held, [&](const uint index, const Surface_state before) {
        const material_contribution own = gives.first[index];
        return own.joined(before, second, share, lift);
    });
}

// --- [JOINS]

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
    const Mixture fired = weighed(float(first.heat > 0.0F), float(second.heat > 0.0F));
    const auto parted = [&](const auto number, const auto variance, const Dual<2>& by) {
        const auto held = [&](const thread Surface_state& side) { return Dual<2>(side.*number, float2(0.0F), metal::float2x2(0.0F), side.spread.*variance); };
        return mix(held(first), held(second), by).variance;
    };
    const auto& a = first.surroundings;
    const auto& b = second.surroundings;
    const auto blended_field = [&](const Differential x, const Differential y, const Dual<2>& by) { return Differential(mix(x.field(), y.field(), by)); };
    const auto around = with<&Surface_surroundings::sky,
        &Surface_surroundings::visibility,
        &Surface_surroundings::runoff,
        &Surface_surroundings::loose,
        &Surface_surroundings::water,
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
        &Surface_state::cells,
        &Surface_state::pore_depth,
        &Surface_state::moisture,
        &Surface_state::moisture_ior,
        &Surface_state::hardness,
        &Surface_state::body_hardness,
        &Surface_state::heat,
        &Surface_state::oxide,
        &Surface_state::deposit,
        &Surface_state::wear,
        &Surface_state::spread,
        &Surface_state::taken,
        &Surface_state::leveled,
        &Surface_state::local_visibility,
        &Surface_state::flakes>(phase_mixed(first.surface, second.surface, share.value),
        around,
        mix(first.height, second.height, share),
        mix(first.coat, second.coat, share, carried),
        mean(first.displacement, second.displacement),
        mix(first.recess, second.recess, share),
        (1.0F - share.value) * first.recess_extent.x < share.value * second.recess_extent.x ? second.recess_extent : first.recess_extent * float(share.value < 1.0F),
        first.surface.conductor.a + second.surface.conductor.a > 0.0F ? alloyed() : seen.conductor,
        mix(first.pores, second.pores, share),
        mix(first.cells.field(), second.cells.field(), share),
        mix(first.pore_depth, second.pore_depth, open),
        mix(first.moisture.field(), second.moisture.field(), open),
        Mixture::of(share.value, {first.pores.value * first.moisture.value, second.pores.value * second.moisture.value}).mean(first.moisture_ior, second.moisture_ior),
        mix(first.hardness, second.hardness, solid),
        first.body_hardness + second.body_hardness > 0.0F ? metal::mix(borne(first), borne(second), solid.value) : 0.0F,
        fired.mean(first.heat, second.heat),
        mean(first.oxide, second.oxide),
        mean(first.deposit, second.deposit),
        mean(first.wear, second.wear),
        Surface_spread{
            parted(&Surface_state::oxide, &Surface_spread::oxide, share),
            parted(&Surface_state::deposit, &Surface_spread::deposit, share),
            parted(&Surface_state::wear, &Surface_spread::wear, share),
            parted(&Surface_state::heat, &Surface_spread::heat, Dual<2>(fired.weights.y, float2(0.0F), metal::float2x2(0.0F), fired.weights.x * fired.weights.y))
        },
        mean(first.taken, second.taken),
        blended_field(first.leveled, second.leveled, share),
        mean(first.local_visibility, second.local_visibility),
        first.flakes.mixed(second.flakes, share.value));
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
    const auto shared = with<&Dual<2>::variance>(taken, metal::mix(taken.variance, occupancy, contrast));
    return gives.count > 0U ? contributed(gives, held, second, shared) : blended(held, second, shared);
}

inline auto material_layer::operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const -> Surface_state {
    const float carried = 1.0F - leveling;
    const Dual<2> left = thickness - held.surroundings.worn;
    const Dual<2> lift = held.coat * carried + left;
    const Dual<2> covering = area * shape_coverage(held.coat * leveling - second.coat - left, blend) * second.surface.opacity;
    const auto solid = with<&metal_surface_properties::opacity>(second.surface, 1.0F);
    const Surface_state over = second.with<&Surface_state::surface>(solid);
    return gives.count > 0U ? contributed(gives, held, over, with<&Dual<2>::variance>(covering, covering.value * (1.0F - covering.value)), lift) : covered(held, over.raised(lift), covering, carried);
}

#endif
