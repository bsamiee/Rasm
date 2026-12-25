#pragma once

#include "../stage.h"
#include "../structure/fractures.h"
#include "../structure/strands.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_condensation_grades = 10 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_scratches {
    material_strands strokes;
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the strokes");
    float sweep PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Radius of the arcs a hand wipes, 0 for straight strokes");
    simd_float4 splinters MEANING("Color of crushed matter left in a stroke, linear Rec.709, and the share of the stroke it fills");
    STAGE
} material_scratches;

typedef struct material_fingerprints {
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.001F, 0.1F, "Width and length of a print") USUAL(0.014F, 0.022F);
    float ridge PARAMETER(parameter_unit_meter, 0.0001F, 0.005F, "Distance between ridges") USUAL(0.0004F, 0.0006F);
    float spacing PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between places touched");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places that carry a print");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the fingers point in");
    float disorder PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn from that direction");
    float slide PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ridges smeared by a sliding finger");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the grease");
    simd_float4 color MEANING("Color of the grease, linear Rec.709, and the share of the light it stops");
    uint32_t seed MEANING("Draw of the hands");
    STAGE
} material_fingerprints;

typedef struct material_condensation {
    float largest PARAMETER(parameter_unit_meter, 0.00001F, 0.05F, "Diameter of the largest drops") USUAL(0.001F, 0.008F);
    uint32_t grades PARAMETER(parameter_unit_one, 1, material_condensation_grades, "Halvings from the largest drops to the finest");
    float coverage PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of each place for a drop that holds one") USUAL(0.5F, 1.0F);
    float contact PARAMETER(parameter_unit_radian, 0.05F, 1.5F, "Angle a drop meets the face at, small on a clean one") USUAL(0.5F, 1.4F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Wander of an outline over its radius");
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Index of refraction of the liquid, 1.333 for water");
    float fall PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction drops run in");
    float runs PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between drops that ran, 0 for none");
    float run_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places where one ran");
    float run_length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Longest run");
    float meander PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Steepest slope of a run against that direction") USUAL(0.0F, 0.4F);
    uint32_t seed MEANING("Draw of the drops");
    STAGE
} material_condensation;

typedef struct material_dust {
    simd_float4 color MEANING("Color of the dust, linear Rec.709, and the share of an open level face it hides");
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

#include "../../shading/gradient_noise.h"

struct Scattered_place {
    Dual<2> across;
    Dual<2> along;
    float4 draw;
    float4 form;

    auto turned(const float angle) const -> Scattered_place {
        const float2 heading = bearing(angle);
        return {across * heading.x + along * heading.y, along * heading.x - across * heading.y, draw, form};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACES]

template <uint Most, typename State, typename Step>
static inline auto strewn(const Surface_location at, const float cell, const Steps<Most> layers, const uint seed, const State initial, const Step step) -> State {
    const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F));
    const Dual<2> y = plane_axis(at, float2(0.0F, 1.0F));
    return fold(Steps<4U * Most>(4U * layers.count), initial, [&](const uint index, const State held) {
        const int layer = int(index / 4U);
        const float2 shift = drawn(int4(0, 0, layer, 1), seed).xy;
        const float2 corner = metal::floor(float2(x.value, y.value) / cell + shift - 0.5F) + float2(index & 1U, (index >> 1U) & 1U);
        const float4 draw = drawn(int4(int2(corner), layer, 2), seed);
        const float2 center = (corner + draw.xy - shift) * cell;
        return step(Scattered_place{x - center.x, y - center.y, draw, drawn(int4(int2(corner), layer, 3), seed)}, held);
    });
}

static inline auto uneven(const float3 at, const float size, const float hurst, const float deviation, const float blur, const uint seed) -> float {
    const auto gathered = [&] {
        const float kept = metal::exp2(-2.0F * metal::max(hurst, 0x1p-6F));
        const float resolved = metal::clamp(metal::log2(size / metal::max(blur, FLT_MIN)), 0.0F, float(wander_octaves));
        const float finest = metal::fract(resolved);
        const float seen = 1.0F - metal::powr(kept, metal::floor(resolved)) * (1.0F - finest * finest * (1.0F - kept));
        const float visible = metal::sqrt(seen / (1.0F - metal::powr(kept, float(wander_octaves))));
        return lognormal(deviation * visible, safe_div(wander(at, size, hurst, 1.0F, blur, seed).standard().x, visible));
    };
    return deviation > 0.0F && size > 0.0F ? gathered() : 1.0F;
}

static inline auto inclination(const Dual<2> height, const Surface_location at) -> float2 { return safe_div(height.slope, float2(metal::length(at.dx), metal::length(at.dy))); }

// --- [COVERS]

static inline auto matte(metal_surface_properties surface, const float roughness) -> metal_surface_properties {
    surface.roughness = roughness;
    return surface;
}

static inline auto beneath(const metal_surface_properties host, const float3 color) -> metal_surface_properties {
    auto surface = host;
    surface.base = float4(color, 1.0F);
    surface.conductor.a = 0.0F;
    surface.transmission.a = 0.0F;
    surface.subsurface.a = 0.0F;
    return surface;
}

static inline auto overlaid(const metal_surface_properties bed, const float3 passed, const float index, const float roughness, const float depth) -> metal_surface_properties {
    auto surface = bed;
    surface.coat = float4(passed * metal::mix(float3(1.0F), bed.coat.rgb, bed.coat.a), 1.0F);
    surface.coat_ior = index;
    surface.coat_roughness = roughness;
    surface.coat_anisotropy = 0.0F;
    surface.coat_darkening = 1.0F;
    surface.coat_thickness = depth;
    return surface;
}

static inline auto grown_over(const Surface_state held, const Dual<2> rise) -> Surface_state {
    auto surface = held.surface;
    surface.thickness = surface.thickness > 0.0F ? metal::max(surface.thickness + rise.value, 0.0F) : 0.0F;
    return held.with<&Surface_state::surface>(surface).raised(rise);
}

// --- [STAGES]

inline auto material_scratches::operator()(const Surface_state held) const -> Surface_state {
    const Strand_sample cut = strokes(sweep > 0.0F ? swept_guide(held.site, direction, sweep) : straight_guide(held.site, direction));
    const auto worn = held.with<&Surface_state::surface>(roughened(held.surface, cut.spread, held.site)).raised(cut.height);
    return worn.replaced(beneath(worn.surface, splinters.rgb), splinters.a * cut.coverage(), held.constituent);
}

inline auto material_fingerprints::operator()(const Surface_state held) const -> Surface_state {
    const float2 half_size = 0.5F * float2(extent);
    const float cell = metal::max(spacing, 2.2F * half_size.y);
    const float pixel = held.site.footprint();
    const Wander bent = wander(held.site.point, 0.6F * extent.x, 0.7F, 1.0F, pixel, branch(seed, 1U));
    const float pressed = strewn(held.site, cell, Steps<1U>(), seed, 0.0F, [&](const Scattered_place place, const float over) {
        const auto touched = [&] {
            constexpr float swelling = 0.12F;
            constexpr float straying = 0.9F;
            constexpr float2 delta(-0.75F, -0.35F);
            const Scattered_place finger = place.turned(direction + disorder * (2.0F * place.form.x - 1.0F));
            const float2 at(finger.along.value, finger.across.value);
            const float2 spot = at / half_size;
            const float hand = metal::copysign(1.0F, place.form.y - 0.5F);
            const float pad = 1.0F - metal::smoothstep(1.0F - 2.0F * swelling, 1.0F, metal::length(spot) + swelling * bent.shift.x);
            const float stem = 0.5F * (1.0F - place.form.z) * half_size.y;
            const float2 from_core = at - swelling * half_size * float2(hand, 1.0F) + ridge * straying * bent.shift.yz;
            const float2 hung(from_core.x + 0.25F * hand * metal::max(-from_core.y, 0.0F), metal::max(metal::abs(from_core.y + stem) - stem, 0.0F));
            const float loops = metal::length(hung);
            const float arches = half_size.x * (half_size.y / half_size.x - spot.y - 0.35F * spot.x * spot.x);
            const float phase = metal::mix(arches, loops, metal::smoothstep(delta.x, delta.y, spot.y)) / ridge;
            const float shown = noise_visibility(2.0F * pixel / ridge) * (1.0F - slide * metal::saturate(0.5F + bent.shift.z));
            const float ridged = metal::saturate(0.5F + shown * (metal::cos(math_tau * phase) + 0.5F * bent.shift.w));
            return metal::max(over, pad * ridged * metal::saturate(0.75F + 0.5F * bent.shift.y) * metal::mix(0.5F, 1.0F, place.draw.z));
        };
        return place.draw.w < share ? touched() : over;
    });
    auto grease = held.surface;
    grease.roughness = metal::max(roughness, held.surface.roughness);
    return held.replaced(grease, pressed, held.constituent).replaced(beneath(grease, color.rgb), color.a * pressed, held.constituent);
}

inline auto material_condensation::operator()(const Surface_state held) const -> Surface_state {
    struct Drops {
        Dual<2> rise;
        float taken;
        float3 spread;
    };

    constexpr float margin = 1.18F;
    const Surface_location at = held.site;
    const float pixel = at.footprint();
    const float2 downward = bearing(fall);
    const Dual<2> down = plane_axis(at, downward);
    const Dual<2> aside = plane_axis(at, float2(-downward.y, downward.x));
    const float cosine = metal::cos(contact);
    const float inverse_sine = 1.0F / metal::sin(contact);
    const auto cap = [&](const Dual<2> radius, const float base) {
        const float ball = base * inverse_sine;
        const float inside = metal::max(ball * ball - radius.value * radius.value, FLT_MIN);
        const float level = metal::sqrt(inside);
        return radius.mapped(level - ball * cosine, -radius.value / level);
    };
    const Drops clear{Dual<2>(0.0F), 0.0F, float3(0.0F)};
    const auto trailed = [&] {
        constexpr float drawn_out = 0.6F;
        const float width = 0.5F * largest;
        const float bend = 0.5F * runs;
        const float column = metal::floor(aside.value / runs);
        return fold(Steps<3U>(), clear, [&](const uint index, const Drops over) {
            const int site = int(column) + int(index) - 1;
            const float4 draw = drawn(int4(site, 0, 0, 5), seed);
            const float4 noise = gradient_noise_slope(float3(down.value / bend, float(site), 0.5F), branch(seed, 2U));
            const Dual<2> across = aside - down.mapped((float(site) + draw.x) * runs + meander * bend * noise.w, meander * noise.x);
            const float period = 2.0F * run_length;
            const float head = period * (metal::floor(down.value / period - draw.y) + draw.y) + run_length;
            const Dual<2> beyond = down - head;
            const bool behind = beyond.value < 0.0F;
            const float wiped = (1.0F - metal::smoothstep(0.8F, 1.1F, metal::abs(across.value) / width)) * float(behind && beyond.value > -run_length * draw.z);
            const Dual<2> radius = length(across, beyond * (behind ? drawn_out : 1.0F));
            const Dual<2> bulge = radius.value < width ? cap(radius, width) : Dual<2>(0.0F);
            return draw.w < run_share ? Drops{max(over.rise, bulge), metal::max3(over.taken, wiped, float(bulge.value > 0.0F)), over.spread} : over;
        });
    };
    const Wander strayed = wander(at.point, largest, 0.8F, 1.0F, pixel, branch(seed, 1U));
    const float steepness = 2.0F * (metal::log(1.0F / cosine) * inverse_sine * inverse_sine - 0.5F);
    const Drops wet = fold(Steps<material_condensation_grades>(grades), runs > 0.0F && run_length > 0.0F ? trailed() : clear, [&](const uint grade, const Drops before) {
        const float size = largest * metal::exp2(-float(grade));
        const float seen = noise_visibility(pixel / size);
        const auto gathered = [&] {
            return strewn(at, margin * size, Steps<3U>(), branch(seed, 8U + grade), before, [&](const Scattered_place place, const Drops over) {
                const float base = 0.5F * size * metal::mix(0.55F, 1.0F, metal::sqrt(place.form.x)) / (1.0F + unevenness);
                const float strain = unevenness * base;
                const Dual<2> radius = length(place.across + strain * strayed.shift.x, place.along + strain * strayed.shift.y);
                const float claimed = 1.0F - metal::smoothstep(1.0F, margin, radius.value / base);
                const Dual<2> rise = radius.value < base ? cap(radius, base) : Dual<2>(0.0F);
                const bool grows = place.draw.w < coverage && before.taken < 0.5F;
                return Drops{grows && rise.value > over.rise.value ? rise * seen : over.rise, grows ? metal::max(over.taken, claimed) : over.taken, over.spread};
            });
        };
        const Drops drops = seen > 0.0F ? gathered() : before;
        const float lost = 0.5F * coverage * (1.0F - seen) * (1.0F - before.taken) * steepness / float(grades);
        return Drops{drops.rise, drops.taken, drops.spread + lost * float3(metal::length_squared(at.dx), metal::length_squared(at.dy), 0.0F)};
    });
    const auto misted = roughened(held.surface, wet.spread, at);
    const float covered = wet.rise.value > 0.0F ? ::coverage(-wet.rise).value : 0.0F;
    return held.with<&Surface_state::surface, &Surface_state::coat, &Surface_state::moisture>(phase_mixed(misted, overlaid(held.surface, float3(1.0F), ior, 0.0F, wet.rise.value), covered), held.coat + wet.rise, metal::max(held.moisture, wet.taken));
}

inline auto material_dust::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint piles = 2U;
    const auto around = held.surroundings;
    const float pixel = held.site.footprint();
    const float facing = metal::saturate(metal::dot(metal::normalize(float3(-inclination(held.height, held.site), 1.0F)), float3(up)));
    const float fallen = metal::mix(1.0F, facing * around.sky.w, settling);
    const float kept = gathering * metal::saturate(metal::max(-around.convexity.y, 0.0F) * reach + metal::exp(safe_div(held.edge.value, reach, -INFINITY)));
    const float load = -metal::log(metal::max(1.0F - color.a, FLT_EPSILON)) * fallen * metal::exp(kept) * uneven(held.site.point, cloud, 0.6F, clouding, pixel, branch(seed, 1U)) + safe_div(around.loose.value, grain);
    const float cell = 2.0F * grain;
    const float seen = noise_visibility(4.0F * pixel / grain);
    const float mean_area = M_PI_F / 12.0F * M_LN2_F * grain * grain;
    const float occupancy = metal::min(specks * load * cell * cell / (mean_area * float(piles)), 1.0F);
    const auto gathered = [&] {
        return strewn(held.site, cell, Steps<piles>(), branch(seed, 2U), 0.0F, [&](const Scattered_place place, const float over) {
            const Scattered_place lying = place.turned(math_tau * place.form.z);
            const float size = 0.5F * grain * place.form.x;
            const Dual<2> edge = length(lying.across, lying.along * metal::mix(1.0F, 2.0F, place.form.y)) - size;
            return place.draw.w < occupancy ? metal::max(over, coverage(edge).value) : over;
        });
    };
    const float covered = seen > 0.0F && occupancy > 0.0F ? seen * gathered() : 0.0F;
    const Strand_sample hairs = lint.density > 0.0F ? lint(straight_guide(held.site, 0.0F)) : empty_strands();
    const float open = metal::exp(-load * (1.0F - specks * seen)) * (1.0F - covered) * hairs.clear;
    auto powder = dielectric_surface(color.rgb, 1.0F);
    powder.diffuse_roughness = 1.0F;
    return held.replaced(powder, 1.0F - open, held.constituent)
        .raised(hairs.height + around.loose)
        .with<&Surface_state::deposit>(metal::max(held.deposit, 1.0F - open));
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_scratches material_scratches_keys = {
    .strokes = {.length = 0.03F, .length_spread = 2.0F, .width = 0.00004F, .width_spread = 1.6F, .depth = -0.000004F, .depth_spread = 1.6F, .curvature_spread = 6.0F, .orientation_spread = 1.1F, .density = 0.05F, .density_spread = 2.0F, .taper = 0.8F, .displaced = 0.3F, .seed = 1U},
    .splinters = {0.9F, 0.9F, 0.9F, 0.55F}
};

PRESET material_scratches material_scratches_wiping = {
    .strokes = {.length = 0.05F, .length_spread = 1.5F, .width = 0.000012F, .width_spread = 1.0F, .depth = -0.0000006F, .depth_spread = 1.0F, .curvature_spread = 1.0F, .orientation_spread = 0.12F, .density = 0.12F, .density_spread = 2.0F, .taper = 1.0F, .displaced = 0.2F, .seed = 2U},
    .direction = 0.4F,
    .sweep = 0.3F,
    .splinters = {0.9F, 0.9F, 0.9F, 0.15F}
};

PRESET material_fingerprints material_fingerprints_hand = {.extent = {0.015F, 0.021F}, .ridge = 0.00048F, .spacing = 0.034F, .share = 0.55F, .direction = 1.5708F, .disorder = 0.5F, .slide = 0.3F, .roughness = 0.42F, .color = {0.75F, 0.72F, 0.66F, 0.1F}, .seed = 3U};

PRESET material_condensation material_condensation_cold_bottle = {.largest = 0.0042F, .grades = 6U, .coverage = 0.8F, .contact = 1.15F, .unevenness = 0.22F, .ior = 1.333F, .fall = 1.5708F, .runs = 0.045F, .run_share = 0.45F, .run_length = 0.12F, .meander = 0.2F, .seed = 4U};

PRESET material_condensation material_condensation_breath = {.largest = 0.0003F, .grades = 4U, .coverage = 0.95F, .contact = 0.8F, .unevenness = 0.15F, .ior = 1.333F, .fall = 1.5708F, .seed = 5U};

PRESET material_condensation material_condensation_rain = {.largest = 0.007F, .grades = 4U, .coverage = 0.28F, .contact = 0.95F, .unevenness = 0.3F, .ior = 1.333F, .fall = 1.5708F, .runs = 0.06F, .run_share = 0.35F, .run_length = 0.25F, .meander = 0.2F, .seed = 6U};

PRESET material_dust material_dust_household = {
    .color = {0.33F, 0.29F, 0.25F, 0.14F},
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
