#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../metals/sheet.h"
#include "../organic/hide.h"
#include "../stage.h"
#include "../weathering/handling.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_granule_colors = 3, material_scuff_kinds = 2, material_clouding_kinds = 2 };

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

typedef struct ROLE(finish, 0.2F) material_molding {
    packed_float2 gate PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Place the melt entered the mold");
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

#include "../structure/relief.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto clouded(const Surface_location at, const float patch, const float deviation, const uint seed) -> float {
    constexpr float finest = 0x1p-4F;
    return uneven(at.point, patch, brownian, deviation, metal::max(at.footprint(), finest * patch), seed);
}

static inline auto recolored(const metal_surface_properties surface, const float3 color) -> metal_surface_properties {
    return with<&metal_surface_properties::base, &metal_surface_properties::subsurface>(surface, float4(color, surface.base.a), float4(color, surface.subsurface.a));
}

// --- [BODY]

inline auto material_polymer::operator()(const Surface_state held) const -> Surface_state {
    const metal_surface_properties host = held.surface;
    const auto filled = with<&metal_surface_properties::base, &metal_surface_properties::conductor, &metal_surface_properties::subsurface, &metal_surface_properties::subsurface_radius>(host, float4(float3(color), 1.0F), float4(host.conductor.rgb, 0.0F), float4(float3(color), scattered), float4(float3(radius), 0.0F));
    const auto cleared = with<&metal_surface_properties::transmission, &metal_surface_properties::transmission_depth, &metal_surface_properties::scattering, &metal_surface_properties::dispersion>(filled, float4(float3(tint), clearness), depth, float4(float3(cloudiness), 0.0F), dispersion);
    return held.with<&Surface_state::surface>(with<&metal_surface_properties::ior, &metal_surface_properties::roughness, &metal_surface_properties::haze, &metal_surface_properties::haze_spread, &metal_surface_properties::diffuse_roughness>(cleared, ior, roughness, haze, haze_spread, diffuse_roughness));
}

inline auto material_granules::operator()(const Surface_state held) const -> Surface_state {
    const auto pressed = [&] {
        const Creased found = creased(bed, held.stock);
        const float4 draw = unit_draws(pcg(uint4(found.element, seed, 0U, 0U)));
        const float3 bare = held.surface.base.rgb;
        const metal::float2x4 picked = fold(Steps<material_granule_colors>(), metal::float2x4(float4(bare, draw.x), float4(bare, 0.0F)), [&](const uint index, const metal::float2x4 sum) {
            const material_granule kind = kinds[index];
            const float left = sum[0].w - kind.share;
            const float3 tone(kind.color);
            return metal::float2x4(float4(metal::select(sum[0].rgb, tone, bool3(sum[0].w >= 0.0F && left < 0.0F)), left), sum[1] + metal::min(kind.share, 1.0F - sum[1].w) * float4(tone - bare, 1.0F));
        });
        const float3 tone = metal::mix(picked[1].rgb, picked[0].rgb * lognormal(shade, normal_quantile(draw.y)), found.seen) * clouded(held.stock, patch, mottling, branch(seed, 1U));
        return held.raised(-found.depth).with<&Surface_state::surface, &Surface_state::pores, &Surface_state::edge, &Surface_state::element>(recolored(held.surface, metal::min(tone, 1.0F)), metal::max(held.pores, found.openness), max(held.edge, found.edge), found.element);
    };
    return bed.formed() ? pressed() : held;
}

inline auto material_foaming::operator()(const Surface_state held) const -> Surface_state {
    const auto opened = [&] {
        const Surface_location at = held.stock;
        const float pixel = at.footprint();
        const float lean = swirl > 0.0F ? M_PI_4_F * wander<2U>(at.point, swirl, brownian, 1.0F, pixel, branch(seed, 1U)).standard().x : 0.0F;
        const auto axes = rotation(turn + lean);
        const auto strayed = [&](const uint stream) { return irregularity > 0.0F ? undulation(at, float3(0.5F * size), branch(seed, stream)) * irregularity : Dual<2>(); };
        const Dual_vector<2, 2> stray{{{strayed(2U), strayed(3U)}}};
        const float swollen = 1.0F + farthest_deviation * irregularity;
        const float slimness = safe_div(metal::log(stretch), stretch - 1.0F, 1.0F) / (swollen * swollen);
        const float mean = depth * (1.0F - 0.5F * cut) * (1.0F + least) / (6.0F * stretch * swollen * swollen * swollen);
        const float power = 2.0F * depth * depth * (1.0F + 1.0F / stretch) * (1.0F - cut * (1.0F - cut / 3.0F));
        const auto deepest = [&](const Dual<2> above, const Strewn<2> pore) {
            const float aspect = metal::mix(1.0F, stretch, pore.draw.w);
            const float radius = pore.radius / swollen;
            const Dual<2> lengthwise = dot(pore.local, axes[0]) * swollen + stray[0];
            const Dual<2> crosswise = dot(pore.local, axes[1]) * (swollen * aspect) + stray[1];
            const Dual<2> squared_radius = lengthwise * lengthwise + crosswise * crosswise;
            const float kept = metal::select(1.0F, film, pore.draw.z * size < 2.0F * window * radius);
            return max(above, (1.0F - squared_radius * squared_radius) * (kept * depth * (1.0F - cut * pore.draw.y) * radius / aspect));
        };
        const auto joined = [&](const Dual<2> coarser, const Dual<2> drawn, const Strewn_level level) {
            const float taken = 1.0F - metal::exp(-level.share * slimness);
            const float closed = window * level.size / (size * swollen);
            const float level_sunk = level.share * mean * level.size * (1.0F - closed * (1.0F - film));
            const float level_power = power * taken * (1.0F - closed * (1.0F - film * film));
            return coarser + drawn * level.seen + Dual<2>(level_sunk * (1.0F - level.seen), 0.0F, metal::float2x2(0.0F), 0.0F, level_power * (1.0F - level.seen * level.seen) * pixel * pixel);
        };
        const Strewing law{.share = share / slimness, .size = size * swollen, .least = least, .ratio = ratio, .falloff = falloff, .levels = generations};
        const Dual<2> sunk = strewn<2>(law, at, branch(seed, 4U), Dual<2>(), deepest, joined) * (1.0F - skin);
        const float buried = metal::saturate(2.0F * sunk.value / (size * depth));
        const auto deepened = [&](const float3 color) { return metal::powr(metal::max(color, 0.0F), 1.0F + glow * buried); };
        const auto shaded = with<&metal_surface_properties::conductor>(recolored(held.surface, deepened(held.surface.base.rgb)), float4(deepened(held.surface.conductor.rgb), held.surface.conductor.a));
        return held.raised(-sunk).with<&Surface_state::surface, &Surface_state::pores>(shaded, metal::max(held.pores, buried));
    };
    return size * depth > 0.0F ? opened() : held;
}

// --- [MOLD]

inline auto material_erosion::operator()(const Surface_state held) const -> Surface_state {
    constexpr float mean_over_peak = 0.1524F;
    constexpr float exposed_power = 0.234F;
    const float roughness = 1.0E-7F * metal::exp10(grade / 20.0F);
    const float peak = roughness / mean_over_peak;
    const auto sparked = [&] {
        const Tooled_relief pebbled = struck({.share = 4.0F, .size = breadth * roughness, .least = 0.5F, .slope = -4.0F / (mean_over_peak * breadth), .spread = 0.3F, .softness = 0.1F * peak, .abundance = 1.0F, .grades = 2U}, held.stock, seed);
        return worked(held, {pebbled.height, pebbled.spread * exposed_power});
    };
    return grade * breadth > 0.0F ? sparked() : held;
}

inline auto material_etching::operator()(const Surface_state held) const -> Surface_state {
    const auto bitten = [&] {
        const float pixel = held.stock.footprint();
        const float seen = noise_visibility(pixel / pitch);
        const Dual<2> level = ruggedness(held.stock, float3(pitch), raggedness, seed) + normal_quantile(metal::clamp(share, FLT_EPSILON, 1.0F - FLT_EPSILON));
        const Dual<2> reached = coverage(-level, metal::length(level.slope) * undercut * depth / pixel);
        const float walls = 4.0F * share * (1.0F - share) * depth / (undercut * pitch);
        return held.raised(reached * (depth * seen) + Dual<2>(share * depth * (1.0F - seen), 0.0F, metal::float2x2(0.0F), 0.0F, walls * (1.0F - seen * seen) * pixel * pixel));
    };
    return share * depth > 0.0F ? bitten() : held;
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
    const Surface_location at = held.site;
    const float pixel = at.footprint();
    const auto stalled = [&] {
        const Dual<2> front = round_guide(at, float2(gate)).across * (1.0F / surge) + undulation(at, float3(straying * surge), branch(seed, 1U));
        const float strength = unit_draws(pcg(uint3(as_type<uint>(int(metal::rint(front.value))), seed, 2U))).x * noise_visibility(2.0F * pixel / surge);
        const Dual<2> stall = (cospi(front * 2.0F) * 0.5F + 0.5F) * strength;
        return held.raised(stall * ripple).with<&Surface_state::surface>(matte(held.surface, metal::mix(held.surface.roughness, 1.0F, dulling * stall.value * stall.value)));
    };
    const auto sunken = [&] {
        const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F));
        return mound(x - (metal::floor(x.value / rib) + 0.5F) * rib, rib_width, pixel) * -sink;
    };
    const auto parted = [&] {
        const Dual<2> y = plane_axis(at, float2(0.0F, 1.0F));
        const float line = metal::floor(y.value / parting);
        const Dual<2> from = y - (line + 0.5F) * parting;
        const float odd = float(int(line) & 1);
        const float ragged = clouded(at, straying * gap, torn, branch(seed, 3U));
        return mound(from, gap, pixel) * (flash * ragged) + (coverage(-from, gap) * (1.0F - 2.0F * odd) + odd) * mismatch;
    };
    return (surge * straying > 0.0F ? stalled() : held).raised((rib > 0.0F ? sunken() : Dual<2>()) + (parting > 0.0F ? parted() : Dual<2>()));
}

inline auto material_printing::operator()(const Surface_state held) const -> Surface_state {
    const auto printed = [&] {
        const Strand_guide path = straight_guide(held.site, turn);
        const float seen = noise_visibility(held.site.footprint() / layer);
        const Dual<2> across = path.across * (1.0F / layer);
        const float line = metal::floor(across.value);
        const auto swell = [](const float place) {
            const float side = 2.0F * metal::fract(place) - 1.0F;
            return 1.0F - side * side;
        };
        const auto dropped = [&] {
            const float start = scatter * normal_quantile(unit_draws(pcg(uint3(as_type<uint>(int(line)), seed, 2U))).x);
            const Dual<2> from = path.along - start - metal::rint((path.along.value - start) / loop) * loop;
            return mound(from, layer, held.site.footprint()) * seam;
        };
        constexpr float unrelated = 8.0F;
        const Surface_location track{float3(path.along.value, unrelated * line * reach, 0.0F), float3(path.along.slope.x, 0.0F, 0.0F), float3(path.along.slope.y, 0.0F, 0.0F)};
        const Dual<2> strayed = wobble * reach > 0.0F ? undulation(track, float3(reach), branch(seed, 1U)) * wobble : Dual<2>();
        const Dual<2> bead = swept(swell, across) * (0.5F * bulge * layer);
        const float2 grade = path.across.slope;
        const float lost = 4.0F / 3.0F * bulge * bulge * (1.0F - seen * seen);
        return held.raised((bead + strayed + (seam * loop > 0.0F ? dropped() : Dual<2>())) * seen).with<&Surface_state::surface>(roughened(held.surface, lost * float3(grade * grade, grade.x * grade.y), held.site));
    };
    return layer > 0.0F ? printed() : held;
}

// --- [WEAR]

inline auto material_clouding::operator()(const Surface_state held) const -> Surface_state {
    const auto risen = [&] {
        const float share = metal::saturate(cover * clouded(held.site, patch, contrast, seed));
        const metal_surface_properties host = held.surface;
        const float bare = 1.0F - hiding;
        const auto covered = with<&metal_surface_properties::base, &metal_surface_properties::subsurface, &metal_surface_properties::transmission>(
            host, metal::mix(host.base, float4(float3(color), 1.0F), hiding), float4(host.subsurface.rgb, host.subsurface.a * bare), float4(host.transmission.rgb, host.transmission.a * bare));
        return held.replaced(matte(covered, roughness), share, held.constituent).with<&Surface_state::deposit>(metal::max(held.deposit, share * hiding));
    };
    return cover > 0.0F ? risen() : held;
}

// --- [MOLDED]

inline auto material_molded::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state formed = held >> body >> granules >> foam >> grain >> etching >> erosion >> bosses >> tread >> molding >> printing >> dents;
    const Surface_state scuffed = fold(Steps<material_scuff_kinds>(), formed, [&](const uint index, const Surface_state so) { return scuffs[index].strokes.density > 0.0F ? so >> scuffs[index] : so; });
    return fold(Steps<material_clouding_kinds>(), scuffed, [&](const uint index, const Surface_state so) { return so >> clouds[index]; });
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [BODIES]

PRESET material_polymer material_polymer_abs_white = {.color = {0.55F, 0.56F, 0.55F}, .scattered = 0.4F, .radius = {0.0008F, 0.0006F, 0.0005F}, .ior = 1.53F, .roughness = 0.081F, .haze = 0.556F, .haze_spread = 0.134F};
PRESET material_polymer material_polymer_abs_black = {.color = {0.016F, 0.016F, 0.016F}, .ior = 1.53F, .roughness = 0.134F, .haze = 0.805F, .haze_spread = 0.174F};
PRESET material_polymer material_polymer_polypropylene = {.color = {0.03F, 0.03F, 0.032F}, .ior = 1.49F, .roughness = 0.173F, .haze = 0.893F, .haze_spread = 0.199F};
PRESET material_polymer material_polymer_polylactide = {.color = {0.10F, 0.24F, 0.42F}, .scattered = 0.5F, .radius = {0.0004F, 0.0006F, 0.0009F}, .ior = 1.46F, .roughness = 0.081F, .haze = 0.625F, .haze_spread = 0.174F};
PRESET material_polymer material_polymer_nylon = {.color = {0.201F, 0.213F, 0.195F}, .scattered = 0.4F, .radius = {0.0008F, 0.0007F, 0.0006F}, .ior = 1.53F, .roughness = 0.104F, .haze = 0.994F, .haze_spread = 0.229F};
PRESET material_polymer material_polymer_vinyl = {.color = {0.032F, 0.035F, 0.04F}, .ior = 1.54F, .roughness = 0.134F, .haze = 0.915F, .haze_spread = 0.148F};
PRESET material_polymer material_polymer_acrylic = {.color = {0.8F, 0.8F, 0.8F}, .tint = {1.0F, 1.0F, 1.0F}, .clearness = 1.0F, .dispersion = 0.01724F, .ior = 1.4906F, .roughness = 0.02F};
PRESET material_polymer material_polymer_polycarbonate = {.color = {0.8F, 0.8F, 0.8F}, .tint = {0.9112F, 0.9189F, 0.9067F}, .clearness = 1.0F, .depth = 0.01F, .dispersion = 0.03584F, .ior = 1.5902F, .roughness = 0.02F};
PRESET material_polymer material_polymer_polystyrene_clear = {.color = {0.8F, 0.8F, 0.8F}, .tint = {0.8864F, 0.8746F, 0.8337F}, .clearness = 1.0F, .depth = 0.01F, .dispersion = 0.03195F, .ior = 1.5892F, .roughness = 0.02F};
PRESET material_polymer material_polymer_polystyrene = {.color = {0.71F, 0.732F, 0.731F}, .scattered = 0.8F, .radius = {0.002F, 0.002F, 0.002F}, .ior = 1.5892F, .roughness = 0.48F};
PRESET material_polymer material_polymer_silicone = {.color = {0.72F, 0.71F, 0.68F}, .scattered = 0.9F, .radius = {0.004F, 0.0032F, 0.0026F}, .tint = {0.88F, 0.87F, 0.82F}, .clearness = 0.25F, .cloudiness = {0.5F, 0.5F, 0.5F}, .depth = 0.004F, .ior = 1.41F, .roughness = 0.42F};
PRESET material_polymer material_polymer_polyethylene = {.color = {0.541F, 0.516F, 0.53F}, .scattered = 0.6F, .radius = {0.0015F, 0.0013F, 0.0012F}, .ior = 1.51F, .roughness = 0.33F};
PRESET material_polymer material_polymer_polyethylene_black = {.color = {0.016F, 0.016F, 0.016F}, .ior = 1.51F, .roughness = 0.173F, .haze = 0.893F, .haze_spread = 0.199F};
PRESET material_polymer material_polymer_natural_rubber = {.color = {0.0633F, 0.0622F, 0.0596F}, .ior = 1.52F, .roughness = 0.366F, .haze = 0.808F, .haze_spread = 0.551F};
PRESET material_polymer material_polymer_styrene_butadiene = {.color = {0.012F, 0.013F, 0.014F}, .ior = 1.52F, .roughness = 0.366F, .haze = 0.808F, .haze_spread = 0.551F};
PRESET material_polymer material_polymer_epdm_red = {.color = {0.135F, 0.044F, 0.028F}, .ior = 1.47F, .roughness = 0.433F, .haze = 0.919F, .haze_spread = 0.397F};
PRESET material_polymer material_polymer_polyurethane = {.color = {0.72F, 0.62F, 0.36F}, .scattered = 0.6F, .radius = {0.002F, 0.0016F, 0.001F}, .ior = 1.5F, .roughness = 0.778F, .haze = 0.976F, .haze_spread = 1.0F};
PRESET material_polymer material_polymer_cellulose = {.color = {0.55F, 0.34F, 0.03F}, .scattered = 0.6F, .radius = {0.002F, 0.0015F, 0.0007F}, .ior = 1.4701F, .roughness = 0.8F};

// --- [MOLDS]

PRESET material_erosion material_erosion_vdi_12 = {.grade = 12.0F, .breadth = 35.0F};
PRESET material_erosion material_erosion_vdi_18 = {.grade = 18.0F, .breadth = 35.0F};
PRESET material_erosion material_erosion_vdi_24 = {.grade = 24.0F, .breadth = 35.0F};
PRESET material_erosion material_erosion_vdi_30 = {.grade = 30.0F, .breadth = 35.0F};
PRESET material_erosion material_erosion_vdi_36 = {.grade = 36.0F, .breadth = 35.0F};
PRESET material_erosion material_erosion_vdi_45 = {.grade = 45.0F, .breadth = 35.0F};
PRESET material_erosion material_erosion_sintered = {.grade = 40.0F, .breadth = 14.0F};

PRESET material_etching material_etching_stipple = {.pitch = 0.0009F, .raggedness = 0.35F, .share = 0.55F, .depth = 0.00004F, .undercut = 2.0F, .seed = 1U};

PRESET material_section material_section_pit = {.corners = {{-1.1F, -1.0F, 1.2F}, {0.0F, 0.0F, 0.2F}}, .count = 2U};
PRESET material_section material_section_dome = {.corners = {{-0.55F, 1.0F, 0.6F}, {0.0F, 0.0F, 0.08F}}, .count = 2U};

PRESET material_bosses material_bosses_dimples = {.shapes = {.section = material_section_pit, .gauge = 0.00035F, .pitch = {0.0025F, 0.0022F}, .extent = {0.001F, 0.001F}, .corner = 0.0005F, .stagger = 0.5F, .traffic = 1.0F, .sides = 4U, .bars = 1U, .seed = 1U}};
PRESET material_bosses material_bosses_studs = {
    .shapes = {.section = material_section_lug, .gauge = 0.0022F, .pitch = {0.097F, 0.056F}, .extent = {0.044F, 0.044F}, .corner = 0.022F, .stagger = 0.5F, .tolerance = 0.0003F, .worn = 0.0002F, .traffic = 1.2F, .sides = 4U, .bars = 1U, .seed = 2U},
    .failing = 0.05F, .slump = 0.9F
};
PRESET material_bosses material_bosses_bubbles = {
    .shapes = {.section = material_section_dome, .gauge = 0.0035F, .pitch = {0.0112F, 0.0091F}, .extent = {0.01F, 0.01F}, .corner = 0.005F, .stagger = 0.5F, .traffic = 1.0F, .sides = 4U, .bars = 1U, .seed = 3U},
    .failing = 1.0F, .slump = 1.0F, .crumple = 0.006F
};

PRESET material_tread material_tread_zigzag = {.width = {0.004F, 0.011F}, .notch = 0.006F, .notch_length = 0.005F, .pitch = 0.0535F, .period = 0.102F, .swing = 0.0085F, .depth = 0.007F, .draft = 0.0008F};
PRESET material_tread material_tread_folds = {.width = {0.0006F, 0.0006F}, .pitch = 0.0273F, .period = 1.0F, .depth = 0.0012F, .draft = 0.0016F};

PRESET material_molding material_molding_pinpoint_gate = {.gate = {-0.05F, 0.04F}, .surge = 0.012F, .dulling = 0.05F, .ripple = 0.0000008F, .rib = 0.06F, .rib_width = 0.0035F, .sink = 0.00002F, .straying = 8.0F, .seed = 1U};
PRESET material_molding material_molding_split = {.parting = 0.12F, .flash = 0.00025F, .torn = 0.5F, .straying = 8.0F, .mismatch = 0.00006F, .gap = 0.0002F, .seed = 2U};

PRESET material_printing material_printing_extruded = {.layer = 0.0002F, .bulge = 0.35F, .wobble = 0.000012F, .reach = 0.012F, .seam = 0.0001F, .loop = 0.18F, .scatter = 0.0006F, .seed = 1U};
PRESET material_printing material_printing_raster = {.layer = 0.00042F, .bulge = 0.12F, .wobble = 0.000006F, .reach = 0.02F, .turn = 0.7854F, .seed = 2U};
PRESET material_printing material_printing_resin = {.layer = 0.00005F, .bulge = 0.12F, .wobble = 0.000001F, .reach = 0.02F, .seed = 3U};

// --- [FILLINGS]

PRESET material_granules material_granules_sports_floor = {
    .bed = {.lines = {.walls = material_fracture_walls_grain, .across = 0.034F, .along = 0.048F, .turn = 0.8F, .spread = 0.8F, .share = 1.0F, .aperture = 0.0014F, .aperture_spread = 0.5F, .scaling = 0.1F, .divisions = 7U, .division = 0.95F, .healing = 1.0F, .seed = 1U}, .steepness = 1.1F, .fullness = 1.6F, .ending = 1.0F, .shortest = 0.7F},
    .kinds = {{.color = {0.20F, 0.06F, 0.038F}, .share = 0.2F}, {.color = {0.085F, 0.028F, 0.019F}, .share = 0.15F}, {.color = {0.016F, 0.015F, 0.015F}, .share = 0.07F}}, .shade = 0.15F, .mottling = 0.12F, .patch = 0.25F, .seed = 1U
};
PRESET material_granules material_granules_expanded_beads = {
    .bed = {.lines = {.across = 0.036F, .along = 0.05F, .turn = 0.8F, .spread = 0.6F, .share = 0.97F, .aperture = 0.0008F, .aperture_spread = 0.6F, .scaling = 0.1F, .divisions = 7U, .division = 1.0F, .healing = 1.0F, .seed = 2U}, .steepness = 0.35F, .fullness = 1.1F, .ending = 0.5F, .shortest = 0.7F},
    .shade = 0.02F, .mottling = 0.02F, .patch = 0.3F, .seed = 2U
};

PRESET material_foaming material_foaming_flexible_slab = {.size = 0.0012F, .least = 0.4F, .share = 3.0F, .generations = 2U, .ratio = 0.6F, .falloff = 1.0F, .depth = 1.2F, .cut = 0.6F, .window = 0.15F, .film = 0.3F, .stretch = 1.4F, .irregularity = 0.1F, .glow = 1.0F, .seed = 1U};
PRESET material_foaming material_foaming_cellulose_sponge = {.size = 0.0045F, .least = 0.3F, .share = 0.6F, .generations = 3U, .ratio = 0.2F, .falloff = 1.5F, .depth = 2.2F, .cut = 0.6F, .window = 0.75F, .film = 0.2F, .stretch = 4.0F, .irregularity = 0.2F, .turn = 1.3F, .swirl = 0.04F, .glow = 1.6F, .seed = 2U};
PRESET material_foaming material_foaming_closed_cell_metal = {.size = 0.006F, .least = 0.5F, .share = 4.0F, .generations = 4U, .ratio = 0.6F, .falloff = 1.0F, .depth = 0.8F, .cut = 0.35F, .stretch = 1.3F, .irregularity = 0.2F, .swirl = 0.03F, .glow = 1.4F, .seed = 4U};
PRESET material_foaming material_foaming_bead_voids = {.size = 0.0018F, .least = 0.3F, .share = 0.03F, .generations = 1U, .ratio = 0.5F, .falloff = 1.0F, .depth = 1.4F, .cut = 0.7F, .stretch = 2.0F, .irregularity = 0.2F, .swirl = 0.01F, .seed = 3U};

// --- [WEAR]

PRESET material_dents material_dents_handling = {.share = 0.012F, .size = 0.035F, .least = 0.15F, .depth = 0.05F, .spread = 0.8F, .seed = 1U};

PRESET material_scratches material_scratches_nicks = {
    .strokes = {.length = 0.006F, .length_spread = 0.9F, .width = 0.00008F, .width_spread = 1.6F, .depth = -0.000005F, .depth_spread = 1.6F, .curvature_spread = 90.0F, .orientation_spread = 3.1416F, .density = 0.0008F, .density_spread = 1.0F, .taper = 0.8F, .displaced = 0.4F, .seed = 1U},
    .splinters = {0.6F, 0.6F, 0.6F}, .filling = 0.2F
};
PRESET material_scratches material_scratches_hairlines = {
    .strokes = {.length = 0.012F, .length_spread = 0.8F, .width = 0.000016F, .width_spread = 1.0F, .depth = -0.0000009F, .depth_spread = 1.0F, .curvature_spread = 8.0F, .orientation_spread = 0.08F, .density = 0.004F, .density_spread = 4.0F, .taper = 1.0F, .displaced = 0.3F, .seed = 2U},
    .direction = 0.9F
};

PRESET material_clouding material_clouding_rubbed = {.color = {0.6F, 0.6F, 0.6F}, .hiding = 0.04F, .roughness = 0.38F, .cover = 0.35F, .patch = 0.035F, .contrast = 0.8F, .seed = 1U};
PRESET material_clouding material_clouding_wax = {.color = {0.30F, 0.29F, 0.26F}, .hiding = 0.6F, .roughness = 0.75F, .cover = 0.05F, .patch = 0.08F, .contrast = 1.0F, .seed = 2U};
PRESET material_clouding material_clouding_sulfur = {.color = {0.42F, 0.39F, 0.25F}, .hiding = 0.7F, .roughness = 0.9F, .cover = 0.05F, .patch = 0.1F, .contrast = 1.0F, .seed = 3U};

// --- [PARTS]

PRESET material_molded material_molded_abs_gloss = {.body = material_polymer_abs_white, .molding = material_molding_pinpoint_gate};
PRESET material_molded material_molded_abs_worn = {.body = material_polymer_abs_white, .erosion = material_erosion_vdi_12, .scuffs = {material_scratches_nicks, material_scratches_hairlines}, .clouds = {material_clouding_rubbed}};
PRESET material_molded material_molded_abs_eroded = {.body = material_polymer_abs_black, .erosion = material_erosion_vdi_30};
PRESET material_molded material_molded_polypropylene_etched = {.body = material_polymer_polypropylene, .etching = material_etching_stipple, .erosion = material_erosion_vdi_24};
PRESET material_molded material_molded_polypropylene_haircell = {.body = material_polymer_polypropylene, .grain = material_emboss_haircell, .erosion = material_erosion_vdi_18};
PRESET material_molded material_molded_vinyl_leather_grain = {.body = material_polymer_vinyl, .grain = {.creases = material_creases_pebble}, .erosion = material_erosion_vdi_18};
PRESET material_molded material_molded_acrylic_clear = {.body = material_polymer_acrylic};
PRESET material_molded material_molded_polycarbonate_frosted = {.body = material_polymer_polycarbonate, .erosion = material_erosion_vdi_30};
PRESET material_molded material_molded_silicone = {.body = material_polymer_silicone, .erosion = material_erosion_vdi_18, .molding = material_molding_split};
PRESET material_molded material_molded_polyethylene_dimpled = {.body = material_polymer_polyethylene_black, .erosion = material_erosion_vdi_18, .bosses = material_bosses_dimples};
PRESET material_molded material_molded_bubble_wrap = {.body = material_polymer_polyethylene, .bosses = material_bosses_bubbles, .tread = material_tread_folds};
PRESET material_molded material_molded_printed = {.body = material_polymer_polylactide, .printing = material_printing_extruded};
PRESET material_molded material_molded_nylon_sintered = {.body = material_polymer_nylon, .erosion = material_erosion_sintered};
PRESET material_molded material_molded_rubber = {.body = material_polymer_natural_rubber, .erosion = material_erosion_vdi_24, .clouds = {material_clouding_wax}};
PRESET material_molded material_molded_rubber_studded = {.body = material_polymer_natural_rubber, .erosion = material_erosion_vdi_36, .bosses = material_bosses_studs, .clouds = {material_clouding_wax}};
PRESET material_molded material_molded_tire = {.body = material_polymer_styrene_butadiene, .erosion = material_erosion_vdi_30, .tread = material_tread_zigzag, .clouds = {material_clouding_wax}};
PRESET material_molded material_molded_epdm_granules = {.body = material_polymer_epdm_red, .granules = material_granules_sports_floor, .erosion = material_erosion_vdi_36};
PRESET material_molded material_molded_polystyrene_beads = {.body = material_polymer_polystyrene, .granules = material_granules_expanded_beads, .foam = material_foaming_bead_voids, .erosion = material_erosion_vdi_24, .dents = material_dents_handling};
PRESET material_molded material_molded_polyurethane_foam = {.body = material_polymer_polyurethane, .foam = material_foaming_flexible_slab};
PRESET material_molded material_molded_sponge = {.body = material_polymer_cellulose, .foam = material_foaming_cellulose_sponge, .erosion = material_erosion_vdi_45};
