#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/simulation/domain.h"
#ifdef __METAL_VERSION__
#include "combustion.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { fire_spectrum_temperatures = 512, fire_line_count = 4, fire_most_shadow_samples = 256, fire_most_block_samples = 32, fire_most_emitters = 8192, fire_most_light_block = 32 };

typedef enum __attribute__((enum_extensibility(closed))) fire_row : uint32_t { fire_row_soot, fire_row_reaction, fire_row_blackbody, fire_rows } fire_row;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct fire_line {
    float wavelength PARAMETER("nm", 380.0F, 780.0F, "Center of the band an excited molecule or atom shines in");
    float width PARAMETER("nm", 0.1F, 100.0F, "Standard deviation of the band");
    float energy PARAMETER("J/kg", 0.0F, __FLT_MAX__, "Light the band gives per kilogram of fuel burned") USUAL(0.0F, 1e5F);
} fire_line;

typedef struct fire_medium {
    fire_line lines MEANING("Light of the burning reaction itself (CH 431 nm, C2 516 nm, sodium 589 nm, copper 510 nm)")[fire_line_count];
    float extinction PARAMETER("m2/kg", 0.0F, 50000.0F, "Light one kilogram of soot or smoke takes at 550 nm") USUAL(1000.0F, 10000.0F);
    float exponent PARAMETER("1", 0.0F, 4.0F, "Power by which extinction falls with wavelength, 1 for fine soot, 0 for large drops");
    packed_float3 tint PARAMETER("1", 0.0F, 10.0F, "Extinction of red, green and blue light over that at 550 nm once the exponent is applied. 1 for smoke, a color for ink");
    packed_float3 albedo PARAMETER("1", 0.0F, 1.0F, "Share of that light scattered, 0.2 for soot and near 1 for steam and oil smoke");
    metal_phase_parameters phase MEANING("Directions smoke scatters light in");
    float hottest PARAMETER("K", 1.0F, 6000.0F, "Top of the temperature range of the spectrum table");
} fire_medium;

typedef struct fire_layer {
    simulation_domain domain;
    packed_float3 origin PARAMETER("m", -__FLT_MAX__, __FLT_MAX__, "First corner of the domain in the scene");
    packed_float3 up MEANING("Direction against gravity, unit length");
    fire_medium medium;
    metal_march_parameters march;
    metal_distant_light sun MEANING("Light of the sun, in lux");
    metal_dome_light dome MEANING("Light of the sky, in cd/m2");
    metal_depth_view view;
    metal_seed_parameters seed;
    float ambient_temperature PARAMETER("K", 1.0F, 1000.0F, "Temperature of the air");
    float refractivity PARAMETER("1", 0.0F, 0.01F, "Refractive index of the air above 1, which bends light where air is hot") USUAL(0.00027F, 0.0003F);
    float reach PARAMETER("m", 0.0F, __FLT_MAX__, "Farthest distance drawn");
    uint32_t shadow_samples PARAMETER("1", 0, fire_most_shadow_samples, "Steps toward each light. 0 casts no shadow") USUAL(3, 32);
    float shadow_growth PARAMETER("1", 0.0F, INFINITY, "Length of the last step toward a light over the first") USUAL(1.0F, 50.0F);
    uint32_t frame MEANING("Index that moves every sample, so frames average");
} fire_layer;

static_assert(sizeof(fire_medium) == 104U && alignof(fire_medium) == 4U && __builtin_offsetof(fire_medium, albedo) == 68U);
static_assert(__builtin_offsetof(fire_layer, medium) == 60U && __builtin_offsetof(fire_layer, march) == 164U && __builtin_offsetof(fire_layer, view) == 228U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

struct Sight {
    float3 origin;
    float3 direction;
    float projection;

    [[gnu::always_inline]] static auto through(const metal_depth_view view, const float2 pixel) -> Sight {
        const metal_projection_parameters lens = view.camera.lens;
        const metal::float4x4 placed = transform(view.camera.view_to_world);
        const Ray seen = ray(lens, window_of(lens), pixel - float2(view.jitter));
        return {(placed * float4(seen.origin, 1.0F)).xyz, metal::normalize((placed * float4(seen.direction, 0.0F)).xyz), view_depth(lens, metal::normalize(seen.direction))};
    }

    [[gnu::always_inline]] auto reach(const metal_depth_view view, const metal::texture2d<float, metal::access::read> depth, const uint2 pixel, const float limit) const -> float {
        const float meters = metal::is_null_texture(depth) ? INFINITY : view.depth(depth.read(pixel).r);
        return projection > 0.0F ? metal::min(meters / projection, limit) : limit;
    }
};

struct Fire {
    fire_layer layer;
    Grid_field quantity;
    Grid_field reaction;
    metal_table_texture spectrum;

    auto size() const -> float3 { return float3(layer.domain.size); }

    auto across(const float3 point) const -> float3 { return (point - float3(layer.origin)) / size(); }

    auto extinction() const -> float3 { return float3(layer.medium.tint) * layer.medium.extinction * metal::powr(550e-9F / shading::primary_wavelengths, float3(layer.medium.exponent)); }

    auto glow(const float temperature, const fire_row row) const -> float3 {
        const float place = metal::saturate(temperature / layer.medium.hottest) * float(fire_spectrum_temperatures - 1);
        const uint first = metal::min(uint(place), uint(fire_spectrum_temperatures) - 2U);
        return metal::mix(spectrum.read(uint2(first, row)).rgb, spectrum.read(uint2(first + 1U, row)).rgb, place - float(first));
    }

    auto emitted(const Burning_gas gas, const float rate) const -> float3 {
        return gas.soot * glow(layer.ambient_temperature + gas.excess, fire_row_soot) + rate * spectrum.read(uint2(0U, fire_row_reaction)).rgb;
    }

    auto operator()(const float3 point) const -> shading::Medium<> {
        constexpr metal::sampler bounded(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
        const float3 at = across(point);
        const Burning_gas gas = Burning_gas::of(metal::max(quantity.sample(bounded, at), 0.0F));
        const float rate = metal::is_null_texture(reaction) ? 0.0F : reaction.sample(bounded, at).g;
        const float3 taken = gas.soot * extinction();
        const float3 albedo(layer.medium.albedo);
        return {taken * (1.0F - albedo), taken * albedo, emitted(gas, rate)};
    }

    auto inside(const float3 point, const float3 toward) const -> shading::Ray_interval { return shading::box_interval(point, toward, float3(layer.origin), float3(layer.origin) + size()); }

    auto depth(const float3 point, const float3 toward, const float distance, const uint samples, const float offset) const -> float3 {
        const shading::Ray_interval held = inside(point, toward);
        const shading::Ray_path path{{held.first, metal::min(held.last, distance)}};
        constexpr metal::sampler bounded(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
        return extinction()
               * shading::marched(
                   path, Steps<fire_most_shadow_samples>(samples), layer.shadow_growth, offset, 0.0F, [&](const uint, const float summed, const float, const float travelled, const float width) {
                       return summed + width * Burning_gas::of(metal::max(quantity.sample(bounded, across(point + toward * travelled), metal::level(0.0F)), 0.0F)).soot;
                   });
    }
};

#endif
