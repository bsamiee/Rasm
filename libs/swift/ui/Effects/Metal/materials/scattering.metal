#include <metal_stdlib>

#include "graphics/effects/lighting.h"
#include "graphics/shading/geometry.h"
#include "materials/scattering.h"
#include "materials/surface_words.h"
#include "bsdf.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto moment_axis(const float2 moment) -> float2 {
    const float size = metal::length(moment);
    const float2 axis = metal::select(float2(moment.y, size - moment.x), float2(size + moment.x, moment.y), moment.x >= 0.0F);
    return safe_div(axis, float2(metal::length(axis)), float2(1.0F, 0.0F));
}

static inline auto resolved_inputs(const metal_surface_properties surface) -> openpbr::OpenPBR_ResolvedInputs {
    constexpr float millimeters = 1000.0F;
    const bool thin = surface.thin_wall >= 0.5F;
    const float diffused = thin ? 0.0F : surface.subsurface.a;
    const float coat_stretch = metal::length(surface.coat_anisotropy);
    auto inputs = openpbr::openpbr_make_default_resolved_inputs();
    inputs.base_weight = 1.0F;
    inputs.base_color = metal::mix(metal::mix(surface.base.rgb * surface.base.a, surface.subsurface.rgb, diffused), surface.conductor.rgb, surface.conductor.a);
    inputs.base_diffuse_roughness = surface.diffuse_roughness;
    inputs.base_metalness = surface.conductor.a;
    inputs.subsurface_weight = thin ? surface.subsurface.a : 0.0F;
    inputs.subsurface_color = surface.subsurface.rgb;
    inputs.subsurface_radius = 1.0F;
    inputs.subsurface_radius_scale = millimeters * surface.subsurface_radius.rgb;
    inputs.subsurface_scatter_anisotropy = surface.subsurface_radius.a;
    inputs.specular_weight = metal::mix(surface.specular.a, surface.conductor_weight, surface.conductor.a);
    inputs.specular_color = metal::mix(surface.specular.rgb, float3(surface.edge), surface.conductor.a);
    inputs.specular_ior = surface.ior;
    inputs.transmission_weight = surface.transmission.a;
    inputs.transmission_color = surface.transmission.rgb;
    inputs.transmission_depth = millimeters * surface.transmission_depth;
    inputs.transmission_scatter = -surface.scattering.rgb * metal::log(metal::max(surface.transmission.rgb, FLT_MIN));
    inputs.transmission_scatter_anisotropy = surface.scattering.a;
    inputs.transmission_dispersion_scale = float(surface.dispersion > 0.0F);
    inputs.transmission_dispersion_abbe_number = safe_div(1.0F, surface.dispersion, 1.0F);
    inputs.coat_color = surface.coat.rgb;
    inputs.coat_roughness = surface.coat_roughness;
    inputs.coat_roughness_anisotropy = 1.0F - metal::sqrt((1.0F - coat_stretch) / (1.0F + coat_stretch));
    inputs.coat_anisotropy_rotation_cos_sin = moment_axis(surface.coat_anisotropy);
    inputs.coat_ior = surface.coat_ior;
    inputs.coat_darkening = surface.coat_darkening;
    inputs.fuzz_weight = surface.fuzz.a;
    inputs.fuzz_color = surface.fuzz.rgb;
    inputs.fuzz_roughness = surface.fuzz_roughness;
    inputs.thin_film_weight = surface.film_weight;
    inputs.thin_film_ior = surface.film_ior;
    inputs.thin_film_thickness = surface.film_thickness;
    inputs.emission_luminance = surface.emission.a;
    inputs.emission_color = surface.emission.rgb;
    inputs.geometry_thin_walled = thin;
    return inputs;
}

static inline auto studio_radiance(const device shader_finish_studio& studio,
    const thread openpbr::OpenPBR_PreparedBsdf& lobes,
    const device shader_finish_light* lights,
    const float3 horizon,
    const float3 behind,
    const float thickness) -> float3 {
    const metal::float3x3 colors(studio.sky.rgb * studio.sky.a, studio.horizon.rgb * studio.horizon.a, studio.strip.rgb * studio.strip.a);
    const auto evaluate = [&](const float3 ray) { return metal::dot(horizon, ray) > 0.0F ? openpbr::openpbr_get_sum_of_diffuse_specular(openpbr::openpbr_eval(lobes, ray)) : float3(0.0F); };
    const auto arriving = [&](const float3 ray) {
        const float facing = metal::dot(horizon, ray);
        const auto above = [&] { return studio.environment > 0.0F ? studio_environment(ray, float2(0.0F, studio.environment), colors) : float3(0.0F); };
        const auto below = [&] { return behind * openpbr::openpbr_calculate_transmittance_at_distance(lobes.volume, safe_div(thickness, -facing)); };
        return facing > 0.0F ? above() : below();
    };
    const uint3 scramble = pcg(uint3(studio.sample_seed, 0U, 0U));
    const auto integrate = [&](const uint index, const float3 total) {
        const uint ordinal = studio.sample_offset + index;
        const auto choice = unit_draws(metal::reverse_bits(ordinal) ^ scramble.xy).x;
        const float3 random(choice, r2_sample(ordinal, scramble.yz));
        float3 direction;
        openpbr::OpenPBR_DiffuseSpecular weight;
        float density;
        uint lobe = openpbr::OpenPBR_BsdfLobeTypeNone;
        openpbr::openpbr_sample(lobes, random, direction, weight, density, lobe);
        const bool sampled = density > 0.0F;
        const bool visible = sampled && metal::dot(horizon, direction) > 0.0F;
        const auto throughput = sampled ? openpbr::openpbr_get_sum_of_diffuse_specular(weight) : float3(0.0F);
        const float3 ambient = sampled ? arriving(direction) : float3(0.0F);
        const auto emitter = [&](const uint slot, const float3 flux) {
            const shader_finish_light light = lights[slot];
            const float3 axis = light.direction.xyz;
            const float radius = 2.0F * metal::sin(0.5F * light.direction.w);
            const float cap = radius * radius;
            const auto extended = [&] {
                const float area = M_PI_F * cap;
                const float2 rotation = unit_draws(pcg(uint3(studio.sample_seed, slot + 1U, 0U))).xy;
                const float2 sample = shading::progressive_sample(ordinal, rotation);
                const float3 ray = shading::cone_offset(shading::basis(axis), 0.5F * cap * sample.y, sample.x);
                const float3 direct = evaluate(ray) / metal::fma(area, openpbr::openpbr_pdf(lobes, ray), 1.0F);
                const bool inside = visible && metal::length_squared(axis - direction) <= cap;
                const bool delta = (lobe & openpbr::OpenPBR_BsdfLobeTypeSpecular) != 0U;
                const float inverse_measure = delta ? 1.0F / area : density / metal::fma(area, density, 1.0F);
                return direct + (inside ? throughput * inverse_measure : float3(0.0F));
            };
            return flux + light.color.rgb * (light.direction.w > 0.0F && cap > 0.0F ? extended() : evaluate(axis));
        };
        return total + fold(0U, studio.lights, 1U, throughput * ambient, emitter);
    };
    return fold(0U, studio.samples, 1U, float3(0.0F), integrate) / float(studio.samples);
}

static inline auto diffused_through(const metal_surface_properties surface, const float3 behind) -> float3 {
    const float share = surface.subsurface.a * (1.0F - surface.conductor.a) * (1.0F - surface.transmission.a) * float(surface.thin_wall < 0.5F && surface.thickness > 0.0F);
    const float3 depth = safe_div(float3(surface.thickness), surface.subsurface_radius.rgb, float3(FLT_MAX));
    return share * behind * surface.subsurface.rgb * metal::exp(-depth);
}

[[gnu::noinline]] auto finish_color(const Surface_material sample, const Surface_relief relief, const Illuminated_field field, const float2 orientation) -> float3 {
    const metal_surface_properties surface = sample.surface;
    const device auto& studio = field.studio();
    const float3 horizon = relief.frame[2];
    const float3 behind = metal::fma(studio.backdrop.rgb, float3(studio.backdrop.a), field.underlay);
    const float2 moment = orientation * metal::length(surface.anisotropy);
    const auto size = metal::saturate(metal::length(moment));
    const float3 tangent = relief.frame * float3(moment_axis(moment), 0.0F);
    const auto frame = [&](const float3 perturbed, const float3 heading) {
        const float projected = metal::dot(perturbed, horizon);
        const float3 tilt = metal::fma(-projected, horizon, perturbed);
        const float front = metal::max(FLT_EPSILON, metal::dot(horizon, studio.view.xyz));
        const float facing = metal::dot(tilt, studio.view.xyz);
        const float limit = metal::sqrt(facing * facing + front * front * metal::length_squared(tilt)) - facing;
        const float3 normal = safe_normalize(front * tilt + metal::max(projected * front, limit) * horizon);
        return metal::length_squared(metal::cross(normal, heading)) > FLT_EPSILON ? openpbr::openpbr_make_basis(normal, heading, 1.0F) : openpbr::openpbr_make_basis(normal);
    };
    auto inputs = resolved_inputs(surface);
    inputs.specular_roughness = variance_roughness(metal::mix(roughness_variance(surface.roughness), roughness_variance(metal::mix(surface.roughness, 1.0F, surface.haze_spread)), surface.haze));
    inputs.specular_roughness_anisotropy = 1.0F - metal::sqrt((1.0F - size) / (1.0F + size));
    inputs.geometry_basis = frame(relief.substrate, tangent);
    inputs.geometry_coat_basis = frame(relief.coat, relief.frame[0]);
    const auto radiance = [&](const float covered) {
        auto optics = inputs;
        optics.coat_weight = covered;
        const auto lobes = openpbr::openpbr_prepare(optics, float3(1.0F), openpbr::OpenPBR_BaseRgbWavelengths_nm, studio.exterior_ior, studio.view.xyz);
        return studio_radiance(studio, lobes, field.lights(), horizon, behind, 1000.0F * surface.thickness) + safe_div(lobes.emission, float3(studio.white_luminance));
    };
    return diffused_through(surface, behind) + crossfade(metal::saturate(surface.coat.a), [&] { return radiance(1.0F); }, [&] { return radiance(0.0F); });
}
