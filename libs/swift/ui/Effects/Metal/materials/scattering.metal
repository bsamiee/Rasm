#include <metal_stdlib>

#include "graphics/effects/lighting.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surface_layers.h"
#include "materials/scattering.h"
#include "materials/surface_words.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant metal::float2x3 color_bands_um(float3(0.68F, 0.58F, 0.50F), float3(0.58F, 0.50F, 0.42F));

// --- [TYPES] ---------------------------------------------------------------------------

struct Studio {
    const device shader_finish_studio& record;
    const device shader_finish_light* lights;
    metal_surface_properties surface;
    float3 horizon;
    float3 behind;

    auto crossing(const float3 ray) const -> float3 { return shading::body_transmittance(surface, safe_div(surface.thickness, metal::abs(metal::dot(horizon, ray)))); }

    auto arriving(const float3 ray) const -> float3 {
        const auto above = [&] {
            const metal::float3x3 colors(record.sky.rgb * record.sky.a, record.horizon.rgb * record.horizon.a, record.strip.rgb * record.strip.a);
            return record.environment > 0.0F ? studio_environment(ray, float2(0.0F, record.environment), colors) : float3(0.0F);
        };
        return metal::dot(horizon, ray) > 0.0F ? above() : behind * crossing(ray);
    }

    template <typename Response>
    auto lit(const Response response, const float3 ray) const -> shading::Scattered {
        const float facing = metal::dot(horizon, ray);
        const auto through = [&]() -> shading::Scattered {
            const float3 inside = refracted(ray, horizon, surface.ior);
            const float slope = metal::abs(metal::dot(inside, horizon));
            const float measure = -facing / (surface.ior * surface.ior * slope);
            const shading::Scattered passed = response.evaluate(inside);
            return {(1.0F - dielectric_fresnel(-facing, surface.ior)) * measure * crossing(inside) * passed.value, measure * passed.density};
        };
        const bool bent = facing < 0.0F && surface.transmission.a > 0.0F && surface.thin_wall < 1.0F;
        return bent ? through() : response.evaluate(ray);
    }

    template <typename Response>
    auto emitted(const Response response, const shader_finish_light light, const shading::Sampled traced, const float2 random) const -> float3 {
        const float half_sine = metal::sin(0.5F * light.direction.w);
        const float height = 2.0F * half_sine * half_sine;
        const auto extended = [&] {
            const float density = 1.0F / (math_tau * height);
            const float area = 1.0F / density;
            const shading::Scattered seen = lit(response, shading::cone_offset(shading::basis(light.direction.xyz), height * random.y, random.x));
            const bool found = traced.density > 0.0F && metal::dot(traced.direction, horizon) > 0.0F && 0.5F * metal::length_squared(light.direction.xyz - traced.direction) <= height;
            return seen.value / metal::fma(area, seen.density, 1.0F) + (found ? traced.throughput * (traced.density / metal::fma(area, traced.density, 1.0F)) : float3(0.0F));
        };
        return light.color.rgb * (height > 0.0F ? extended() : lit(response, light.direction.xyz).value);
    }

    template <typename Layers>
    auto operator()(const Layers layers) const -> float3 {
        const auto seen = [&](const float3 wavelengths) { return shading::responding(layers(shading::Passage{.view = record.view.xyz, .ior = record.exterior_ior, .wavelengths_um = wavelengths}), horizon); };
        const auto sequence = sample_sequence(uint2(0U), 0U, record.sample_seed);
        const auto center = seen(fraunhofer_lines_um);
        const auto integrate = [&](const uint index, const float3 total) {
            const uint ordinal = record.sample_offset + index;
            const auto traced_by = [&](const auto response) {
                const shading::Sampled traced = response.sample(float3(sequence(ordinal, 0U).square.x, sequence(ordinal, 1U).square));
                const float3 ambient = traced.density > 0.0F ? traced.throughput * arriving(traced.direction) : float3(0.0F);
                return fold(0U, record.lights, 1U, ambient, [&](const uint slot, const float3 flux) { return flux + emitted(response, lights[slot], traced, sequence(ordinal, slot + 2U).square); });
            };
            const float3 wavelengths = metal::mix(color_bands_um[1], color_bands_um[0], sequence(ordinal, 0U).square.y);
            return total + (surface.dispersion > 0.0F ? traced_by(seen(wavelengths)) : traced_by(center));
        };
        const float3 emission = center.passed() * surface.emission.rgb * (surface.emission.a / record.white_luminance);
        return emission + fold(0U, record.samples, 1U, float3(0.0F), integrate) / float(record.samples);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::noinline]] auto finish_color(const Surface_material sample, const Surface_relief relief, const Illuminated_field field, const float2 moment) -> float3 {
    const device auto& record = field.studio();
    const float3 horizon = relief.frame[2];
    const auto leveled = [&](const float3 perturbed) {
        const float projected = metal::dot(perturbed, horizon);
        const float3 tilt = metal::fma(-projected, horizon, perturbed);
        const float front = metal::max(FLT_EPSILON, metal::dot(horizon, record.view.xyz));
        const float facing = metal::dot(tilt, record.view.xyz);
        const float limit = metal::sqrt(facing * facing + front * front * metal::length_squared(tilt)) - facing;
        return shading::basis(front * tilt + metal::max(projected * front, limit) * horizon, relief.frame[0]);
    };
    auto surface = sample.surface;
    surface.anisotropy = moment;
    const Studio studio{record, field.lights(), surface, horizon, metal::fma(record.backdrop.rgb, float3(record.backdrop.a), field.underlay)};
    return studio(shading::layered(surface, leveled(relief.substrate), leveled(relief.coat)));
}
