#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/field.h"
#include "graphics/effects/materials/profiles.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Paper {
    shader_paper record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float lift = 0.13F * record.scale;
        const float width = 5.0F * record.scale;
        const device shader_paper_fold* const folds = field.items<shader_paper_fold>();
        const auto crease = [&](const uint index, const metal::float3x3 accumulated) {
            const shader_paper_fold profile = folds[index];
            const float2 normal = bearing(profile.angle);
            const float position = metal::dot(at.point.xy - profile.center, normal) / width;
            const float2 steps = at.differential(float3(normal, 0.0F)) / width;
            const float4 moments = Band_profile{1.0F}.isolated(position, steps);
            const float3 ridge(normal * moments.z / width, moments.y);
            const float slope = lift * profile.relief / width;
            const float power = slope * slope * metal::max(0.0F, metal::fma(-moments.z, moments.z, moments.w));
            return accumulated + metal::float3x3(profile.relief * ridge, metal::abs(profile.relief) * ridge, float3(-power * axial_moment(normal), power));
        };
        const auto folded = fold(0U, record.folds, 1U, metal::float3x3(0.0F), crease);
        const float pressed = metal::saturate(folded[1].z);
        const float2 pressure_slope = folded[1].xy * float(pressed < 1.0F);
        const auto pulp = [&](const float2 frequency, const uint stream, const float strength) {
            const float2 scale = frequency / record.scale;
            const float response = detail_weight(planar_width(at, scale));
            const float3 signal = response > 0.0F && strength != 0.0F ? strength * response * gradient_noise_slope(at.point.xy * scale, branch(field.finish.seed, stream)).xyw : float3(0.0F);
            const float2 slope = 0.5F * lift * strength * scale;
            return metal::float2x3(signal * float3(scale, 1.0F), float3(slope * slope, 1.0F - response * response));
        };
        const auto formation = pulp(float2(0.15F, 0.27F), 0U, 0.45F * record.fiber);
        const auto fibers = pulp(float2(0.35F, 4.5F), 1U, record.fiber);
        const auto tooth = pulp(float2(2.3F, 2.8F), 2U, record.tooth);
        const float pack = metal::clamp(1.0F + (0.55F / 0.45F) * formation[0].z, 0.45F, 1.55F);
        const float2 pack_slope = (0.55F / 0.45F) * formation[0].xy * float(pack > 0.45F && pack < 1.55F);
        const float2 press_loss(0.4F, 0.8F);
        const float2 packing = pack * (1.0F - press_loss * pressed);
        const auto compressed = [&](const float3 residue, const uint layer) {
            const float2 gain_slope = pack_slope * (1.0F - press_loss[layer] * pressed) - pack * press_loss[layer] * pressure_slope;
            return packing[layer] * residue + float3(residue.z * gain_slope, 0.0F);
        };
        const float3 fiber = compressed(fibers[0], 0U);
        const float3 tooth_relief = compressed(tooth[0], 1U);
        const float2 wire_steps = float2(at.dx.y, at.dy.y) / record.laid;
        const float2 resolved = phase_detail(wire_steps);
        const auto laid = Wave_moments::sampled(period_product(at.point.y, 1.0F / record.laid), wire_steps, resolved.x * resolved.y);
        const float laid_height = 0.2F * record.fiber;
        const float laid_rate = math_tau * laid_height / record.laid * (1.0F - pressed);
        const float3 laid_sheet(float2(0.0F, laid_rate * laid.slope) - laid_height * laid.height * pressure_slope, laid_height * (1.0F - pressed) * laid.height);
        const float3 relief = formation[0] + fiber + tooth_relief + laid_sheet + folded[0];
        const float shade = metal::max(0.0F, 1.0F + 0.10F * formation[0].z + 0.04F * fiber.z + 0.015F * laid_sheet.z);
        const float2 laid_power(0.0F, lift * lift * laid_rate * laid_rate);
        const float2 fiber_power = fibers[1].xy * (packing.x * packing.x);
        const float2 tooth_power = tooth[1].xy * (packing.y * packing.y);
        const float2 power = formation[1].xy * formation[1].z + fiber_power * fibers[1].z + tooth_power * tooth[1].z + laid_power * laid.variance;
        const float2 texture = formation[1].xy + fiber_power + tooth_power + 0.5F * laid_power;
        const float2 direction = safe_div(folded[2].xy + float2(texture.y - texture.x, 0.0F), float2(folded[2].z + texture.x + texture.y));
        const float roughness = variance_roughness(field.finish.surface.roughness * (1.0F - 0.17F * pressed + 0.08F * tooth_relief.z), folded[2].z + power.x + power.y);
        return field.built(record.tint * float4(float3(shade), 1.0F), lift * relief.z, roughness)
            .marked(float4(fiber.z, tooth_relief.z, laid.height, folded[0].z))
            .oriented(direction)
            .sloped(float3(lift * relief.xy, 0.0F));
    }
};

#endif
