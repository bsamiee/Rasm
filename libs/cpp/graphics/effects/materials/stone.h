#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/aggregate.h"

struct Stone {
    shader_stone record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const auto orientation = [](const float2 angles) {
            const auto strike = rotation(angles.x);
            const float2 dip = bearing(angles.y);
            return metal::float3x3(float3(strike[0] * dip.x, dip.y), float3(strike[1], 0.0F), float3(-strike[0] * dip.y, dip.x));
        };
        const auto frame = orientation(record.cut_angles);
        const float2 panel = at.point.xy / record.slab;
        const float2 cut = metal::floor(panel);
        const bool paired = record.bookmatched != 0U;
        const float reflection = metal::select(1.0F, -1.0F, paired && metal::fract(0.5F * cut.x) > 0.0F);
        const float crosscut = record.slab.x * (0.5F + reflection * (panel.x - cut.x - 0.5F));
        const float3 block(metal::select(at.point.x, crosscut, paired), at.point.yz + cut.yx * record.cut_spacing);
        const metal::float3x3 cut_frame(frame[0] * reflection, frame[1], frame[2]);
        const Surface_location stock{frame * block, cut_frame * at.dx, cut_frame * at.dy};
        const auto tangents = surface_axes(stock);
        const auto to_chart = metal::transpose(metal::any(tangents[2] != 0.0F) ? tangents : cut_frame);
        const auto fabric = orientation(record.vein_angles);
        const auto to_fabric = metal::transpose(fabric);
        const float pitch = record.vein_scale;
        const Surface_location bedding{to_fabric * stock.point / pitch, to_fabric * stock.dx / pitch, to_fabric * stock.dy / pitch};
        const uint seed = field.finish.seed;
        const auto sample_bedding = [&](const float3 frequency, const uint stream) {
            const Surface_location local{bedding.point * frequency, bedding.dx * frequency, bedding.dy * frequency};
            const float visible = detail_weight(local.footprint());
            return visible > 0.0F ? visible * gradient_noise_slope(local.point, branch(seed, stream)) * float4(frequency, 1.0F) : float4(0.0F);
        };
        const float4 strain = sample_bedding(float3(0.5F, 0.75F, 0.5F), 1U);
        const float4 fold = sample_bedding(float3(0.5F, 0.375F, 0.25F), 2U) + 0.25F * sample_bedding(float3(2.0F, 1.5F, 1.0F), 3U);
        const float cloud = metal::mix(strain.w, fold.w, 1.0F / 3.0F);
        const float4 parent = float4(1.0F, 0.0F, 0.0F, bedding.point.x) + record.vein_bend * fold;
        const float opening = metal::max(0.0F, 0.23F + strain.w);
        const float close = 1.0F + opening * opening;
        const float4 splay = (1.35F * opening / close) * float4((2.0F / close) * strain.xyz, opening);

        struct Fracture {
            float coverage;
            float relief;
            float variance;
            float halo;
            float2 direction;
        };

        const auto vein_to_chart = to_chart * fabric;
        const auto fracture = [&](const float4 phase, const float aperture) -> Fracture {
            const float radius = metal::clamp(0.5F * aperture * record.vein_width * metal::length(phase.xyz) / pitch, 0.0F, 0.5F);
            const float2 steps = bedding.differential(phase.xyz);
            const float4 core = Band_profile{radius}(phase.w, steps);
            const float halo = Band_profile{metal::min(0.5F, 2.0F * radius)}(phase.w, steps).x - core.x;
            const float2 across = (vein_to_chart * phase.xyz).xy / pitch;
            const float relief = metal::saturate(aperture);
            const float slope = safe_div(metal::length_squared(relief * across), 2.0F * radius * radius);
            const float coverage = metal::mix(core.y, core.x, record.sharpness / (1.0F + record.sharpness));
            return {coverage, relief * core.y, slope * metal::max(0.0F, core.w - core.z * core.z), metal::max(0.0F, halo), axial_moment(safe_normalize(float2(-across.y, across.x)))};
        };
        const auto major = fracture(parent, 4.0F * opening / (1.0F + opening));
        const auto minor = fracture(parent - splay, 0.65F * opening);
        const float2 coverage(major.coverage, (1.0F - major.coverage) * minor.coverage);
        const float veins = coverage.x + coverage.y;
        const float contact = metal::min(1.0F - veins, metal::max(major.halo, minor.halo));
        const float mineral_scale = record.mineral_scale > 0.0F ? record.mineral_scale : 0.01F * pitch;
        const Surface_location grains{stock.point / mineral_scale, stock.dx / mineral_scale, stock.dy / mineral_scale};
        const float visible = detail_weight(grains.footprint());
        const float micro_slope = record.mineral_relief / mineral_scale;
        constexpr float boundary = 0.13F;
        const float4 crystal_mean = boundary * (Band_profile::primitive(1.0F) - Band_profile::primitive(-1.0F));
        const auto crystal = [&] {
            return cell_ranked(grains.point, 2.0F, 0.82F, branch(seed, 4U), [&](const Noise_sample first, const Noise_sample next) {
                const float3 normal = safe_normalize(next.site.xyz - first.site.xyz);
                const float distance = metal::dot(0.5F * (first.site.xyz + next.site.xyz) - grains.point, normal);
                const float2 steps = grains.differential(-normal);
                const float period = 1.0F + 2.0F * metal::abs(distance) + metal::dot(metal::abs(steps), float2(1.0F));
                const float4 edge = Band_profile{boundary / period}(distance / period, steps / period);
                const auto tone = [&](const Noise_sample grain) { return 2.0F * white(grain.site, branch(seed, 5U)).w - 1.0F; };
                const float area = footprint_half_plane(distance, steps);
                const float mark = metal::mix(tone(first), tone(next), area);
                const float tangent = metal::length_squared((to_chart * normal).xy);
                const float variance = 0.5F * tangent * metal::max(0.0F, edge.w - edge.z * edge.z) / (boundary * boundary);
                const float tint = mark * (1.0F - edge.y);
                return float3(tint, tint - 0.5F * (edge.y - crystal_mean.y), variance * (mark + 0.5F) * (mark + 0.5F));
            });
        };
        const float3 mineral = visible > 0.0F && (record.mineral_contrast != 0.0F || record.mineral_relief != 0.0F) ? crystal() : float3(0.0F);
        const float trans = 1.0F - veins;
        const float impurities = metal::smoothstep(-0.22F, 0.52F, cloud);
        const float4 matrix_tone = metal::mix(premultiply(record.ground), premultiply(record.cloud), impurities + (1.0F - impurities) * contact);
        const float4 ground = matrix_tone * float4(float3(metal::max(0.0F, 1.0F + record.mineral_contrast * visible * mineral.x)), 1.0F);
        const float4 pigment = ground * trans + premultiply(record.vein, veins);
        const float relief = major.relief + (1.0F - major.relief) * minor.relief;
        const float2 exposed = 1.0F - float2(minor.relief, major.relief);
        const float crystal_spread = (7.0F / 36.0F) * crystal_mean.w / (boundary * boundary);
        const float variance = record.vein_relief * record.vein_relief * metal::dot(exposed * exposed, float2(major.variance, minor.variance))
                               + trans * micro_slope * micro_slope * metal::mix(crystal_spread, mineral.z, visible * visible);
        const float roughness = phase_roughness(field.finish.roughness, record.vein_roughness, veins + 0.25F * contact, variance);
        const float height = trans * visible * record.mineral_relief * mineral.y + record.vein_relief * relief;
        return field.built(unpremultiply(pigment), height, roughness, float4(veins, cloud, major.coverage, minor.coverage), coverage.x * major.direction + coverage.y * minor.direction);
    }
};

static inline auto material_orientation(const Stone, const float2 moment, const metal::float3x3) -> float2 { return moment; }

struct Terrazzo {
    shader_terrazzo record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        struct Grades {
            Aggregate_moments chips;
            float coarse;
            float share;
        };

        const auto packed = [&] {
            const device float4* const palette = field.items<float4>();
            const float wear = 1.0F - record.wear;
            const float relief = record.chip_relief * wear * wear;
            const float grade = record.grading;
            const float fine = 1.0F - grade;
            const float largest = 0.5F * record.largest_chip;
            const float ratio = record.smallest_chip / record.largest_chip;
            const float3 shares = metal::select(float3(grade * grade, 2.0F * grade * fine, fine * fine), float3(1.0F, 0.0F, 0.0F), ratio == 1.0F);
            const auto mean = [&] {
                const auto sum = [&](const uint index, const float4 value) { return value + premultiply(palette[index]); };
                return fold(0U, record.chips, 1U, float4(0.0F), sum) / float(record.chips);
            };
            const auto band = [&](const uint index, const Grades held) {
                const auto section = [&] {
                    constexpr float bands = 3.0F;
                    const float2 radii = largest * metal::pow(float2(ratio), (float(index) + float2(1.0F, 0.0F)) / bands);
                    const float requested = safe_div(record.density * shares[index], 1.0F - record.density * held.share);
                    const float intensity = metal::select(-metal::log(metal::max(metal::exp(-4.0F), 1.0F - requested)), requested, requested < 0x1p-12F);
                    const float pitch = metal::powr(Aggregate_particle::volume(radii, record.angularity) / intensity, 1.0F / 3.0F);
                    const uint seed = branch(field.finish.seed, index + 5U);
                    const Aggregate_stock stock{radii, pitch, 1.0F, record.angularity, -FLT_MAX, 0.0F, seed};
                    const auto color = [&](const float4 mark, const float3 point, const float width, const float) {
                        const uint chip = metal::min(uint(mark.x * float(record.chips)), record.chips - 1U);
                        const float mineral = filtered_gradient(point * 6.0F + 13.0F * mark.yzw, 6.0F * width, branch(seed, 6U));
                        const float tint = 1.0F + 0.16F * (2.0F * mark.z - 1.0F) + 0.17F * wear * mineral;
                        return premultiply(palette[chip] * float4(float3(tint), 1.0F));
                    };
                    const auto chips = stock.section(at, float2(0.0F), relief, color, mean);
                    return Grades{held.chips.over(chips), held.coarse + float(index == 0U) * chips.coverage.x, held.share + shares[index]};
                };
                return shares[index] > 0.0F ? section() : held;
            };
            return fold(0U, 3U, 1U, Grades{}, band);
        };
        const auto grades = record.density > 0.0F && record.chips > 0U ? packed() : Grades{};
        const auto chips = grades.chips;
        const float coverage = metal::saturate(chips.coverage.x);
        const float coarse = metal::min(coverage, grades.coarse);
        const float4 pigment = chips.pigment + premultiply(record.binder, 1.0F - coverage);
        const float variance = 0.5F * metal::max(0.0F, chips.energy - metal::length_squared(chips.slope));
        const float roughness = phase_roughness(field.finish.roughness, record.chip_roughness, safe_div(chips.pigment.a, pigment.a), variance);
        return field.built(unpremultiply(pigment), chips.height, roughness, float4(coverage, coarse, coverage - coarse, 1.0F - coverage), float2(0.0F));
    }
};

#endif
