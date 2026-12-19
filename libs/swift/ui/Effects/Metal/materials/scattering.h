#pragma once

#include <metal_stdlib>

#include "graphics/effects/material.h"
#include "graphics/shading/geometry.h"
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
#include <openpbr.h>

}

static inline auto studio_radiance(const device shader_finish_studio& studio, const thread openpbr::OpenPBR_PreparedBsdf& lobes, const device shader_finish_light* lights) -> float3 {
    const metal::float3x3 colors(studio.sky.rgb * studio.sky.a, studio.horizon.rgb * studio.horizon.a, studio.strip.rgb * studio.strip.a);
    const auto evaluate = [&](const float3 ray) { return openpbr::openpbr_get_sum_of_diffuse_specular(openpbr::openpbr_eval(lobes, ray)); };
    const auto integrate = [&](const uint index, const float3 total) {
        const float stratum = (float(index) + 0.5F) / float(studio.samples);
        const float2 sequence = shading::progressive_sample(index, float2(0.5F));
        float3 direction;
        openpbr::OpenPBR_DiffuseSpecular weight;
        float density;
        uint lobe = openpbr::OpenPBR_BsdfLobeTypeNone;
        openpbr::openpbr_sample(lobes, float3(stratum, sequence), direction, weight, density, lobe);
        const bool valid = density > 0.0F;
        const auto throughput = valid ? openpbr::openpbr_get_sum_of_diffuse_specular(weight) : float3(0.0F);
        const float3 sky = valid && studio.environment > 0.0F ? studio_environment(direction, float2(0.0F, studio.environment), colors) : float3(0.0F);
        const auto emitter = [&](const uint slot, const float3 flux) {
            const shader_finish_light light = lights[slot];
            const float3 axis = light.direction.xyz;
            const auto extended = [&] {
                const float half_sine = metal::sin(0.5F * light.direction.w);
                const float width = 2.0F * half_sine * half_sine;
                const float area = math_tau * width;
                const float3 ray = shading::cone_sample(shading::basis(axis), 1.0F - width * stratum, sequence.x);
                const float3 direct = evaluate(ray) / (1.0F + area * openpbr::openpbr_pdf(lobes, ray));
                const bool inside = valid && metal::dot(axis, direction) >= 1.0F - width;
                const float measure = (lobe & openpbr::OpenPBR_BsdfLobeTypeSpecular) == 0U ? safe_div(1.0F, density) : 0.0F;
                return direct + (inside ? throughput / (measure + area) : float3(0.0F));
            };
            return flux + light.color.rgb * (light.direction.w > 0.0F ? extended() : evaluate(axis));
        };
        return total + fold(0U, studio.lights, 1U, throughput * sky, emitter);
    };
    return fold(0U, studio.samples, 1U, float3(0.0F), integrate) / float(studio.samples);
}
