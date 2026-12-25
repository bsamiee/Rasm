#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/strands.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_condensation_grades = 10 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.1F) material_scratches {
    material_strands strokes;
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the strokes");
    float sweep PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Radius of the arcs a hand wipes, 0 for straight strokes");
    packed_float3 splinters COLOR("Color of crushed matter left in a stroke, linear Rec.709");
    float filling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the stroke that matter fills");
    STAGE
} material_scratches;

typedef struct ROLE(wear, 0.1F) material_fingerprints {
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.001F, 0.1F, "Width and length of a print") USUAL(0.014F, 0.022F);
    float ridge PARAMETER(parameter_unit_meter, 0.0001F, 0.005F, "Distance between ridges") USUAL(0.0004F, 0.0006F);
    float spacing PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places touched");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places that carry a print");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the fingers point in");
    float disorder PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn from that direction");
    float slide PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ridges smeared by a sliding finger");
    float core PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Distance of a loop's core from the middle of a print, over half its size") USUAL(0.05F, 0.2F);
    float stem PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Longest straight ridge inside a loop") USUAL(0.002F, 0.008F);
    float slant PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Lean of a loop's legs toward the side it opens to");
    float arch PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Bow of the ridges under the loop, over the width of a print");
    float arched PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place along the print up to which those ridges run, over half its length");
    float looped PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place from which the loop alone runs");
    float margin PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius over which contact fades at the outline");
    float strain PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Deviation of a ridge from its line where skin stretches") USUAL(0.0F, 0.0005F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of the pressure across a print and between prints");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the grease");
    packed_float3 color COLOR("Color of the grease, linear Rec.709");
    float hiding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light it stops");
    uint32_t seed MEANING("Draw of the hands");
    STAGE
} material_fingerprints;

typedef struct ROLE(wear, 0.1F) material_condensation {
    float largest PARAMETER(parameter_unit_meter, 0.00001F, 0.05F, "Diameter of the largest drops") USUAL(0.001F, 0.008F);
    uint32_t grades PARAMETER(parameter_unit_one, 1, material_condensation_grades, "Halvings from the largest drops to the finest");
    float coverage PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the free face drops of one size cover, each size filling the gaps larger ones left") USUAL(0.2F, 0.6F);
    float contact PARAMETER(parameter_unit_radian, 0.05F, 1.5F, "Angle a drop meets the face at, small on a clean one") USUAL(0.5F, 1.4F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of an outline over its radius");
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Index of refraction of the liquid, 1.333 for water");
    float fall PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction drops run in");
    float runs PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between drops that ran, 0 for none");
    float run_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places where one ran");
    float run_length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Longest run");
    float tail PARAMETER(parameter_unit_one, 1.0F, 10.0F, "Length of the half a running drop trails over the half it leads with") USUAL(1.0F, 3.0F);
    float meander PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Steepest slope of a run against that direction") USUAL(0.0F, 0.4F);
    packed_float3 lime COLOR("Color of what the drops leave, linear Rec.709");
    float dried PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the liquid that dried and left a ring at the foot of each drop, 0 for a wet face");
    float tide PARAMETER(parameter_unit_meter, 0.000001F, 0.01F, "Height of a drop below which its lime settled") USUAL(0.00002F, 0.0005F);
    float crust PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Thickness of that ring") USUAL(0.000001F, 0.00003F);
    uint32_t seed MEANING("Draw of the drops");
    STAGE
} material_condensation;

typedef struct ROLE(wear, 0.3F) material_dust {
    packed_float3 color COLOR("Color of the dust, linear Rec.709");
    float hiding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of an open level face it hides");
    packed_float3 up PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction away from the pull of gravity, out of the face for a floor and along it for a wall");
    float settling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Dust clings everywhere alike at 0 and lies on what faces up into open sky at 1");
    float gathering PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Extra dust a hollow or a corner keeps, as the logarithm of its load");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the hollows that keep it") USUAL(0.001F, 0.05F);
    float grain PARAMETER(parameter_unit_meter, 0.000001F, 0.01F, "Breadth of the coarsest specks") USUAL(0.0001F, 0.001F);
    float specks PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dust gathered in specks, the rest too fine to tell apart");
    float clouding PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Spread of the logarithm of the dust between places");
    float cloud PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Size of a dusty place");
    material_strands lint;
    uint32_t seed MEANING("Draw of the dust");
    STAGE
} material_dust;

#ifdef __METAL_VERSION__

#include "../structure/relief.h"
#include "../../shading/strewing.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COVERS]

static inline auto matte(const metal_surface_properties surface, const float roughness) -> metal_surface_properties { return with<&metal_surface_properties::roughness>(surface, roughness); }

static inline auto beneath(const metal_surface_properties host, const float3 color) -> metal_surface_properties {
    return with<&metal_surface_properties::base, &metal_surface_properties::conductor, &metal_surface_properties::transmission, &metal_surface_properties::subsurface>(host, float4(color, 1.0F), float4(host.conductor.rgb, 0.0F), float4(host.transmission.rgb, 0.0F), float4(host.subsurface.rgb, 0.0F));
}

static inline auto overlaid(const metal_surface_properties bed, const float3 passed, const float index, const float roughness, const float depth) -> metal_surface_properties {
    const float4 seen(passed * metal::mix(float3(1.0F), bed.coat.rgb, bed.coat.a), 1.0F);
    return with<&metal_surface_properties::coat, &metal_surface_properties::coat_ior, &metal_surface_properties::coat_roughness, &metal_surface_properties::coat_anisotropy, &metal_surface_properties::coat_darkening, &metal_surface_properties::coat_thickness>(bed, seen, index, roughness, float2(0.0F), 1.0F, depth);
}

static inline auto grown_over(const Surface_state held, const Dual<2> rise) -> Surface_state {
    const float thickness = held.surface.thickness;
    return held.with<&Surface_state::surface>(with<&metal_surface_properties::thickness>(held.surface, metal::max(thickness + rise.value, 0.0F) * float(thickness > 0.0F))).raised(rise);
}

// --- [STAGES]

inline auto material_scratches::operator()(const Surface_state held) const -> Surface_state {
    const Strand_sample cut = strokes(sweep > 0.0F ? swept_guide(held.site, direction, sweep) : straight_guide(held.site, direction));
    const auto worn = held.with<&Surface_state::surface>(roughened(held.surface, cut.spread, held.site)).raised(cut.height);
    return worn.replaced(beneath(worn.surface, float3(splinters)), filling * cut.coverage(), held.constituent);
}

inline auto material_fingerprints::operator()(const Surface_state held) const -> Surface_state {
    const float2 half_size = 0.5F * float2(extent);
    const float pixel = held.site.footprint();
    const float4 skin = wander(held.site.point, extent.x, brownian, 1.0F, pixel, branch(seed, 1U)).standard();
    const float shown = noise_visibility(2.0F * pixel / ridge) * (1.0F - slide * normal_survival(skin.z));
    const auto touched = [&](const float over, const Strewn<2> place) {
        const auto finger = rotation(-direction - disorder * (2.0F * place.draw.x - 1.0F)) * place.local;
        const float2 at = place.radius * float2(finger[1].value, finger[0].value) + strain * skin.xy;
        const float2 spot = at / half_size;
        const float hand = metal::copysign(1.0F, place.draw.y - 0.5F);
        const float2 hung = at - core * half_size * float2(hand, 1.0F);
        const float straight = 0.5F * stem * place.draw.z;
        const float loops = metal::length(float2(hung.x + hand * metal::tan(slant) * metal::max(-hung.y, 0.0F), metal::max(metal::abs(hung.y + straight) - straight, 0.0F)));
        const float arches = half_size.y - half_size.x * (spot.y + arch * spot.x * spot.x);
        const float phase = metal::mix(arches, loops, smootherstep(arched, looped, spot.y)) / ridge;
        const float pressure = metal::saturate(1.0F - unevenness * (2.0F * place.draw.w - skin.w)) * smootherstep(0.0F, margin, 1.0F - metal::length(spot));
        return metal::max(over, pressure * metal::saturate(0.5F + shown * (metal::cos(math_tau * phase) + unevenness * skin.z)));
    };
    const auto pressed = strewn<2>(Strewing{.size = extent.y + 2.0F * farthest_deviation * strain, .spacing = spacing * metal::rsqrt(metal::max(share, FLT_EPSILON))}, held.site, seed, 0.0F, touched, [&](const float over, const float drawn, const Strewn_level sieve) {
        return metal::max(over, drawn * sieve.seen + 0.5F * (1.0F - unevenness) * sieve.covered().value);
    });
    const auto grease = matte(held.surface, metal::max(roughness, held.surface.roughness));
    return held.replaced(grease, pressed, held.constituent).replaced(beneath(grease, float3(color)), hiding * pressed, held.constituent);
}

inline auto material_condensation::operator()(const Surface_state held) const -> Surface_state {
    struct Drops {
        Dual<2> rise;
        float taken = 0.0F;
        float hidden = 0.0F;

        auto over(const Drops below) const -> Drops {
            const float open = 1.0F - taken;
            return {max(rise, below.rise * open), 1.0F - open * (1.0F - below.taken), hidden + open * below.hidden};
        }
    };

    const Surface_location at = held.site;
    const float pixel = at.footprint();
    const float2 cap(1.0F / metal::tan(contact), 1.0F / metal::sin(contact));
    const auto resting = [&](const Dual<2> radius, const float base) {
        return radius.value < 1.0F ? Drops{(sqrt(cap.y * cap.y - radius * radius) - cap.x) * base, ::coverage(radius - 1.0F).value} : Drops{};
    };
    const auto trailed = [&] {
        const float2 downward = bearing(fall);
        const Dual<2> down = plane_axis(at, downward);
        const Dual<2> aside = plane_axis(at, float2(-downward.y, downward.x));
        const float width = 0.5F * largest;
        const float bend = 0.5F * runs;
        return fold(Steps<3U>(), Drops{}, [&](const uint index, const Drops over) {
            const float site = metal::floor(aside.value / runs) + float(index) - 1.0F;
            const float4 draw = drawn(int4(int(site), 0, 0, 5), seed);
            const Dual<2> stray = gradient_noise(branch(seed, 2U))(Place<2, 2>{{{{down * (1.0F / bend), site + 0.5F}}}, metal::float2x2(0.0F), int2(0), 0U, 0U});
            const Dual<2> across = aside - stray * (meander * bend) - (site + draw.x) * runs;
            const Dual<2> place = down * (0.5F / run_length) - draw.y;
            const Dual<2> beyond = (place - metal::floor(place.value) - 0.5F) * (2.0F * run_length);
            const bool behind = beyond.value < 0.0F;
            const float wiped = float(behind && beyond.value > -run_length * draw.z) * ::coverage(abs(across) - width).value;
            const Drops head = resting(length(across, beyond * (behind ? 1.0F / tail : 1.0F)) * (1.0F / width), width);
            return draw.w < run_share ? over.over(Drops{head.rise, metal::max(head.taken, wiped)}) : over;
        });
    };
    const float stretch = 1.0F + farthest_deviation * unevenness;
    const float2 strayed = unevenness * wander(at.point, largest, brownian, 1.0F, pixel, branch(seed, 1U)).standard().xy;
    const float steepness = -metal::log(metal::cos(contact)) * cap.y * cap.y - 0.5F;
    const float crowd = -metal::log(metal::max(1.0F - coverage, FLT_EPSILON)) * stretch * stretch * float(grades);
    const auto grown = [&](const Drops over, const Strewn<2> place) { return over.over(resting(length(place.local[0] * stretch + strayed.x, place.local[1] * stretch + strayed.y), place.radius / stretch)); };
    const Drops still = strewn<2>(Strewing{.share = crowd, .size = largest, .least = 0.5F, .levels = grades}, at, branch(seed, 3U), Drops{}, grown, [&](const Drops over, const Drops drawn_drops, const Strewn_level sieve) {
        const float lost = coverage * (1.0F - sieve.seen);
        return over.over(Drops{drawn_drops.rise * sieve.seen, 1.0F - (1.0F - drawn_drops.taken * sieve.seen) * (1.0F - lost), coverage * sieve.hidden() * steepness});
    });
    const Drops wet = (runs > 0.0F && run_length > 0.0F ? trailed() : Drops{}).over(still);
    const auto misted = roughened(held.surface, wet.hidden * float3(metal::length_squared(at.dx), metal::length_squared(at.dy), 0.0F), at);
    const float left = 1.0F - dried;
    const float covered = left * float(wet.rise.value > 0.0F) * ::coverage(-wet.rise).value;
    const Surface_state damp = held.with<&Surface_state::surface, &Surface_state::coat, &Surface_state::moisture>(phase_mixed(phase_mixed(held.surface, misted, left), overlaid(held.surface, float3(1.0F), ior, 0.0F, wet.rise.value), covered), held.coat + wet.rise * left, metal::max(held.moisture, wet.taken * left));
    const auto spotted = [&] {
        const float foot = metal::min(4.0F * tide * cap.x / largest, 1.0F);
        const Dual<2> ring = mix(Dual<2>(foot), exp(max(wet.rise, 0.0F) * (-1.0F / tide)), noise_visibility(pixel / largest)) * (dried * wet.taken);
        return damp.replaced(with<&metal_surface_properties::diffuse_roughness>(dielectric_surface(float3(lime), 1.0F), 1.0F), ring, held.constituent).raised(ring * crust).with<&Surface_state::deposit>(metal::max(held.deposit, ring.value));
    };
    return dried * tide > 0.0F ? spotted() : damp;
}

inline auto material_dust::operator()(const Surface_state held) const -> Surface_state {
    const float pixel = held.site.footprint();
    const auto [slope, convexity] = held.shape(reach);
    const float facing = metal::saturate(metal::dot(metal::normalize(float3(-slope, 1.0F)), float3(up)));
    const float fallen = metal::mix(1.0F, facing * held.surroundings.sky.w, settling);
    const float kept = gathering * metal::saturate(metal::max(-convexity.y, 0.0F) * reach + metal::exp(safe_div(held.edge.value, reach, -INFINITY)));
    const float load = -metal::log(metal::max(1.0F - hiding, FLT_EPSILON)) * fallen * metal::exp(kept) * uneven(held.site.point, cloud, brownian, clouding, pixel, branch(seed, 1U)) + safe_div(held.surroundings.loose.value, grain);
    const auto speck = [&](const float clear, const Strewn<2> place) {
        const auto lying = rotation(math_tau * place.draw.z) * place.local;
        return clear * (1.0F - coverage(length(lying[0], lying[1] * (1.0F + place.draw.y)) - 1.0F).value);
    };
    const float bare = strewn<2>(Strewing{.share = specks * load / M_LN2_F, .size = grain, .least = 0.0F}, held.site, branch(seed, 2U), 1.0F, speck, [](const float clear, const float drawn_clear, const Strewn_level sieve) {
        return clear * metal::mix(metal::exp(-M_LN2_F * sieve.share), drawn_clear, sieve.seen);
    });
    const Strand_sample hairs = lint.density > 0.0F ? lint(straight_guide(held.site, 0.0F)) : empty_strands();
    const float open = metal::exp(-load * (1.0F - specks)) * bare * hairs.clear;
    return held.replaced(with<&metal_surface_properties::diffuse_roughness>(dielectric_surface(float3(color), 1.0F), 1.0F), 1.0F - open, held.constituent)
        .raised(hairs.height + held.surroundings.loose)
        .with<&Surface_state::deposit>(metal::max(held.deposit, 1.0F - open));
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_scratches material_scratches_keys = {
    .strokes = {.length = 0.03F, .length_spread = 2.0F, .width = 0.00004F, .width_spread = 1.6F, .depth = -0.000004F, .depth_spread = 1.6F, .curvature_spread = 6.0F, .orientation_spread = 1.1F, .density = 0.05F, .density_spread = 2.0F, .taper = 0.8F, .displaced = 0.3F, .seed = 1U},
    .splinters = {0.9F, 0.9F, 0.9F}, .filling = 0.55F
};

PRESET material_scratches material_scratches_wiping = {
    .strokes = {.length = 0.05F, .length_spread = 1.5F, .width = 0.000012F, .width_spread = 1.0F, .depth = -0.0000006F, .depth_spread = 1.0F, .curvature_spread = 1.0F, .orientation_spread = 0.12F, .density = 0.12F, .density_spread = 2.0F, .taper = 1.0F, .displaced = 0.2F, .seed = 2U},
    .direction = 0.4F,
    .sweep = 0.3F,
    .splinters = {0.9F, 0.9F, 0.9F}, .filling = 0.15F
};

PRESET material_fingerprints material_fingerprints_hand = {.extent = {0.015F, 0.021F}, .ridge = 0.00048F, .spacing = 0.034F, .share = 0.55F, .direction = 1.5708F, .disorder = 0.5F, .slide = 0.3F, .core = 0.12F, .stem = 0.005F, .slant = 0.245F, .arch = 0.35F, .arched = -0.75F, .looped = -0.35F, .margin = 0.24F, .strain = 0.0002F, .unevenness = 0.25F, .roughness = 0.42F, .color = {0.75F, 0.72F, 0.66F}, .hiding = 0.1F, .seed = 3U};

PRESET material_condensation material_condensation_cold_bottle = {.largest = 0.0042F, .grades = 6U, .coverage = 0.55F, .contact = 1.15F, .unevenness = 0.11F, .ior = 1.333F, .fall = 1.5708F, .runs = 0.045F, .run_share = 0.45F, .run_length = 0.12F, .tail = 1.7F, .meander = 0.2F, .seed = 4U};

PRESET material_condensation material_condensation_breath = {.largest = 0.0003F, .grades = 4U, .coverage = 0.55F, .contact = 0.8F, .unevenness = 0.08F, .ior = 1.333F, .fall = 1.5708F, .tail = 1.0F, .seed = 5U};

PRESET material_condensation material_condensation_rain = {.largest = 0.007F, .grades = 4U, .coverage = 0.2F, .contact = 0.95F, .unevenness = 0.15F, .ior = 1.333F, .fall = 1.5708F, .runs = 0.06F, .run_share = 0.35F, .run_length = 0.25F, .tail = 1.7F, .meander = 0.2F, .seed = 6U};

PRESET material_condensation material_condensation_water_spots = {.largest = 0.005F, .grades = 5U, .coverage = 0.3F, .contact = 0.7F, .unevenness = 0.16F, .ior = 1.333F, .fall = 1.5708F, .runs = 0.07F, .run_share = 0.3F, .run_length = 0.2F, .tail = 1.7F, .meander = 0.2F, .lime = {0.72F, 0.71F, 0.68F}, .dried = 1.0F, .tide = 0.00012F, .crust = 0.000006F, .seed = 9U};

PRESET material_dust material_dust_household = {
    .color = {0.33F, 0.29F, 0.25F}, .hiding = 0.14F,
    .up = {0.0F, 0.0F, 1.0F},
    .settling = 0.8F,
    .gathering = 1.6F,
    .reach = 0.004F,
    .grain = 0.00022F,
    .specks = 0.35F,
    .clouding = 0.7F,
    .cloud = 0.12F,
    .lint = {.length = 0.006F, .length_spread = 1.5F, .width = 0.00002F, .width_spread = 0.6F, .depth = 0.00001F, .curvature_spread = 300.0F, .orientation_spread = 3.1416F, .density = 0.005F, .density_spread = 2.0F, .seed = 7U},
    .seed = 8U
};
