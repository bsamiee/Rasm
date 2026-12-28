#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.3F) material_dust {
    packed_float3 color COLOR("Color of the dust, linear Rec.709");
    float fall PARAMETER(parameter_unit_milligram_per_square_meter_day,
        0.0F,
        100000.0F,
        "Dust that settles in a day on a level face open to the sky or the ceiling: 3 in a quiet room, 50 in a lived-in house, over 350 beside a works") USUAL(1.0F, 400.0F);
    float years PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time since the face was last cleaned") USUAL(0.01F, 10.0F);
    float rains PARAMETER(parameter_unit_one, 0.0F, 366.0F, "Days of rain in a year") USUAL(0.0F, 180.0F);
    float washed PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of the layer one such day takes off a face its rain reaches, each millimeter leaving about half: 0.98 for 5.5 mm and 0 under shelter. A field shows where rain blew in");
    float blown PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Times a year the wind takes as much as lies there, 0 indoors and near 70 on an open roof") USUAL(0.0F, 70.0F);
    float covering PARAMETER(parameter_unit_square_meter_per_kilogram, 0.0F, 10000.0F, "Shadow a kilogram of it casts, the finer the more: 40 for city grit and 100 for house dust")
        USUAL(20.0F, 200.0F);
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 1.0F, 10000.0F, "Weight of the settled layer with the air between its grains") USUAL(100.0F, 1000.0F);
    packed_float3 up PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction that was up while it settled, out of the face for a piece that lay flat, 0 for the way the object stands");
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

typedef struct ROLE(wear, 0.1F) material_wiping {
    material_guide path PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Distance from the middle of the way a finger, a cloth or a brush went, nothing wiped where it follows no field");
    float width PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Width it wiped, 0.013 for a fingertip and 0.1 for a cloth") USUAL(0.01F, 0.2F);
    float margin PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width over which its touch fades at the side") USUAL(0.0F, 0.005F);
    float left PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the loose layer it left behind") USUAL(0.0F, 0.3F);
    float streak PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the streaks what it left lies in, along the way it went, 0.0005 for the ridges of a finger") USUAL(0.0002F, 0.005F);
    float streaking PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of the logarithm of what it left between those streaks") USUAL(0.0F, 1.0F);
    float heaped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of what it took that it pushed into a ridge along each side, the rest carried away") USUAL(0.0F, 0.6F);
    uint32_t seed MEANING("Draw of the streaks");
    WEAR
} material_wiping;

static_assert(sizeof(material_wiping) == 104U && alignof(material_wiping) == 8U);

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

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DUST]

[[gnu::always_inline]] inline auto material_dust::operator()(const Surface_state held) const -> Surface_state {
    constexpr float kilograms_a_year = 365.2425e-6F;
    constexpr float mineral = 2650.0F;
    const auto& around = held.surroundings;
    const auto [slope, convexity] = held.shape(reach);
    const float3 above = metal::any(float3(up) != 0.0F) ? safe_normalize(float3(up)) : around.toward(0.0F, 0.0F);
    const float facing = metal::saturate(metal::dot(slope_normal(slope), above));
    const float settled = metal::mix(1.0F, facing * around.visibility.value * held.local_visibility, settling);
    const float kept = gathering * metal::saturate(metal::max(-convexity.y, 0.0F) * reach + metal::exp(safe_div(metal::min(held.edge.value, 0.0F), reach, -INFINITY)));
    const float elapsed = metal::min(years, held.age);
    const float taken = rains * (1.0F - metal::pow(1.0F - washed, around.rain)) + blown;
    const float load = fall * kilograms_a_year * elapsed * exprel(-taken * elapsed) * settled * metal::exp(kept) * uneven(held.site, cloud, clouding, branch(seed, 1U)).value;
    const Dual<2> depth = max(load / density - around.worn, 0.0F);
    const float shadow = depth.value * density * covering;
    const auto speck = [&](const float clear, const Boolean_element<2> place) {
        const auto lying = rotation(math_tau * place.draw.z) * place.local;
        return clear * (1.0F - shape_coverage(length(lying[0], lying[1] * (1.0F + place.draw.y)) - 1.0F).value);
    };
    const float bare = boolean_fold<2>(Boolean_model{.share = specks * shadow / M_LN2_F, .size = grain, .least = 0.0F},
        held.site,
        branch(seed, 2U),
        1.0F,
        speck,
        [](const float clear, const float drawn_clear, const Boolean_level sieve) { return clear * metal::mix(metal::exp(-M_LN2_F * sieve.share), drawn_clear, sieve.seen); });
    const Strand_contact hairs = lint.contact<4U * material_strand_visits>(straight_guide(held.site, 0.0F, held.period));
    const float open = metal::exp(-shadow * (1.0F - specks)) * bare * hairs.clear;
    return held.replaced(with<&metal_surface_properties::diffuse_roughness>(dielectric_surface(float3(color), 1.0F), 1.0F), 1.0F - open, held.constituent, 1.0F - metal::min(density / mineral, 1.0F))
        .with<&Surface_state::surroundings, &Surface_state::coat, &Surface_state::deposit>(
            around.settled(depth, float3(color)), held.coat + depth + hairs.height, metal::max(held.deposit, 1.0F - open));
}

// --- [WIPING]

[[gnu::always_inline]] inline auto material_wiping::lost(const Surface_state held) const -> Dual<2> {
    const auto wiped = [&] {
        const Dual<2> beside = abs(path(held.site)).without_unresolved_variance();
        const float streaked = left * uneven(Surface_location::of(Dual_vector<3, 2>{{{beside, Dual<2>(), Dual<2>()}}}), streak, streaking, seed).value;
        return held.surroundings.loose * shape_coverage(beside - 0.5F * width, margin) * (1.0F - metal::min(streaked, 1.0F));
    };
    return path.stated() && held.surroundings.loose.value > 0.0F ? wiped() : Dual<2>();
}

[[gnu::always_inline]] inline auto material_wiping::operator()(const Surface_state held, const Dual<2>) const -> Surface_state {
    constexpr float repose = 0.7F;
    const auto heaped_beside = [&] {
        const Dual<2> beyond = abs(path(held.site)).without_unresolved_variance() - 0.5F * width;
        const float crest = metal::sqrt(held.surroundings.loose.value * 0.5F * width * (1.0F - left) * heaped * repose);
        const Dual<2> ridge = max(crest - abs(beyond - crest / repose) * repose, 0.0F);
        return held.with<&Surface_state::surroundings, &Surface_state::coat>(held.surroundings.settled(ridge, held.surroundings.matter), held.coat + ridge);
    };
    return path.stated() && heaped > 0.0F ? heaped_beside() : held;
}

// --- [FINGERPRINTS]

[[gnu::always_inline]] inline auto material_fingerprints::operator()(const Surface_state held) const -> Surface_state {
    const float2 half_size = 0.5F * float2(extent);
    const float pixel = held.site.footprint();
    const float4 skin = lanes_of<4, float>([&](const int lane) { return rough(held.site, extent.x, brownian, branch(branch(seed, 1U), uint(lane))).value; });
    const float shown = frequency_clamp(2.0F * pixel / ridge) * (1.0F - slide * normal_survival(skin.z));
    const auto touched = [&](const float over, const Boolean_element<2> place) {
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
    const auto pressed = boolean_fold<2>(Boolean_model{.size = metal::max(extent.x, extent.y) + 2.0F * farthest_deviation * strain, .spacing = share > 0.0F ? spacing * metal::rsqrt(share) : 0.0F},
        held.site,
        seed,
        0.0F,
        touched,
        [&](const float over, const float drawn, const Boolean_level sieve) { return metal::max(over, drawn * sieve.seen + 0.5F * (1.0F - unevenness) * sieve.covered().value); });
    const auto grease = with<&metal_surface_properties::roughness>(held.surface, metal::max(roughness, held.surface.roughness));
    return held.replaced(grease, pressed, held.constituent, held.pores).replaced(beneath(grease, float3(color)), hiding * pressed, held.constituent, held.pores);
}

#endif
