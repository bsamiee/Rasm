#pragma once

#include "constituents.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_sheet_ties = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_tie {
    packed_float2 place PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of the eyelet, nail, knot or sealed corner");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius within which it holds the sheet, 0 for none") USUAL(0.002F, 0.015F);
    float pull PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Stretch of the sheet at that radius, which eases with distance") USUAL(0.0F, 0.3F);
} material_tie;

typedef struct ROLE(finish, 0.3F) material_tension {
    material_tie ties MEANING("Places that hold the sheet")[material_sheet_ties];
    uint32_t count PARAMETER(parameter_unit_one, 0, material_sheet_ties, "Ties in use");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Thickness of the sheet once drawn, which a wrinkle's width follows, 0 for a sheet left alone") USUAL(0.00001F, 0.001F);
    float opening PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Radius of the hole over that of its metal ring, 0 for ties without an eyelet") USUAL(0.0F, 0.7F);
    packed_float3 ring REFLECTANCE("Color of that ring, linear Rec.709");
    float ring_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that ring") USUAL(0.1F, 0.4F);
    float strain PARAMETER(parameter_unit_one, 0.0F, 5.0F, "Stretch of the sheet between the edges it is pulled over") USUAL(0.0F, 2.5F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of that pull");
    float span PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between those edges, or from tie to tie") USUAL(0.1F, 2.0F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the width a pull takes away that folds into wrinkles, the rest narrowing the sheet") USUAL(0.0F, 0.2F);
    float sag PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Depth the sheet hangs between what holds it, billowing below 0") USUAL(0.0F, 0.05F);
    float banding PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between the thick and thin bands an uneven draw leaves across the pull, 0 for an even one") USUAL(0.0F, 0.1F);
    float yielding PARAMETER(parameter_unit_one, 0.0F, 5.0F, "Stretch at which the plastic begins to whiten") USUAL(0.1F, 2.0F);
    float whitening PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light the voids of a sheet stretched to twice that turn aside, evenly every way") USUAL(0.0F, 40000.0F);
    uint32_t seed MEANING("Draw of the wrinkles");
#ifdef __METAL_VERSION__
    auto pulled(const Surface_location at) const -> struct Taut_sheet;
    auto whitened(const metal_surface_properties sheet, const float reached) const -> metal_surface_properties;
#endif
    STAGE
} material_tension;

#ifdef __METAL_VERSION__

struct Taut_sheet {
    Dual<2> rise = 0.0F;
    Dual<2> strain = 0.0F;
    Dual<2> hole = 0.0F;
    Dual<2> ring = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_tension::pulled(const Surface_location at) const -> Taut_sheet {
    constexpr float narrowing = 0.45F;
    constexpr float wavelength = 2.0155F;
    constexpr float amplitude = M_SQRT2_F * M_1_PI_F;
    constexpr float cell = 0.6F;
    constexpr float reach = 0.5F;
    constexpr float contrast = 0.6F;
    constexpr float lobes = 3.0F;
    const float stiffness = wavelength * metal::sqrt(thickness);
    const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F));
    const Dual<2> y = plane_axis(at, float2(0.0F, 1.0F));
    const auto stretched = [&]() -> Taut_sheet {
        const auto axis = rotation(-direction);
        const auto into = [&](const float3 value) { return float3(axis * value.xy, value.z); };
        const Surface_location own{into(at.point), into(at.dx), into(at.dy)};
        const float width = stiffness * metal::sqrt(span) * metal::powr(strain, -0.25F);
        const float height = amplitude * metal::sqrt(gathering * narrowing * strain) * width;
        const Dual<2> folds = height > 0.0F ? undulation(own, float3(reach * span, cell * width, 1.0F), branch(seed, 1U)) * (M_SQRT1_2_F * height) : Dual<2>();
        const Dual<2> uneven = banding > 0.0F ? max(1.0F + contrast * undulation(own, float3(banding, 8.0F * banding, 1.0F), branch(seed, 2U)), 0.0F) : Dual<2>(1.0F);
        return {folds, strain * uneven};
    };
    const auto tied = [&](const uint index, const Taut_sheet held) -> Taut_sheet {
        const material_tie tie = ties[index];
        const Dual<2> dx = x - tie.place.x;
        const Dual<2> dy = y - tie.place.y;
        const Dual<2> away = length(dx, dy);
        const Dual<2> eased = away.value > tie.radius ? tie.radius / away : Dual<2>(1.0F);
        const auto gathered = [&] {
            const float scale = stiffness * metal::powr(tie.pull * tie.radius, -0.25F);
            const Dual<2> doubling = log(max(powr(away, 0.25F) * (math_tau / scale), 1.0F)) * M_LOG2E_F;
            const float octave = metal::floor(doubling.value);
            const Dual<2> around = turn(dx, dy);
            const auto wave = [&](const float level) {
                const float2 draw = unit_draws(seed, index, as_type<uint>(int(level))).xy;
                return cospi((around * metal::exp2(level) + draw.x) * 2.0F) * (1.0F + contrast * cospi((around * lobes + draw.y) * 2.0F));
            };
            const Dual<2> finer = smoothstep(0.0F, 1.0F, doubling - octave);
            const Dual<2> fading = 1.0F / (1.0F + squared(away * safe_div(1.0F, span)));
            const float share = metal::sqrt(gathering * tie.pull);
            const float width = scale * metal::powr(away.value, 0.75F);
            const float seen = frequency_clamp(at.footprint() / width);
            const Dual<2> height = powr(away, -0.25F) * (amplitude * share * scale * tie.radius) * fading * smoothstep(tie.radius, 2.0F * tie.radius, away);
            const float slope = 2.0F * share * eased.value * fading.value;
            return mix(wave(octave), wave(octave + 1.0F), finer) * height * seen + at.hidden(slope * slope, seen);
        };
        const Dual<2> folds = away.value > tie.radius && tie.pull * gathering > 0.0F ? gathered() : Dual<2>();
        const float hollow = opening * tie.radius;
        const Dual<2> hole = opening > 0.0F ? shape_coverage(away - hollow) : Dual<2>();
        const Dual<2> metal_ring = opening > 0.0F ? shape_coverage(away - tie.radius) * (1.0F - hole) : Dual<2>();
        const Dual<2> crown = 1.0F - squared((away * 2.0F - (tie.radius + hollow)) / (tie.radius - hollow));
        const Dual<2> raised = opening > 0.0F ? max(crown, 0.0F) * (0.25F * (tie.radius - hollow)) : Dual<2>();
        return tie.radius > 0.0F ? Taut_sheet{held.rise + folds + raised, held.strain + tie.pull * eased, max(held.hole, hole), max(held.ring, metal_ring)} : held;
    };
    const auto hung = [&] {
        const Dual<2> middle = plane_axis(at, bearing(direction)) / span;
        const auto lowered = [&](const uint index, const Dual<2> hanging) {
            const float2 place(ties[index].place);
            const Dual<2> away = (squared(x - place.x) + squared(y - place.y)) * (4.0F / (span * span));
            return hanging * (1.0F - exp(-away));
        };
        const Dual<2> between = count > 0U ? Dual<2>(1.0F) : 0.5F - 0.5F * cospi(middle * 2.0F);
        return fold(Steps<material_sheet_ties>(count), between, lowered) * -sag;
    };
    const Taut_sheet drawn = strain * span > 0.0F ? stretched() : Taut_sheet{0.0F, strain};
    const Taut_sheet held = fold(Steps<material_sheet_ties>(count), drawn, tied);
    return span > 0.0F && sag != 0.0F ? with<&Taut_sheet::rise>(held, held.rise + hung()) : held;
}

inline auto material_tension::whitened(const metal_surface_properties sheet, const float reached) const -> metal_surface_properties {
    const auto drawn = [&] {
        const material_constituent body = material_constituent::of(sheet);
        const float voided = yielding > 0.0F ? metal::smoothstep(yielding, 2.0F * yielding, reached) : 1.0F;
        const float turned = metal::dot(float3(body.scattering), float3(1.0F / 3.0F));
        const float returned = whitening * voided;
        const auto pale = body.attenuating(float3(body.absorption), float3(body.scattering) + returned, body.asymmetry * safe_div(turned, turned + returned));
        return pale.filling(sheet, sheet.thickness * (1.0F + strain) / (1.0F + reached));
    };
    return sheet.transmission.a > 0.0F ? drawn() : sheet;
}

inline auto material_tension::operator()(const Surface_state held) const -> Surface_state {
    const auto taut = [&] {
        const Taut_sheet found = pulled(held.site);
        const auto sheet = whitened(held.surface, found.strain.value);
        const auto open = with<&metal_surface_properties::opacity>(sheet, sheet.opacity * (1.0F - found.hole.value));
        const auto metal_ring = metallic_beneath(dielectric_surface(), float3(ring), ring_roughness, 0.0F);
        return held.with<&Surface_state::surface>(phase_mixed(open, metal_ring, found.ring.value)).raised(found.rise);
    };
    return thickness > 0.0F ? taut() : held;
}

#endif
