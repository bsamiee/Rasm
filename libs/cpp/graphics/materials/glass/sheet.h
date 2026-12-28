#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/relief.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_glass_constituent : uint32_t {
    material_glass_constituent_wire = material_solid_constituent_count,
    material_glass_constituent_coating,
    material_glass_constituent_backing,
    material_glass_constituent_filler
} material_glass_constituent;

typedef struct material_spin {
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Place the disc was spun about");
    float ring PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of a ring");
    float ring_pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance to the next ring, 0 for a sheet that was never spun");
    float striation PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of the fine spun striations");
    float striation_pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean spacing of the fine spun striations");
    float wobble PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Deviation of a ring from a circle");
    float bullion PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Glass left standing at the center");
    float bullion_radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius over which it thins out");
    float punty PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the scar where the rod broke off");
    float punty_radius PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Radius of that scar");
    uint32_t seed MEANING("Draw of the disc");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at) const -> Dual<2>;
#endif
} material_spin;

typedef struct material_glass_roller {
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Spacing of the roller impressions. A zero second spacing makes straight reeds");
    float depth PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Rise of a reed or depth of a pressed dish below its rim");
    float fillet PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Radius of the join between impressions");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction across the roller impressions");
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Irregularity of the spacing of pressed dishes");
    uint32_t seed MEANING("Draw of the roller engraving");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at) const -> Dual<2>;
#endif
} material_glass_roller;

typedef struct material_ribs {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between threads of glass that run down the face, 0 for none") USUAL(0.01F, 0.1F);
    float width PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Half the width of a thread at a third of its height") USUAL(0.0005F, 0.004F);
    float height PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Rise of a thread above the face, a groove below 0") USUAL(0.0002F, 0.002F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction from one thread to the next");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Deviation of a thread from its line") USUAL(0.0F, 0.002F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Length over which it strays") USUAL(0.02F, 0.2F);
    float drop PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of the drops that hang on a thread, 0 for none") USUAL(0.001F, 0.01F);
    float drop_height PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Rise of a drop above the face") USUAL(0.0003F, 0.003F);
    float drop_spacing PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between drops of one thread") USUAL(0.02F, 0.2F);
    uint32_t seed MEANING("Draw of the threads");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at) const -> Dual<2>;
#endif
} material_ribs;

typedef struct ROLE(finish, 0.2F) material_wires {
    packed_float3 color REFLECTANCE("Reflectance of the metal head-on, linear Rec.709");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the metal");
    packed_float2 spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between wires across and down, 0 for none") USUAL(0.0F, 0.025F);
    float diameter PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Diameter of a wire") USUAL(0.0004F, 0.001F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the mesh in the sheet");
    float anisotropy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Stretch of a highlight across the round of a wire");
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of the mesh over the thickness");
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance the rollers dragged a wire from its line");
    uint32_t seed MEANING("Draw of the mesh");
    STAGE
} material_wires;

typedef struct ROLE(finish, 0.5F) material_glass_coating {
    packed_float3 color COLOR("Color of an enamel or reflectance of a metal, linear Rec.709");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light it stops, 0 for a clear film");
    packed_float3 spoiled COLOR("The same once air and water reached it");
    float spoiled_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Its roughness then");
    packed_float3 backing COLOR("Color behind it, seen where it came away");
    float metalness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Enamel at 0, metal at 1");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the sound coating");
    float behind PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 on the near face, 1 seen through the sheet");
    float thickness PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Thickness of the coating") USUAL(0.05F, 60.0F);
    float ior PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Refractive index of a clear interference film, absent below 1");
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between dots across and down, 0 for a whole face") USUAL(0.0F, 0.01F);
    packed_float2 diameter PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Diameter of a dot where the grade starts and where it ends");
    packed_float2 grade PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Places down the sheet where the grade starts and ends");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of every other row over the pitch");
    float age PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Years since it was laid");
    float halo PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the spoiled rim around a loss");
    material_fronts losses MEANING("Where it comes away, by year");
    STAGE
} material_glass_coating;

typedef struct ROLE(substance, 0.5F) material_glass {
    material_glass_coating coating;
    material_solid sheet;
    material_glass_roller roller;
    material_spin spin;
    material_ribs ribs MEANING("Threads and drops laid on the near face");
    material_wires wires;
    uint32_t pane PARAMETER(parameter_unit_one, 0, 1, "A body whose far face the model holds at 0, a pane modelled as one face seen from both sides at 1");
    STAGE
} material_glass;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FORMING]

inline auto material_spin::operator()(const Surface_location at) const -> Dual<2> {
    const Dual<2> across = plane_axis(at, float2(1.0F, 0.0F)) - center.x;
    const Dual<2> down = plane_axis(at, float2(0.0F, 1.0F)) - center.y;
    const Dual<2> radius = length(across, down);
    const float reach = metal::max3(bullion_radius, ring_pitch, striation_pitch);
    const Dual<2> uneven = wobble * reach > 0.0F ? unit_fields(at, reach, 1.0F, branch(seed, 1U))[0] : Dual<2>();
    const Dual<2> strayed = radius + uneven * wobble;
    const auto waved = [&](const float pitch, const float rise, const uint stream) {
        const Dual<2> phase = strayed * safe_div(1.0F, pitch);
        return pitch * rise > 0.0F ? gradient_noise(branch(seed, stream))(Place<1, 2, true>{{{{phase, 0.0F}}}, metal::float2x2(1.0F), int2(0), 0U, 0U}) * rise : Dual<2>();
    };
    const Dual<2> fall = radius * safe_div(1.0F, bullion_radius);
    const auto scarred = [&] {
        const Dual<2> torn = unit_fields(at, 0.45F * punty_radius, 1.0F, branch(seed, 4U))[0];
        const Dual<2> rim = radius - punty_radius + torn * (0.3F * punty_radius);
        return coverage(rim, 0.08F * punty_radius) * (0.7F + torn * 0.3F) * punty;
    };
    return waved(ring_pitch, ring, 2U) + waved(striation_pitch, striation, 3U) + (bullion_radius > 0.0F ? exp(-squared(fall)) * bullion : Dual<2>())
           + (punty * punty_radius > 0.0F ? scarred() : Dual<2>());
}

inline auto material_glass_roller::operator()(const Surface_location at) const -> Dual<2> {
    const auto pressed = [&] {
        const Strand_guide axes = straight_guide(at, turn);
        const Dual<2> across = axes.along / pitch.x;
        const auto joined = [&](const Dual<2> inset, const float rounding) { return rounding > 0.0F ? squared(inset) / (length(inset, Dual<2>(rounding)) + rounding) : inset; };
        const auto reeded = [&] {
            const float radius = fillet / pitch.x;
            const Dual<2> inset = 0.5F - abs(across - metal::rint(across.value));
            const Dual<2> crest = joined(inset, radius) * (4.0F * (metal::length(float2(0.5F, radius)) + radius));
            const float seen = noise_visibility(metal::length(across.slope));
            return (crest * (2.0F - crest) * seen + 2.0F / 3.0F * (1.0F - seen)) * depth + hidden(across, 16.0F / 3.0F * depth * depth, seen);
        };
        const auto hammered = [&] {
            const Dual<2> along = axes.across / pitch.y;
            const Place<2, 2, true> place{{{{across, along}}}, metal::float2x2(1.0F), int2(0), seed, 0U};
            const Dual<2> inward = Cells<>{{}, scatter, 0.0F}(place).border();
            const float radius = fillet / metal::min(pitch.x, pitch.y);
            const Dual<2> dish = 1.0F - exp(squared(joined(inward, radius)) * -16.0F);
            return dish * depth;
        };
        return pitch.y > 0.0F ? hammered() : reeded();
    };
    return pitch.x > 0.0F && depth != 0.0F ? pressed() : Dual<2>();
}

inline auto material_ribs::operator()(const Surface_location at) const -> Dual<2> {
    const auto spun = [&] {
        const float pixel = at.footprint();
        const Strand_guide path = straight_guide(at, direction);
        const float line = metal::floor(path.along.value / spacing);
        const uint filament = pcg(uint3(as_type<uint>(int(line)), seed, 1U)).x;
        const Surface_location own{float3(path.across.value, 0.0F, 0.0F), float3(path.across.slope.x, 0.0F, 0.0F), float3(path.across.slope.y, 0.0F, 0.0F)};
        const Dual<2> strayed = wander > 0.0F ? undulation(own, float3(reach), filament) * wander : Dual<2>(0.0F);
        const Dual<2> beside = path.along - (line + 0.5F) * spacing + strayed;
        const auto hung = [&] {
            const Dual<2> run = path.across * (1.0F / drop_spacing) + unit_draws(uint2(filament)).x;
            const float place = metal::floor(run.value);
            const float2 draw = unit_draws(pcg(uint3(as_type<uint>(int(place)), filament, 2U))).xy;
            const float room = 1.0F - metal::min(2.0F * drop / drop_spacing, 1.0F);
            const Dual<2> from = (run - place - 0.5F - room * (draw.x - 0.5F)) * drop_spacing;
            return mound<2>(length(from, beside), drop * (0.5F + 0.5F * draw.y), pixel) * drop_height;
        };
        const Dual<2> risen = mound(beside, width, pixel) * height;
        const auto merged = [&] {
            const Dual<2> bead = hung();
            return height * drop_height < 0.0F ? risen + bead : drop_height < 0.0F ? min(risen, bead) : max(risen, bead);
        };
        return drop * metal::abs(drop_height) > 0.0F ? merged() : risen;
    };
    return spacing > 0.0F ? spun() : Dual<2>(0.0F);
}

// --- [REINFORCEMENT]

inline auto material_wires::operator()(const Surface_state held) const -> Surface_state {
    const auto meshed = [&] {
        const float2 mesh(spacing);
        const Dual<2> bent = swelled(held.stock, 0.0F, material_swell{.height = stray, .width = 4.0F * metal::max(mesh.x, mesh.y)}, leveled_melt, seed);
        const Strand_guide axes = straight_guide(held.stock, turn);
        const Dual<2> upright = mesh.x > 0.0F ? periodic_coverage(axes.along + bent, mesh.x, diameter) : Dual<2>();
        const Dual<2> level = mesh.y > 0.0F ? periodic_coverage(axes.across + bent, mesh.y, diameter) : Dual<2>();
        const Dual<2> covered = upright + level - upright * level;
        const float2 stretched = slope_moment(anisotropy, turn) * safe_div(upright.value - level.value, covered.value);
        const auto wire = with<&metal_surface_properties::anisotropy>(metallic_beneath(held.surface, float3(color), roughness, depth), stretched);
        return held.replaced(wire, covered, material_glass_constituent_wire);
    };
    return diameter > 0.0F && metal::any(float2(spacing) > 0.0F) ? meshed() : held;
}

// --- [COATINGS]

inline auto material_glass_coating::operator()(const Surface_state held) const -> Surface_state {
    const bool interference = ior >= 1.0F && thickness > 0.0F;
    const auto dotted = [&] {
        const Dual<2> across = plane_axis(held.site, float2(1.0F, 0.0F));
        const Dual<2> down = plane_axis(held.site, float2(0.0F, 1.0F));
        const Dual<2> breadth = mix(Dual<2>(diameter.x), diameter.y, saturate((down - grade.x) * safe_div(1.0F, grade.y - grade.x)));
        const Dual<2> center = fold(Steps<2U>(), Dual<2>(INFINITY), [&](const uint index, const Dual<2> nearest) {
            const float row = metal::floor(down.value / pitch.y - 0.5F) + float(index);
            const Dual<2> beside = across - pitch.x * (0.5F + stagger * (row - 2.0F * metal::floor(0.5F * row)));
            return min(nearest, length(beside - pitch.x * metal::rint(beside.value / pitch.x), down - pitch.y * (row + 0.5F)));
        });
        const Dual<2> mean = saturate(squared(breadth) * (M_PI_4_F / (pitch.x * pitch.y)));
        return breadth.value > 0.0F ? mix(mean, coverage(center - breadth * 0.5F), noise_visibility(held.site.footprint() / metal::min(pitch.x, pitch.y))) : Dual<2>();
    };
    const auto laid = [&] {
        const Dual<2> printed = pitch.x > 0.0F && pitch.y > 0.0F ? dotted() : Dual<2>(1.0F);
        const float covered = printed.value;
        const Front loss = age > 0.0F ? losses(held, age) : Front{};
        const float gone = loss.covered.value;
        const float bitten = 1.0F - smootherstep(0.0F, halo, -loss.depth.value);
        const float3 seen = metal::mix(float3(color), float3(spoiled), bitten);
        const float worn = metal::mix(roughness, spoiled_roughness, bitten);
        const float3 passed = material_medium::of(held.surface).transmitted(2.0F * behind * held.surface.thickness).rgb;
        const auto filmed = with<&metal_surface_properties::film_weight, &metal_surface_properties::film_thickness, &metal_surface_properties::film_ior>(held.surface, 1.0F, thickness, ior);
        const auto enamel = with<&metal_surface_properties::roughness>(beneath(held.surface, seen * passed), metal::mix(worn, held.surface.roughness, behind));
        const auto stopped = phase_mixed(enamel, metallic_beneath(held.surface, seen, worn, behind), metalness);
        const auto exposed = beneath(held.surface, float3(backing) * passed);
        const auto damaged = phase_mixed(stopped, exposed, gone);
        constexpr float micrometer = 1.0e-6F;
        return (interference ? held.replaced(filmed, covered * (1.0F - gone), held.constituent) : held)
            .replaced(damaged, opacity * covered, gone > 0.5F ? material_glass_constituent_backing : material_glass_constituent_coating)
            .with<&Surface_state::oxide>(metal::max(held.oxide, bitten * covered))
            .raised(printed * (1.0F - loss.covered) * (thickness * micrometer * (1.0F - behind)));
    };
    return opacity > 0.0F || interference ? laid() : held;
}

// --- [LAYERING]

inline auto material_glass::operator()(const Surface_state held) const -> Surface_state {
    const float spun = metal::max(metal::max(spin.ring, spin.striation), metal::max(spin.bullion, spin.punty));
    const auto formed = [&](const Surface_state at) {
        const Dual<2> roundel = spun > 0.0F ? spin(at.stock) : Dual<2>();
        return sheet.formed(at, roller(at.stock) + roundel + ribs(at.stock)) >> wires;
    };
    const Surface_state made = sheet.cleaved(held, formed) >> coating;
    return pane > 0U ? made.with<&Surface_state::surface>(with<&metal_surface_properties::thin_wall>(made.surface, 1.0F)) : made;
}

#endif
