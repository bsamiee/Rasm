#pragma once

#include "graphics/materials/metals/sheet.h"
#include "graphics/materials/organic/hide.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/weathering/handling.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/relief.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_granule_colors = 3, material_scuff_kinds = 2, material_clouding_kinds = 2, material_secondary_gates = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.1F) material_polymer {
    packed_float3 color COLOR("Color of the filled body, linear Rec.709");
    float scattered PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light that scatters inside that body");
    packed_float3 radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean free path of that light per channel") USUAL(0.0003F, 0.005F);
    packed_float3 tint COLOR("Color light reaches after the depth, linear Rec.709");
    float clearness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light that crosses the body");
    packed_float3 cloudiness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Scattering of that light per channel over the depth");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance inside the body after which light has the tint, 0 for a body too clear to measure");
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Reciprocal of the Abbe number") USUAL(0.0F, 0.04F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Index of refraction") USUAL(1.4F, 1.6F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness a polished mold leaves");
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the reflection a wider lobe takes, as fillers and crystallites below the face scatter it");
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe between the roughness and 1");
    float diffuse_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flattening of the body's falloff, as fillers at a matte face turn light back");
    STAGE
} material_polymer;

typedef struct ROLE(finish, 0.05F) material_foaming {
    float size PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of the largest pores, 0 for a solid face") USUAL(0.0003F, 0.01F);
    float least PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Smallest over largest length within a generation");
    float share PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Area all pores would take side by side, above 1 where they overlap");
    uint32_t generations PARAMETER(parameter_unit_one, 1, 16, "Generations of pores");
    float ratio PARAMETER(parameter_unit_one, 0.1F, 0.9F, "Size of each generation over the one before");
    float falloff PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Area each generation takes over the one before");
    float depth PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Depth of a pore over half its width");
    float cut PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far that depth varies, as a face cuts bubbles near their pole or their middle");
    float window PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the largest pores a film closes, fewer of the smaller ones");
    float film PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of that film over the depth of its pore");
    float stretch PARAMETER(parameter_unit_one, 1.0F, 10.0F, "Length over width of the slimmest pores, the others lying between it and round") USUAL(1.0F, 4.0F);
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of an outline over half its width") USUAL(0.0F, 0.3F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of that length");
    float swirl PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance over which that direction wanders, 0 for one direction");
    float skin PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a closed skin levels the pores at the face");
    float glow PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Further times light meets the walls of the deepest pores before it leaves") USUAL(0.0F, 2.0F);
    uint32_t seed MEANING("Draw of the pores");
    STAGE
} material_foaming;

typedef struct ROLE(finish, 0.01F) material_erosion {
    float grade PARAMETER(parameter_unit_one, 0.0F, 45.0F, "VDI 3400 number of the eroded mold, 20 more for ten times the roughness, 0 for a polished one") USUAL(12.0F, 45.0F);
    float breadth PARAMETER(parameter_unit_one, 5.0F, 200.0F, "Width of a crater over the mean roughness") USUAL(20.0F, 60.0F);
    uint32_t seed MEANING("Draw of the sparks");
    STAGE
} material_erosion;

typedef struct ROLE(finish, 0.02F) material_etching {
    float pitch PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Distance between islands of the resist") USUAL(0.0002F, 0.003F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure of an outline each halving of that distance keeps") USUAL(0.2F, 0.6F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the mold the acid reached, 0 for none");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Depth of the bite, which stands up on the part") USUAL(0.00001F, 0.0002F);
    float undercut PARAMETER(parameter_unit_one, 0.01F, 4.0F, "Width of a wall over its depth");
    uint32_t seed MEANING("Draw of the resist");
    STAGE
} material_etching;

typedef struct ROLE(finish, 0.1F) material_bosses {
    material_stamping shapes MEANING("Studs, dimples or bubbles the mold holds, their section falling below 0 for a pit");
    float failing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of them that wore or collapsed");
    float slump PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Most of its height one of those lost at its crown, 0 for none");
    float crumple PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between places of one that gave way more, 0 where each sank whole") USUAL(0.001F, 0.02F);
    STAGE
} material_bosses;

typedef struct ROLE(finish, 0.2F) material_tread {
    packed_float2 width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Widths grooves alternate between") USUAL(0.002F, 0.015F);
    float notch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the slot cut outward at each corner of a zigzag, 0 for none");
    float notch_length PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Length of that slot past the groove");
    float pitch PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance between grooves") USUAL(0.02F, 0.12F);
    float period PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Length of a zigzag");
    float swing PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Largest departure of a zigzag from its line, 0 for a rib");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of a groove, 0 for a plain face") USUAL(0.001F, 0.015F);
    float draft PARAMETER(parameter_unit_meter, 0.00001F, 0.05F, "Width of its sloping side");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction grooves run in");
    STAGE
} material_tread;

typedef struct material_mold_gate {
    packed_float2 position PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Place the additional gate feeds the mold");
    float rate PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Speed of this flow front relative to the first gate, 0 for a closed gate");
    float delay PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Travel of the first front before this gate opens");
} material_mold_gate;

typedef struct ROLE(finish, 0.2F) material_molding {
    packed_float2 gate PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Place the melt entered the mold");
    material_mold_gate gates MEANING("Other gates feeding the same cavity")[material_secondary_gates];
    float surge PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance the front moved between two stalls, 0 for an even flow") USUAL(0.002F, 0.03F);
    float dulling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness a stalled front adds");
    float ripple PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Height of the marks it leaves");
    float rib PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between ribs behind the face, 0 for none");
    float rib_width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Half the width of the hollow over a rib") USUAL(0.001F, 0.01F);
    float sink PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Depth the face sinks over a rib as it cools") USUAL(0.00001F, 0.0002F);
    float parting PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between parting lines of the mold, 0 for none");
    float flash PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Mean height of the plastic squeezed into a parting line");
    float torn PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of that height along the line, 0 where it was trimmed");
    float straying PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Distance over which a stalled front or a torn line wanders, over the surge or the gap") USUAL(4.0F, 16.0F);
    float mismatch PARAMETER(parameter_unit_meter, -0.005F, 0.005F, "Step between the two halves");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of the line") USUAL(0.00005F, 0.0005F);
    packed_float2 seam_center PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Center of a parting line segment");
    float seam_turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction along the parting line");
    float seam_length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of the parting segment, 0 for evenly spaced straight lines");
    float weld_width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Half-width of a seam where solidifying flow fronts meet");
    float weld_depth PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Deepest recess where opposing flow fronts meet");
    float skin PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness of solid material that takes bending strain around sinks and seams");
    float yield_strain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Bending strain at which microscopic voids begin to whiten the polymer");
    float whitening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the strained polymer that scatters light in microscopic voids");
    uint32_t seed MEANING("Draw of the shot");
    STAGE
} material_molding;

typedef struct ROLE(finish, 0.02F) material_printing {
    float layer PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of a printed layer, or distance between beads of a face filled line by line, 0 for a molded part") USUAL(0.00005F, 0.0008F);
    float bulge PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Swell of a bead's side over half the layer") USUAL(0.05F, 0.5F);
    float wobble PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Standard deviation of a layer from the wall") USUAL(0.0F, 0.00003F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance along a layer between departures, 0 for a straight one") USUAL(0.005F, 0.05F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction layers run in");
    float seam PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Height of the drop where a loop starts and ends, 0 for a hidden one");
    float loop PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of a loop, which brings the drop back, 0 where layers never start again");
    float scatter PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Standard deviation of that place between layers");
    uint32_t seed MEANING("Draw of the print");
    STAGE
} material_printing;

typedef struct material_granule {
    packed_float3 color COLOR("Color of a granule, linear Rec.709");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the granules that have it, the body keeping the rest");
} material_granule;

typedef struct ROLE(finish, 0.1F) material_granules {
    material_creases bed MEANING("Network of the pressed granules, none at a steepness of 0");
    material_granule kinds MEANING("Granules mixed into those of the body")[material_granule_colors];
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between granules") USUAL(0.0F, 0.3F);
    float mottling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between patches of the floor") USUAL(0.0F, 0.2F);
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a patch, 0 for an even mix") USUAL(0.05F, 0.5F);
    uint32_t seed MEANING("Draw of the mix");
    STAGE
} material_granules;

typedef struct ROLE(wear, 0.2F) material_clouding {
    packed_float3 color COLOR("Color of the wax, sulfur or crushed plastic on the face, linear Rec.709");
    float hiding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the body it hides, 0 changing the shine alone");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the clouded face");
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share of the face it takes, 0 for none");
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between thick places, 0 for an even film") USUAL(0.01F, 0.2F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of that share between places");
    uint32_t seed MEANING("Draw of the clouds");
    STAGE
} material_clouding;

typedef struct ROLE(substance, 0.1F) material_molded {
    material_polymer body;
    material_granules granules;
    material_foaming foam;
    material_emboss grain MEANING("Skin or cloth copied into the mold");
    material_etching etching;
    material_erosion erosion;
    material_bosses bosses;
    material_tread tread;
    material_molding molding;
    material_printing printing;
    material_dents dents MEANING("Places something pressed in, none at a share of 0");
    material_scratches scuffs MEANING("Single scratches, then bundles of hairlines, none at a density of 0")[material_scuff_kinds];
    material_clouding clouds MEANING("Rubbed places and films that rose to the face")[material_clouding_kinds];
    STAGE
} material_molded;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto sample_clouding(const Surface_location at, const float patch, const float deviation, const uint seed) -> Dual<2> {
    constexpr float finest = 0x1p-4F;
    return deviation > 0.0F && patch > 0.0F ? wander(at.point, patch, brownian, 1.0F, metal::max(at.footprint(), finest * patch), seed).uneven(0, at)(deviation) : 1.0F;
}

static inline auto set_polymer_color(const metal_surface_properties surface, const float3 color) -> metal_surface_properties {
    return with<&metal_surface_properties::base, &metal_surface_properties::subsurface>(surface, float4(color, surface.base.a), float4(color, surface.subsurface.a));
}

// --- [POLYMER_MATRIX]

inline auto material_polymer::operator()(const Surface_state held) const -> Surface_state {
    const metal_surface_properties host = held.surface;
    const auto filled = with<&metal_surface_properties::base, &metal_surface_properties::conductor, &metal_surface_properties::subsurface, &metal_surface_properties::subsurface_radius>(
        host, float4(float3(color), 1.0F), float4(host.conductor.rgb, 0.0F), float4(float3(color), scattered), float4(float3(radius), 0.0F));
    const auto cleared = with<&metal_surface_properties::transmission, &metal_surface_properties::transmission_depth, &metal_surface_properties::scattering, &metal_surface_properties::dispersion>(
        filled, float4(float3(tint), clearness), depth, float4(float3(cloudiness), 0.0F), dispersion);
    return held.with<&Surface_state::surface>(with<&metal_surface_properties::ior,
        &metal_surface_properties::roughness,
        &metal_surface_properties::haze,
        &metal_surface_properties::haze_spread,
        &metal_surface_properties::diffuse_roughness>(cleared, ior, roughness, haze, haze_spread, diffuse_roughness));
}

inline auto material_granules::operator()(const Surface_state held) const -> Surface_state {
    const auto pressed = [&] {
        const Crease_relief found = sample_creases(bed, held.stock);
        const float4 draw = unit_draws(pcg(uint4(found.element, seed, 0U, 0U)));
        const float3 bare = held.surface.base.rgb;
        const metal::float2x4 picked = fold(Steps<material_granule_colors>(), metal::float2x4(float4(bare, draw.x), float4(bare, 0.0F)), [&](const uint index, const metal::float2x4 sum) {
            const material_granule kind = kinds[index];
            const float left = sum[0].w - kind.share;
            const float3 tone(kind.color);
            return metal::float2x4(float4(metal::select(sum[0].rgb, tone, bool3(sum[0].w >= 0.0F && left < 0.0F)), left), sum[1] + metal::min(kind.share, 1.0F - sum[1].w) * float4(tone - bare, 1.0F));
        });
        const float3 tone = metal::mix(picked[1].rgb, picked[0].rgb * lognormal(shade, normal_quantile(draw.y)), found.seen) * sample_clouding(held.stock, patch, mottling, branch(seed, 1U)).value;
        return held.raised(-found.depth)
            .with<&Surface_state::surface, &Surface_state::pores, &Surface_state::wear, &Surface_state::edge, &Surface_state::element>(set_polymer_color(held.surface, metal::min(tone, 1.0F)),
                max(held.pores, found.openness),
                metal::max(held.wear, bed.strain * found.openness.value),
                max(held.edge, found.edge),
                found.element);
    };
    return bed.formed() ? pressed() : held;
}

inline auto material_foaming::operator()(const Surface_state held) const -> Surface_state {
    const auto opened = [&] {
        const Surface_location at = held.stock;
        const float pixel = at.footprint();
        const Dual<2> lean = swirl > 0.0F ? M_PI_4_F * wander<2U>(at.point, swirl, brownian, 1.0F, pixel, branch(seed, 1U)).uneven(0, at).standard : 0.0F;
        const auto axes = rotation(turn + lean.value);
        const Dual<2> cosine = lean.mapped(axes[0].x, -axes[0].y, -axes[0].x);
        const Dual<2> sine = lean.mapped(axes[0].y, axes[0].x, -axes[0].y);
        const auto strayed = [&](const uint stream) { return irregularity > 0.0F ? undulation(at, float3(0.5F * size), branch(seed, stream)) * irregularity : Dual<2>(); };
        const Dual_vector<2, 2> stray{{{strayed(2U), strayed(3U)}}};
        const float swollen = 1.0F + farthest_deviation * irregularity;
        const float width = safe_div(metal::log(stretch), stretch - 1.0F, 1.0F);
        const float slimness = width / (swollen * swollen);
        const float mean = (2.0F / 3.0F) * depth * (1.0F - 0.5F * cut) / (stretch * width);
        const float power = 2.0F * depth * depth * (1.0F - cut * (1.0F - cut / 3.0F));
        const float lengthwise_power = power * (1.0F + stretch) / (2.0F * stretch * stretch * width);
        const Dual<2> walls = hidden(plane_axis(at, axes[0]), lengthwise_power) + hidden(plane_axis(at, axes[1]), power);
        const auto deepest = [&](const Dual<2> above, const Strewn<2> pore) {
            const float aspect = metal::mix(1.0F, stretch, pore.draw.w);
            const float radius = pore.radius / swollen;
            const Dual<2> lengthwise = (pore.local[0] * cosine + pore.local[1] * sine) * swollen + stray[0];
            const Dual<2> crosswise = (pore.local[1] * cosine - pore.local[0] * sine) * (swollen * aspect) + stray[1];
            const Dual<2> squared_radius = squared(lengthwise) + squared(crosswise);
            const float kept = metal::select(1.0F, film, pore.draw.z * size < 2.0F * window * radius);
            return max(above, (1.0F - squared(squared_radius)) * (kept * depth * (1.0F - cut * pore.draw.y) * radius / aspect));
        };
        const auto joined = [&](const Dual<2> coarser, const Dual<2> drawn, const Strewn_level level) {
            const float taken = shading::removed_share(level.share * slimness);
            const float radius = level.radius / swollen;
            const float closed = window * 2.0F * radius / size;
            const float level_sunk = taken * mean * radius * (1.0F - closed * (1.0F - film));
            const float level_power = taken * (1.0F - closed * (1.0F - film * film)) * level.hidden();
            return coarser + mix(Dual<2>(level_sunk), drawn, level.seen) + walls * metal::sqrt(level_power);
        };
        const Strewing law{.share = share / slimness, .size = size * swollen, .least = least, .ratio = ratio, .falloff = falloff, .levels = generations};
        const Dual<2> sunk = strewn<2>(law, at, branch(seed, 4U), Dual<2>(), deepest, joined) * (1.0F - skin);
        const Dual<2> buried = saturate(2.0F * sunk / (size * depth));
        const auto deepened = [&](const float3 color) { return metal::powr(metal::max(color, 0.0F), 1.0F + glow * buried.value); };
        const auto shaded =
            with<&metal_surface_properties::conductor>(set_polymer_color(held.surface, deepened(held.surface.base.rgb)), float4(deepened(held.surface.conductor.rgb), held.surface.conductor.a));
        return held.raised(-sunk).with<&Surface_state::surface, &Surface_state::pores>(shaded, max(held.pores, buried));
    };
    return size * depth * share * stretch > 0.0F && skin < 1.0F ? opened() : held;
}

// --- [MOLDING]

inline auto material_erosion::operator()(const Surface_state held) const -> Surface_state {
    constexpr float mean_over_peak = 0.1524F;
    constexpr float exposed_power = 0.234F;
    const float roughness = 1.0e-7F * metal::exp10(grade / 20.0F);
    const float peak = roughness / mean_over_peak;
    const auto sparked = [&] {
        const Tooled_relief pebbled =
            struck({.share = 4.0F, .size = breadth * roughness, .least = 0.5F, .slope = -4.0F / (mean_over_peak * breadth), .spread = 0.3F, .softness = 0.1F * peak, .abundance = 1.0F, .grades = 2U},
                held.stock,
                seed);
        return held.raised(pebbled.height + hidden(pebbled.spread * exposed_power));
    };
    return grade * breadth > 0.0F ? sparked() : held;
}

inline auto material_etching::operator()(const Surface_state held) const -> Surface_state {
    const auto bitten = [&] {
        const float pixel = held.stock.footprint();
        const float seen = noise_visibility(pixel / pitch);
        const Dual<2> level = ruggedness(held.stock, float3(pitch), raggedness, seed) + normal_quantile(metal::clamp(share, FLT_EPSILON, 1.0F - FLT_EPSILON));
        const Dual<2> reached = coverage(-level, length(gradient(level.without_unresolved_variance())) * safe_div(undercut * depth, pixel));
        const float walls = 4.0F * share * (1.0F - share) * depth / (undercut * pitch);
        return held.raised(mix(Dual<2>(share), reached, seen) * depth + held.stock.hidden(walls, seen));
    };
    return share * depth * undercut * pitch > 0.0F ? bitten() : held;
}

inline auto material_bosses::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state pressed = shapes(held);
    const float2 draw = unit_draws(pcg(uint3(pressed.element, 1U, 0U))).xy;
    const auto sunken = [&] {
        const Dual<2> rise = pressed.height - held.height;
        const Dual<2> given = crumple > 0.0F ? coverage(-undulation(held.stock, float3(crumple), pressed.element), farthest_deviation) : Dual<2>(draw.y);
        return pressed.raised(rise * abs(rise) * given * (-slump / shapes.gauge));
    };
    return shapes.gauge * slump > 0.0F && draw.x < failing ? sunken() : pressed;
}

inline auto material_tread::operator()(const Surface_state held) const -> Surface_state {
    const auto grooved = [&] {
        const Strand_guide path = straight_guide(held.site, turn);
        const Dual<2> phase = path.along * (2.0F / period);
        const float corner = metal::rint(phase.value);
        const float outward = 4.0F * metal::fract(0.5F * corner) - 1.0F;
        const Dual<2> run = abs(phase - corner);
        const Dual<2> across = path.across - (1.0F - run * 2.0F) * (outward * swing);
        const float upright = metal::rsqrt(1.0F + 16.0F * swing * swing / (period * period));
        const float line = metal::floor(across.value / pitch);
        const float half_width = 0.5F * width[int(line) & 1];
        const Dual<2> from = (across - (line + 0.5F) * pitch) * (upright * outward);
        const Dual<2> groove = abs(from) - half_width;
        const Dual<2> slot = max(run * (0.5F * period) - 0.5F * notch, max(from - (half_width + notch_length), -from));
        const Dual<2> beside = min(groove, slot);
        return held.raised(coverage(beside, draft) * -depth).with<&Surface_state::edge>(max(held.edge, -beside));
    };
    return metal::min3(depth, pitch, period) > 0.0F ? grooved() : held;
}

inline auto material_molding::operator()(const Surface_state held) const -> Surface_state {
    struct Arrival {
        Dual<2> time;
        Dual_vector<2, 2> direction;
        float rate;
    };

    struct Fronts {
        Arrival first;
        Arrival second;
    };

    const Surface_location at = held.site;
    const float pixel = at.footprint();
    const Dual_vector<2, 2> position{{{plane_axis(at, float2(1.0F, 0.0F)), plane_axis(at, float2(0.0F, 1.0F))}}};
    const auto spreads_from = [&](const float2 inlet, const float rate, const float delay) {
        const auto offset = position - inlet;
        const Dual<2> radius = length(offset);
        return Arrival{radius / rate + delay, offset * safe_div(1.0F, radius), rate};
    };
    const Fronts fronts = fold(Steps<material_secondary_gates>(), Fronts{spreads_from(float2(gate), 1.0F, 0.0F), {INFINITY, {}, 1.0F}}, [&](const uint index, const Fronts ahead) {
        const material_mold_gate inlet = gates[index];
        const auto reached = [&] {
            const Arrival front = spreads_from(float2(inlet.position), inlet.rate, inlet.delay);
            return front.time.value < ahead.first.time.value ? Fronts{front, ahead.first} : Fronts{ahead.first, front.time.value < ahead.second.time.value ? front : ahead.second};
        };
        return inlet.rate > 0.0F ? reached() : ahead;
    });
    const auto stalled = [&] {
        const Dual<2> front = fronts.first.time / surge + (straying > 0.0F ? undulation(at, float3(straying * surge), branch(seed, 1U)) : Dual<2>());
        const Dual<2> seen = noise_visibility(length(gradient(front.without_unresolved_variance())));
        const float strength = unit_draws(pcg(uint3(as_type<uint>(int(metal::rint(front.value))), seed, 2U))).x;
        const Dual<2> stall = (cospi(front * 2.0F) + 1.0F) * (0.5F * strength);
        const Dual<2> relief = mix(Dual<2>(0.25F), stall, seen) + hidden(front, M_PI_F * M_PI_F / 6.0F, seen.value);
        const float worn = dulling * metal::mix(0.125F, stall.value * stall.value, seen.value);
        return held.raised(relief * ripple).with<&Surface_state::surface>(with<&metal_surface_properties::roughness>(held.surface, metal::mix(held.surface.roughness, 1.0F, worn)));
    };
    const auto sunken = [&] {
        const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F));
        return Crease_profile{rib_width, rib}(x - 0.5F * rib) * -sink;
    };
    const auto flash_at = [&](const Dual<2> from, const float odd) {
        const float scale = metal::max(gap, pixel);
        const Dual<2> ragged = sample_clouding(at, straying * scale, torn, branch(seed, 3U));
        return (gap > 0.0F ? mound(from, gap, pixel) * (flash * ragged) : Dual<2>()) + (coverage(-from, gap) * (1.0F - 2.0F * odd) + odd) * mismatch;
    };
    const auto parted = [&] {
        const Surface_location mold{at.point - float3(float2(seam_center), 0.0F), at.dx, at.dy};
        const Strand_guide line = straight_guide(mold, seam_turn);
        const auto aligned = [&] {
            const Dual<2> end = coverage(abs(line.along) - 0.5F * seam_length, 2.0F * gap);
            return flash_at(line.across, 0.0F) * end;
        };
        const auto repeated = [&] {
            const float index = metal::floor(line.across.value / parting);
            return flash_at(line.across - (index + 0.5F) * parting, float(int(index) & 1));
        };
        return seam_length > 0.0F ? aligned() : repeated();
    };
    const auto welded = [&] {
        const auto first = fronts.first.direction;
        const auto second = fronts.second.direction;
        const Dual<2> meeting = 0.5F * (1.0F - dot(first, second));
        const Dual<2> grade = length(second * (1.0F / fronts.second.rate) - first * (1.0F / fronts.first.rate));
        const Dual<2> difference = safe_div(fronts.second.time - fronts.first.time, grade);
        return mound(difference, weld_width, pixel) * (-weld_depth * meeting);
    };
    const Dual<2> shape = (rib * rib_width > 0.0F ? sunken() : Dual<2>()) + (parting > 0.0F || seam_length > 0.0F ? parted() : Dual<2>())
                          + (weld_width * weld_depth > 0.0F && metal::isfinite(fronts.second.time.value) ? welded() : Dual<2>());
    const Surface_state formed = (surge > 0.0F ? stalled() : held).raised(shape);
    const auto strained = [&] {
        const auto curvature = metric_relief(at, shape).curvature;
        const float mean = 0.5F * (curvature[0][0] + curvature[1][1]);
        const float spread = metal::length(float2(0.5F * (curvature[0][0] - curvature[1][1]), 0.5F * (curvature[0][1] + curvature[1][0])));
        const float strain = 0.5F * skin * (metal::abs(mean) + spread);
        const float share = whitening * (yield_strain > 0.0F ? smootherstep(yield_strain, 2.0F * yield_strain, strain) : float(strain > 0.0F));
        const auto host = formed.surface;
        const auto white = with<&metal_surface_properties::base, &metal_surface_properties::subsurface, &metal_surface_properties::transmission, &metal_surface_properties::haze>(
            host, float4(metal::sqrt(host.base.rgb), 1.0F), float4(metal::sqrt(host.base.rgb), 1.0F), float4(host.transmission.rgb, 0.0F), 1.0F);
        return formed.replaced(white, share, formed.constituent);
    };
    return skin * whitening > 0.0F ? strained() : formed;
}

// --- [ADDITIVE_MANUFACTURING]

inline auto material_printing::operator()(const Surface_state held) const -> Surface_state {
    const auto printed = [&] {
        const Strand_guide path = straight_guide(held.site, turn);
        const float pixel = held.site.footprint();
        const float seen = noise_visibility(pixel / layer);
        const auto offset = [&](const float line) {
            constexpr float unrelated = 8.0F;
            const Surface_location track{float3(path.along.value, unrelated * line * reach, 0.0F), float3(path.along.slope.x, 0.0F, 0.0F), float3(path.along.slope.y, 0.0F, 0.0F)};
            const Dual<2> strayed = wobble * reach > 0.0F ? undulation(track, float3(reach), branch(seed, 1U)) * wobble : Dual<2>();
            const auto dropped = [&] {
                const float start = scatter * normal_quantile(unit_draws(pcg(uint3(as_type<uint>(int(line)), seed, 2U))).x);
                const Dual<2> from = path.along - start - metal::rint((path.along.value - start) / loop) * loop;
                return mound(from, layer, pixel) * seam;
            };
            return seam * loop > 0.0F ? strayed + dropped() : strayed;
        };
        const auto extruded = [&] {
            const Dual<2> across = path.across / layer;
            const float line = metal::floor(across.value);
            const Dual<2> side = 2.0F * (across - line) - 1.0F;
            const float width = metal::length(across.slope);
            const Dual<2> share = width > 0.0F ? max(0.0F, abs(side) - 1.0F + width) * (0.5F / width) : Dual<2>();
            const float variance = width * width / 3.0F;
            const float spread = variance + 4.0F * (1.0F - width) * share.value * (1.0F - share.value);
            const Dual<2> swell = 1.0F - variance - squared(side) + 4.0F * width * squared(share) + hidden(side, 4.0F * spread);
            const Dual<2> own = offset(line);
            const Dual<2> shift = share.value > 0.0F ? mix(own, offset(line + metal::sign(side.value)), share) : own;
            return (swell * (0.5F * bulge * layer) + shift) * seen;
        };
        const float2 grade = path.across.slope;
        const float lost = 4.0F / 3.0F * bulge * bulge * (1.0F - seen * seen);
        return held.raised(seen > 0.0F ? extruded() : Dual<2>()).with<&Surface_state::surface>(roughened(held.surface, lost * float3(grade * grade, grade.x * grade.y), held.site));
    };
    return layer > 0.0F ? printed() : held;
}

// --- [CLOUDING]

inline auto material_clouding::operator()(const Surface_state held) const -> Surface_state {
    const auto risen = [&] {
        const float share = metal::saturate(cover * sample_clouding(held.site, patch, contrast, seed).value);
        const metal_surface_properties host = held.surface;
        const float bare = 1.0F - hiding;
        const auto covered = with<&metal_surface_properties::base, &metal_surface_properties::subsurface, &metal_surface_properties::transmission>(
            host, metal::mix(host.base, float4(float3(color), 1.0F), hiding), float4(host.subsurface.rgb, host.subsurface.a * bare), float4(host.transmission.rgb, host.transmission.a * bare));
        return held.replaced(with<&metal_surface_properties::roughness>(covered, roughness), share, held.constituent).with<&Surface_state::deposit>(metal::max(held.deposit, share * hiding));
    };
    return cover > 0.0F ? risen() : held;
}

// --- [LAYERING]

inline auto material_molded::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state formed = held >> body >> granules >> foam >> grain >> etching >> erosion >> bosses >> tread >> molding >> printing >> dents;
    const Surface_state scuffed =
        fold(Steps<material_scuff_kinds>(), formed, [&](const uint index, const Surface_state so) { return scuffs[index].strokes.density > 0.0F ? so >> scuffs[index] : so; });
    return fold(Steps<material_clouding_kinds>(), scuffed, [&](const uint index, const Surface_state so) { return so >> clouds[index]; });
}

#endif
