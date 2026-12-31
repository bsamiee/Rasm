#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/weathering/deposits.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/color/spaces.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(color) material_heat {
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 4000.0F, "Temperature where the heat reached, light showing from 800") USUAL(293.0F, 1600.0F);
    float ambient PARAMETER(parameter_unit_kelvin, 0.0F, 4000.0F, "Temperature it falls to far away");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Distance over which its excess falls by 2.72, 0 for a body heated through") USUAL(0.005F, 0.5F);
    float beyond PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Distance of a place from the heat, below 0 inside it, which a ramp, a drawn line or an edge can drive. A weld gives its own")
        USUAL(0.0F, 0.5F);
#ifdef __METAL_VERSION__
    auto kelvin() const -> float { return ambient + (temperature - ambient) * metal::exp(-safe_div(metal::max(beyond, 0.0F), reach)); }
#endif
} material_heat;

typedef struct SUBJECT(age) material_film_growth {
    material_heat heat MEANING("Hottest each place stood");
    float hold PARAMETER(parameter_unit_second, 0.0F, 10000000.0F, "Time the metal stood at that heat, 0 for a film grown in air to the thickness stated") USUAL(10.0F, 7200.0F);
    float period PARAMETER(parameter_unit_second, 0.0F, 10000000.0F, "Time in which it reaches that thickness, 0 for the stated hold");
    float reference PARAMETER(parameter_unit_kelvin, 0.0F, 2000.0F, "Temperature at which it does, 0 for the local temperature");
    float order PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Power of the time the thickness follows, a half where a film slows its own growth and less where it seals the metal") USUAL(0.1F, 0.5F);
    float activation PARAMETER(parameter_unit_kelvin_difference, 0.0F, 40000.0F, "Fall of the logarithm of the thickness per rise of the inverse temperature") USUAL(2000.0F, 12000.0F);
#ifdef __METAL_VERSION__
    auto grown() const -> float {
        const float heating = reference > 0.0F ? activation / reference - activation / metal::max(heat.kelvin(), 1.0F) : 0.0F;
        return hold > 0.0F ? metal::exp(order * metal::log(safe_div(hold, period, 1.0F)) + heating) : 1.0F;
    }
#endif
} material_film_growth;

typedef struct ROLE(wear, 0.2F) SUBJECT(age) material_tarnish {
    material_deposit matter MEANING("Oxide or sulfide of the film, whose index colors it by interference while it is thin and whose own color shows as it hides");
    float age PARAMETER(parameter_unit_year, 0.0F, 500.0F, "Time the film has aged since the last polish, 0 for a fresh film");
    float thickness PARAMETER(parameter_unit_micrometer, 0.0F, 10.0F, "Mean thickness grown in air, or by the heat and in the time below, 0 leaving the metal bright") USUAL(0.0F, 0.2F);
    material_film_growth growth MEANING("Law by which heat grew it, straw to blue on steel and on titanium");
    float spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Doublings of thickness in sheltered or wetted places, halvings on exposed edges") USUAL(0.0F, 0.8F);
    float size PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Reach of handling across the face and width of a wipe") USUAL(0.03F, 0.5F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Way water or a cloth ran across the face");
    float stretch PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Length of a wipe over its width, alike in every direction up to 1") USUAL(1.0F, 20.0F);
    float streak PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of the finest streaks left by a wipe") USUAL(0.0002F, 0.01F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How fast the strength of the streaks falls toward the finest, equal in each octave at 0");
    float streaking PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of the logarithm of film thickness between streaks, keeping its mean") USUAL(0.0F, 0.8F);
    float grain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the thickness between grains of the metal too fine to see, over its mean, which grays the colors") USUAL(0.0F, 0.5F);
    float rubbed PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth over which the film halves toward the crests hands and cloths reach, 0 wearing it evenly") USUAL(0.0F, 0.001F);
    float polish PARAMETER(parameter_unit_micrometer, 0.0F, 10.0F, "Thickness a final polish removes at the face, tapering to zero at the rubbing depth in a hollow");
    float dulling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness that polish, oil and oxide add in the hollows hands and cloths do not reach") USUAL(0.0F, 0.3F);
    uint32_t seed SEED("Draw of the wipes");
#ifdef __METAL_VERSION__
    auto over(const struct Surface_state& held, const float relief) const -> struct Surface_state;
#endif
    STAGE
} material_tarnish;

typedef struct ROLE(substance, 0.2F) material_alloy {
    shading_conductor metal MEANING("Measured index and extinction by wavelength");
    float hardness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mohs over 10, which decides how deep a scratch goes and how fast an edge wears, 0 keeping that of the surface beneath")
        USUAL(0.15F, 0.9F);
    STAGE
} material_alloy;

typedef struct ROLE(wear, 0.3F) SUBJECT(light) material_glow {
    material_heat heat;
    float chill PARAMETER(parameter_unit_kelvin_difference, 0.0F, 2000.0F, "How much cooler a crust of scale, slag or enamel stands than the metal under it") USUAL(0.0F, 250.0F);
    STAGE
} material_glow;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILM]

static inline auto oxidized_share(const Surface_state& held, const shading_surface_properties& surface, const float share = 1.0F) -> float {
    return metal::max(held.oxide, share * (1.0F - safe_div(surface.conductor.a, held.surface.conductor.a, 1.0F)));
}

[[gnu::always_inline]] inline auto material_tarnish::over(const Surface_state& held, const float relief) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const auto filmed = [&]() __attribute__((always_inline)) {
            constexpr float micrometer = 1.0e-6F;
            constexpr float thickest = 10.0F;
            constexpr float green = 0.55F;
            const float sheltered = metal::clamp(-safe_div(relief, rubbed), -1.0F, 1.0F);
            const float damp = metal::saturate(held.moisture.value + held.deposit + safe_div(metal::length(float2(held.surroundings.runoff[0].value, held.surroundings.runoff[1].value)), size));
            const float exposure = surface_tone(held, size, -sheltered - damp, M_LN2_F * spread);
            const material_patches wiped{.size = size, .finest = streak, .hurst = hurst, .direction = direction, .stretch = stretch, .seed = branch(seed, 3U)};
            const Dual<2> tracks = streaking > 0.0F && size > 0.0F ? wiped.level(held.stock) : Dual<2>();
            const float grown = thickness * growth.grown() * metal::exp2(sheltered) / exposure;
            const Dual<2> left = grown * uneven(tracks, streaking) - polish * (1.0F - sheltered);
            const Layer_section film = Layer_section::remaining(micrometer * min(left, thickest) - held.surroundings.worn);
            const float seen = metal::saturate(1.0F - tracks.variance);
            const float retained = sheltered + damp + safe_div(tracks.value, metal::sqrt(seen));
            const Deposit layer{film.thickness, age, {0.0F, -retained, retained}, metal::max(-relief, 0.0F)};
            const Band_spectrum reflected = matter.scattering > 0.0F ? held.metal_bands() : Band_spectrum(1.0F);
            const shading_surface_properties oxidized = shade_deposit(held.surface, matter.parted(seen), layer, reflected);
            const float phase = 2.0F * math_tau * matter.ior * film.thickness.value / (green * micrometer);
            const float hidden = safe_div(film.thickness.variance, film.thickness.value * film.thickness.value);
            const float alike = metal::exp(-0.5F * phase * phase * (grain * grain + hidden));
            const auto whole = with<&shading_surface_properties::roughness, &shading_surface_properties::film_weight>(
                oxidized, metal::min(oxidized.roughness + dulling * metal::max(sheltered, 0.0F), 1.0F), oxidized.film_weight * (held.surface.film_weight > 0.0F ? 1.0F : alike));
            const auto surface = phase_mixed(held.surface, whole, film.area.value);
            return held.with<&Surface_state::surface, &Surface_state::oxide>(surface, oxidized_share(held, surface));
        };
        return thickness > 0.0F ? filmed() : held;
    });
}

[[gnu::always_inline]] inline auto material_tarnish::operator()(const Surface_state held) const -> Surface_state {
    return over(held, -metal::max(held.recess.value, held.opened().value * held.pore_depth.value));
}

// --- [METAL]

[[gnu::always_inline]] inline auto material_alloy::operator()(const Surface_state held) const -> Surface_state {
    const auto surface = with<&shading_surface_properties::conductor, &shading_surface_properties::edge>(held.surface, float4(float3(metal.reflectance), 1.0F), metal.edge);
    const auto reflectance = [&](const Wavelengths at) { return 1.0F - metal.absorptance(at); };
    const auto solid = hardness > 0.0F ? held.with<&Surface_state::hardness, &Surface_state::body_hardness>(Dual<2>(hardness), 0.0F) : held;
    return solid.with<&Surface_state::conductor>(metal.measured() ? Band_spectrum::sampled(reflectance) : Band_spectrum()).replaced(surface, 1.0F, held.constituent);
}

// --- [GLOW]

[[gnu::always_inline]] inline auto material_glow::operator()(const Surface_state held) const -> Surface_state {
    constexpr float opaque = 100.0F;
    constexpr float dimmest = 500.0F;
    const auto surface = held.surface;
    const float hot = heat.kelvin() - chill * (1.0F - surface.conductor.a);
    const auto glowing = [&]() __attribute__((always_inline)) {
        const shading_spectrum_thermal emitter{.temperature = hot, .optical_depth = opaque};
        const float3 black = observed(shading_spectrum_samples_glowing, emitter).light();
        const auto exposed = [&] {
            const float3 mirrored = observed(shading_spectrum_samples_glowing, emitter, held.metal_bands()).light();
            const float3 crusted = black * (1.0F - metal::saturate(surface.base.rgb * surface.base.a));
            return metal::mix(crusted, black - surface.conductor_weight * mirrored, surface.conductor.a);
        };
        const float3 emitted = surface.conductor.a > 0.0F ? exposed() : black * (1.0F - metal::saturate(shading_surface_color(surface)));
        const float3 light = metal::max(emitted, 0.0F) + surface.emission.rgb * surface.emission.a;
        const float level = luminance(light);
        return held.with<&Surface_state::surface>(with<&shading_surface_properties::emission>(surface, float4(safe_div(light, float3(level), float3(1.0F)), level)));
    };
    return hot > dimmest ? glowing() : held;
}

#endif
