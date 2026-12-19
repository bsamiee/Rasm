#include <metal_stdlib>

#include "graphics/shading/geometry.h"
#include "materials/scattering.h"
#include "materials/surface_words.h"

namespace openpbr {

using metal::abs;
using metal::acos;
using metal::all;
using metal::any;
using metal::clamp;
using metal::cos;
using metal::cross;
using metal::dot;
using metal::exp;
using metal::floor;
using metal::length;
using metal::log;
using metal::max;
using metal::min;
using metal::mix;
using metal::normalize;
using metal::pow;
using metal::reflect;
using metal::saturate;
using metal::sin;
using metal::smoothstep;
using metal::sqrt;
using metal::vec;

namespace opaque {

constexpr constant bool EnableTranslucency = false;
constexpr constant bool EnableThinWall = false;
constexpr constant bool EnableDispersion = false;
constexpr constant bool EnableMetallic = true;
constexpr constant bool EnableThinFilm = true;
constexpr constant bool EnableSheenAndCoat = true;

}

#define OPENPBR_GET_SPECIALIZATION_CONSTANT(name) opaque::name
#include <openpbr.h>
#undef OPENPBR_GET_SPECIALIZATION_CONSTANT

}

static inline auto studio_radiance(const device shader_finish_studio& studio, const thread openpbr::OpenPBR_PreparedBsdf& lobes, const device shader_finish_light* lights, const float3 horizon)
    -> float3 {
    const metal::float3x3 colors(studio.sky.rgb * studio.sky.a, studio.horizon.rgb * studio.horizon.a, studio.strip.rgb * studio.strip.a);
    const auto evaluate = [&](const float3 ray) { return metal::dot(horizon, ray) > 0.0F ? openpbr::openpbr_get_sum_of_diffuse_specular(openpbr::openpbr_eval(lobes, ray)) : float3(0.0F); };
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
        const bool visible = density > 0.0F && metal::dot(horizon, direction) > 0.0F;
        const auto throughput = visible ? openpbr::openpbr_get_sum_of_diffuse_specular(weight) : float3(0.0F);
        const float3 sky = visible && studio.environment > 0.0F ? studio_environment(direction, float2(0.0F, studio.environment), colors) : float3(0.0F);
        const auto emitter = [&](const uint slot, const float3 flux) {
            const shader_finish_light light = lights[slot];
            const float3 axis = light.direction.xyz;
            const auto extended = [&] {
                const float radius = 2.0F * metal::sin(0.5F * light.direction.w);
                const float cap = radius * radius;
                const float area = M_PI_F * cap;
                const float2 rotation = unit_draws(pcg(uint3(studio.sample_seed, slot + 1U, 0U))).xy;
                const float2 sample = shading::progressive_sample(ordinal, rotation);
                const float3 ray = shading::cone_offset(shading::basis(axis), 0.5F * cap * sample.y, sample.x);
                const float3 direct = evaluate(ray) / (1.0F + area * openpbr::openpbr_pdf(lobes, ray));
                const bool inside = visible && metal::length_squared(axis - direction) <= cap;
                const float measure = (lobe & openpbr::OpenPBR_BsdfLobeTypeSpecular) == 0U ? safe_div(1.0F, density) : 0.0F;
                return direct + (inside ? throughput / (measure + area) : float3(0.0F));
            };
            return flux + light.color.rgb * (light.direction.w > 0.0F ? extended() : evaluate(axis));
        };
        return total + fold(0U, studio.lights, 1U, throughput * sky, emitter);
    };
    return fold(0U, studio.samples, 1U, float3(0.0F), integrate) / float(studio.samples);
}

[[gnu::noinline]] auto finish_color(const Surface_material sample, const Surface_relief relief, const Illuminated_field field, const float2 orientation) -> float3 {
    const shader_surface_finish finish = field.finish;
    const device auto& studio = field.studio();
    const float3 horizon = relief.frame[2];
    const float2 moment = orientation * (finish.anisotropy * sample.anisotropy_weight);
    const auto size = metal::length(moment);
    const float2 axis = metal::select(float2(moment.y, size - moment.x), float2(size + moment.x, moment.y), moment.x >= 0.0F);
    const float3 tangent = relief.frame * float3(safe_normalize(axis), 0.0F);
    const auto frame = [&](const float3 perturbed) {
        const float projected = metal::dot(perturbed, horizon);
        const float3 tilt = metal::fma(-projected, horizon, perturbed);
        const float front = metal::max(FLT_EPSILON, metal::dot(horizon, studio.view.xyz));
        const float facing = metal::dot(tilt, studio.view.xyz);
        const float limit = metal::sqrt(facing * facing + front * front * metal::length_squared(tilt)) - facing;
        const float3 normal = safe_normalize(front * tilt + metal::max(projected * front, limit) * horizon);
        return metal::length_squared(metal::cross(normal, tangent)) > FLT_EPSILON ? openpbr::openpbr_make_basis(normal, tangent, 1.0F) : openpbr::openpbr_make_basis(normal);
    };
    const float aspect = 1.0F - 0.9F * metal::saturate(size);
    const float alpha = sample.roughness * sample.roughness;
    const float2 width = metal::min(alpha * alpha * float2(1.0F / aspect, aspect), 1.0F);
    const float root = metal::sqrt(metal::saturate(finish.dielectric_f0));
    const float index = safe_div(1.0F + root, 1.0F - root, FLT_MAX);
    auto inputs = openpbr::openpbr_make_default_resolved_inputs();
    inputs.base_color = sample.color.rgb;
    inputs.base_metalness = sample.metalness;
    inputs.base_diffuse_roughness = finish.diffuse_roughness;
    inputs.specular_ior = index;
    inputs.specular_color = studio.specular.rgb;
    inputs.specular_roughness = metal::sqrt(metal::sqrt(0.5F * (width.x + width.y)));
    inputs.specular_roughness_anisotropy = 1.0F - metal::sqrt(safe_div(width.y, width.x, 1.0F));
    inputs.coat_weight = sample.coat_weight;
    inputs.coat_color = sample.coat_transmission.rgb * studio.coat.rgb;
    inputs.coat_roughness = sample.coat_roughness;
    inputs.coat_roughness_anisotropy = studio.coat.w;
    inputs.coat_anisotropy_rotation_cos_sin = studio.coat_rotation;
    inputs.coat_ior = finish.coat_ior;
    inputs.coat_darkening = finish.coat_darkening;
    inputs.fuzz_weight = sample.sheen;
    inputs.fuzz_color = studio.fuzz.rgb;
    inputs.fuzz_roughness = studio.fuzz.w;
    inputs.thin_film_weight = finish.film.strength;
    inputs.thin_film_ior = finish.film.refractive_index;
    inputs.thin_film_thickness = finish.film.thickness;
    inputs.geometry_basis = frame(relief.substrate);
    inputs.geometry_coat_basis = frame(relief.coat);
    const auto lobes = openpbr::openpbr_prepare(inputs, float3(1.0F), openpbr::OpenPBR_BaseRgbWavelengths_nm, studio.specular.w, studio.view.xyz);
    return studio_radiance(studio, lobes, field.lights(), horizon);
}
