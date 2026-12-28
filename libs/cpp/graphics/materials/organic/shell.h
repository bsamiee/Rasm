#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_shell_growth {
    packed_float2 umbo PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Place the shell began to grow from");
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction it grew toward most, for a wound shell that of a growing edge one meter out");
    float eccentricity PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of the growth that went that way alone, 0 for rings around the start") USUAL(0.0F, 0.85F);
    float breadth PARAMETER(parameter_unit_one, 0.05F, 8.0F, "Width of the growing edge over its reach") USUAL(0.6F, 1.6F);
    float winding PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the growing edge while the shell doubles, 0 for a cockle and more for a snail") USUAL(-1.5F, 1.5F);
#ifdef __METAL_VERSION__
    auto grown(const Surface_location at) const -> struct Shell_place;
#endif
} material_shell_growth;

typedef struct ROLE(finish, 0.05F) material_nacre {
    material_shell_growth growth MEANING("Growth the tablets were laid in");
    float weight PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face that keeps its tablets in order, 0 for a body without them");
    float patches PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of that share from place to place");
    float tablet PARAMETER(parameter_unit_micrometer, 0.05F, 2.0F, "Mean thickness of a tablet") USUAL(0.2F, 0.6F);
    float disorder PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Deviation of thickness from one tablet to the next below it, more giving paler colors") USUAL(0.01F, 0.05F);
    float spread PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Deviation of the mean from place to place") USUAL(0.01F, 0.1F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between places of one color, across the growing edge");
    float drawing PARAMETER(parameter_unit_one, 1.0F, 40.0F, "Length of such a place along the growing edge over that distance") USUAL(1.0F, 8.0F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Ragged places at 0, soft ones at 1");
    float terrace PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the growth lines a cut through the tablets shows, 0 for none") USUAL(0.0002F, 0.004F);
    float step PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Largest difference of thickness between two growth lines") USUAL(0.0F, 0.1F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of a tablet") USUAL(1.53F, 1.686F);
    float tablets PARAMETER(parameter_unit_one, 1.0F, 1000.0F, "Tablets light crosses before the body scatters it, more giving a stronger luster") USUAL(20.0F, 300.0F);
    float organic PARAMETER(parameter_unit_micrometer, 0.0F, 0.1F, "Thickness of the sheet of protein between tablets") USUAL(0.01F, 0.03F);
    float organic_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Index of refraction of that sheet") USUAL(1.4F, 1.73F);
    float mosaic PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness a stack of tilted tablets reflects with") USUAL(0.1F, 0.35F);
    uint32_t seed MEANING("Draw of the shell");
    STAGE
} material_nacre;

typedef struct ROLE(substance, 0.1F) material_shell {
    material_shell_growth growth MEANING("Growth of the wall");
    material_constituent body MEANING("Matter laid through most of the year");
    material_constituent winter MEANING("Matter of the dark lines, laid while growth slowed");
    float season PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from one strong line to the next, 0 for a wall without them") USUAL(0.003F, 0.03F);
    float slowing PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of that distance laid while growth slowed") USUAL(0.05F, 0.4F);
    float line PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the fine lines, 0 for none") USUAL(0.0001F, 0.002F);
    float lesser PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height and depth of color of a fine line over those of a strong one") USUAL(0.05F, 0.4F);
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Difference in place and strength from one line to the next");
    float ridge PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height a strong line stands above the face") USUAL(0.0F, 0.001F);
    float lap PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Ridges alike on both sides at 0, leaves that end in a step toward the edge at 1");
    uint32_t ribs PARAMETER(parameter_unit_one, 0, 200, "Ribs around the whole growing edge, 0 for a smooth wall");
    float relief PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of a rib over its width") USUAL(0.0F, 0.4F);
    float swell PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the hollows and hills of the wall") USUAL(0.0F, 0.002F);
    float swelling PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance from hill to hill") USUAL(0.005F, 0.04F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the face");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Thickness of the wall") USUAL(0.0005F, 0.01F);
    uint32_t seed MEANING("Draw of the lines");
    STAGE
} material_shell;

#ifdef __METAL_VERSION__

struct Shell_place {
    Dual<2> grown;
    Dual<2> around;

    auto drawn_out(const float length) const -> float3 { return float3(bearing(math_tau * around.value) * (grown.value / length), grown.value); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GROWTH]

inline auto material_shell_growth::grown(const Surface_location at) const -> Shell_place {
    constexpr float smallest = 1.0e-6F;
    const float2 way = bearing(heading);
    const float2 aside(-way.y, way.x);
    const Dual<2> x = plane_axis(at, way) - metal::dot(float2(umbo), way);
    const Dual<2> y = plane_axis(at, aside) - metal::dot(float2(umbo), aside);
    const Dual<2> half_turns = log(max(length(x, y), smallest)) * (M_LOG2E_F * M_1_PI_F * winding);
    const Dual<2> cosine = cospi(half_turns);
    const Dual<2> sine = cospi(half_turns - 0.5F);
    const Dual<2> ahead = x * cosine + y * sine;
    const Dual<2> beside = (y * cosine - x * sine) * (1.0F / breadth);
    const Dual<2> reached = length(ahead, beside * metal::sqrt(1.0F - eccentricity * eccentricity));
    return {(reached - ahead * eccentricity) * (1.0F / (1.0F - eccentricity)), turn(ahead, beside)};
}

static inline auto crested(const Dual<2> phase, const float start, const float peak) -> Dual<2> { return smoothstep(start, peak, phase) - smoothstep(peak, 1.0F, phase); }

// --- [LUSTER]

inline auto material_nacre::operator()(const Surface_state held) const -> Surface_state {
    const auto lined = [&] {
        const Surface_location at = held.stock;
        const Shell_place place = growth.grown(at);
        const float pixel = metal::max(at.footprint(), metal::length(place.grown.slope));
        const float4 standard = wander(place.drawn_out(drawing), reach, hurst, 1.0F, pixel, branch(seed, 1U)).standard();
        const auto counted = [&] { return place.grown / terrace + undulation(at, float3(6.0F * terrace), branch(seed, 3U)) * 0.5F; };
        const Dual<2> order = terrace > 0.0F ? counted() : Dual<2>();
        const float width = metal::abs(order.slope.x) + metal::abs(order.slope.y);
        const float level = order.value + 0.5F * width;
        const float whole = metal::floor(level);
        const float stepped = terrace > 0.0F ? step : 0.0F;
        const float seen = frequency_clamp(width);
        const auto terraced = [&](const float index) { return unit_draws(int2(int(index), 0), branch(seed, 2U)).x - 0.5F; };
        const float change = metal::mix(terraced(whole - 1.0F), terraced(whole), metal::saturate(safe_div(level - whole, width, 1.0F)));
        const float unseen = metal::length(float2((1.0F - frequency_clamp(pixel / reach)) * spread, (1.0F - seen) * stepped * metal::rsqrt(12.0F)));
        const Repeated_layers stack{{ior, metal::max(tablet + spread * standard.x + seen * stepped * change, 0.0F)}, {organic_ior, organic}, disorder, unseen, tablets};
        const auto returned = [&](const float cosine) { return metal::saturate(observed(visible_light, illuminant_d65, [&](const Wavelengths light) { return stack(cosine, light); }).reflectance()); };
        const float3 facing = returned(1.0F);
        const float3 tilted = returned(conductor_edge_cosine);
        const float strongest = metal::max3(facing.x, facing.y, facing.z);
        const auto lustrous = with<&metal_surface_properties::conductor, &metal_surface_properties::edge, &metal_surface_properties::roughness>(
            held.surface, float4(safe_div(facing, float3(strongest)), 1.0F), safe_div(tilted, float3(metal::max3(tilted.x, tilted.y, tilted.z))), metal::max(held.surface.roughness, mosaic));
        return held.with<&Surface_state::surface>(phase_mixed(held.surface, lustrous, weight * metal::saturate(1.0F + patches * standard.z) * strongest));
    };
    return weight > 0.0F ? lined() : held;
}

// --- [WALL]

inline auto material_shell::operator()(const Surface_state held) const -> Surface_state {
    struct Lines {
        Dual<2> crest = 0.0F;
        float dark = 0.0F;
    };

    const Surface_location at = held.stock;
    const Shell_place place = growth.grown(at);
    const auto visibility = [](const Dual<2> phase) { return frequency_clamp(length(gradient(phase.without_unresolved_variance()))); };
    const auto lined = [&](const float distance, const float strength, const uint stream) -> Lines {
        constexpr float sharpest = 0x1p-5F;
        const auto laid = [&]() -> Lines {
            const Dual<2> order = place.grown / distance + undulation(at, float3(5.0F * distance), branch(seed, stream)) * (0.35F * irregularity);
            const float index = metal::floor(order.value);
            const Dual<2> phase = order - index;
            const Dual<2> seen = visibility(order);
            const float width = metal::length(order.slope);
            const float slowed = metal::max(slowing, sharpest);
            const float drawn = strength * (1.0F - irregularity * unit_draws(int2(int(index), 0), branch(seed, stream + 8U)).x);
            const float mean = strength * (1.0F - 0.5F * irregularity);
            const Dual<2> raised = crested(phase, 0.0F, metal::mix(0.5F, 1.0F - metal::clamp(width, sharpest, 0.5F), lap)) * drawn;
            const float darkened = crested(phase, 1.0F - 2.0F * slowed, 1.0F - metal::clamp(width, 0.2F * slowed, slowed)).value * drawn;
            return {raised * seen + (0.5F * mean) * (1.0F - seen), metal::mix(slowed * mean, darkened, seen.value) * float(slowing > 0.0F)};
        };
        return distance * strength > 0.0F ? laid() : Lines{};
    };
    const Lines strong = lined(season, 1.0F, 1U);
    const Lines fine = lined(line, lesser, 2U);
    const auto ribbed = [&] {
        const Dual<2> phase = place.around * float(ribs);
        return (0.5F + 0.5F * cospi(2.0F * phase) * visibility(phase)) * place.grown * (relief * math_tau / float(ribs));
    };
    const Dual<2> hills = swell > 0.0F ? undulation(at, float3(swelling), branch(seed, 3U)) * swell : Dual<2>();
    const Dual<2> rise = (ribs > 0U ? ribbed() : Dual<2>()) + hills + (strong.crest + fine.crest) * ridge;
    const material_constituent matter = mixed<Mixing::intimate>(body, winter, 1.0F - (1.0F - strong.dark) * (1.0F - fine.dark));
    return held.raised(rise).with<&Surface_state::surface>(matter.filling(dielectric_surface(float3(1.0F), roughness), metal::max(thickness + rise.value, 0.0F)));
}

#endif
