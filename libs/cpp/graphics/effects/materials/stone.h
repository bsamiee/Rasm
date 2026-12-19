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
        const float3 block(metal::select(at.point.x, crosscut, paired), at.point.y, at.point.z + cut.x * record.cut_spacing);
        const metal::float3x3 cut_frame(frame[0] * reflection, frame[1], frame[2]);
        const Surface_location stock{frame * block, cut_frame * at.dx, cut_frame * at.dy};
        const auto tangents = surface_axes(stock);
        const auto to_chart = metal::transpose(metal::float3x3(metal::select(cut_frame[0], tangents[0], metal::any(tangents[2] != 0.0F)),
            metal::select(cut_frame[1], tangents[1], metal::any(tangents[2] != 0.0F)),
            metal::select(cut_frame[2], tangents[2], metal::any(tangents[2] != 0.0F))));
        const auto fabric = orientation(record.vein_angles);
        const float pitch = record.vein_scale;
        const uint seed = field.finish.seed;
        const auto texture = [&](const Surface_location site, const float3 frequency, const uint stream) {
            const Surface_location local{site.point * frequency, site.dx * frequency, site.dy * frequency};
            const float visible = detail_weight(local.footprint());
            return visible > 0.0F ? visible * gradient_noise_slope(local.point, stream) * float4(frequency, 1.0F) : float4(0.0F);
        };
        const auto bedding = [&](const metal::float3x3 axes) {
            const auto inverse = metal::transpose(axes);
            return Surface_location{inverse * stock.point / pitch, inverse * stock.dx / pitch, inverse * stock.dy / pitch};
        };
        const auto country = bedding(orientation(record.vein_angles + float2(-0.56F, 0.24F)));
        const float cloud = texture(country, float3(0.38F, 0.61F, 0.27F), branch(seed, 1U)).w;

        struct Fracture {
            float coverage;
            float relief;
            float variance;
            float halo;
            float2 direction;

            auto operator+(const Fracture other) const -> Fracture {
                return {coverage + other.coverage, relief + other.relief, variance + other.variance, halo + other.halo, direction + other.direction};
            }

            auto operator*(const float weight) const -> Fracture { return {coverage * weight, relief * weight, variance * weight, halo * weight, direction * weight}; }
        };

        const auto family = [&](const metal::float3x3 axes, const float2 span, const float aperture, const uint stream) {
            const auto section = bedding(axes);
            const auto seam = to_chart * axes;
            const float width = 0.5F * aperture * record.vein_width / pitch;
            const float sharpness = safe_div(record.sharpness, 1.0F + record.sharpness);
            const float visible = detail_weight(section.footprint());
            const float2 patch = section.point.yz / span;
            const float2 row = metal::floor(patch);
            const float4 bend = texture(section, float3(0.39F, 0.38F, 0.25F), branch(stream, 1U)) + 0.23F * texture(section, float3(1.7F, 1.3F, 1.0F), branch(stream, 2U));
            const float4 phase = float4(1.0F, 0.0F, 0.0F, section.point.x) + record.vein_bend * bend;
            const float trace = metal::floor(phase.w);
            const float radius = width * metal::length(phase.xyz);
            const auto local_band = [](const float distance, const float2 steps, const float half_width) {
                const float period = 2.0F * (metal::abs(distance) + half_width) + metal::dot(metal::abs(steps), float2(1.0F)) + 1.0F;
                return Band_profile{half_width / period}(distance / period, steps / period);
            };
            const auto sheet = [&](const uint neighbor, const Fracture held) {
                const float index = trace + (float(neighbor) - 1.0F);
                const float3 key(index, row);
                const float4 mark = white(key, stream);
                const float2 reach = metal::mix(float2(0.25F, 0.29F), float2(0.46F, 0.46F), white(key, branch(stream, 3U)).xy);
                const float2 p = (patch - row - 0.5F - 0.08F * (mark.yz - 0.5F)) / reach;
                const float cap = metal::saturate(1.0F - metal::length_squared(p));
                const float opening = metal::min(0.22F, radius * (0.37F + 1.26F * mark.w));
                const float rim = opening * cap * cap;
                const float distance = phase.w - index - 0.5F - 0.55F * (mark.x - 0.5F);
                const float3 gradient = float3(0.0F, (-4.0F * opening * cap) * p / (reach * span));
                const float relative = metal::clamp(safe_div(distance, rim), -1.0F, 1.0F);
                const float3 normal = phase.xyz - relative * gradient;
                const float2 steps = section.differential(normal);
                const float4 core = local_band(distance, steps, rim);
                const float halo = local_band(distance - rim * (mark.z - 0.15F), steps, 1.7F * rim).x - core.x;
                const float2 across = (seam * normal).xy / pitch;
                const float along = metal::length_squared(across);
                const float slope = safe_div(along, 2.0F * rim * rim);
                const float coverage = metal::mix(core.y, core.x, sharpness);
                const float2 direction = coverage * axial_moment(safe_normalize(float2(-across.y, across.x)));
                const Fracture found{coverage, core.y, slope * metal::max(0.0F, core.w - core.z * core.z), metal::max(0.0F, halo), direction};
                return held + found * (1.0F - held.coverage);
            };
            const float nominal = metal::min(0.22F, width);
            const float average = (2.0F * M_PI_F / 3.0F) * nominal * 0.355F * 0.375F;
            const float4 band = Band_profile::primitive(1.0F) - Band_profile::primitive(-1.0F);
            const float2 across = seam[0].xy;
            const float spread = safe_div(average * band.w * metal::length_squared(across), 4.0F * pitch * pitch * nominal * nominal);
            const Fracture mean{
                average * metal::mix(0.5F * band.y, 1.0F, sharpness), 0.5F * average * band.y, spread, 0.7F * average, average * axial_moment(safe_normalize(float2(-across.y, across.x)))
            };
            return visible > 0.0F && width > 0.0F ? fold(0U, 3U, 1U, Fracture{}, sheet) * visible + mean * (1.0F - visible) : mean;
        };
        const auto major = family(fabric, float2(7.0F, 4.5F), 1.25F, branch(seed, 2U));
        const float angle = (white(float3(0.0F), branch(seed, 3U)).x - 0.5F) * 0.38F;
        const auto minor = family(fabric * orientation(float2(0.46F + angle, -0.29F)), float2(4.3F, 3.0F), 0.45F, branch(seed, 3U));
        const float2 coverage((1.0F - minor.coverage) * major.coverage, minor.coverage);
        const float veins = coverage.x + coverage.y;
        const float contact = metal::min(1.0F - veins, metal::max(major.halo, minor.halo));
        const float mineral_scale = record.mineral_scale > 0.0F ? record.mineral_scale : 0.01F * pitch;
        const Surface_location grains{stock.point / mineral_scale, stock.dx / mineral_scale, stock.dy / mineral_scale};
        const float visible = detail_weight(grains.footprint());
        const float micro_slope = record.mineral_relief / mineral_scale;
        constexpr float boundary = 0.13F;
        const float4 crystal_mean = boundary * (Band_profile::primitive(1.0F) - Band_profile::primitive(-1.0F));
        const auto crystal = [&] {
            constexpr float jitter = 0.82F;
            const uint lattice_seed = branch(seed, 4U);
            const auto first = cell_ranked(grains.point, 2.0F, jitter, lattice_seed, [](const Noise_sample nearest, const Noise_sample) { return nearest.site; });
            const auto lattice = lattice_split(first);
            const float3 local = grains.point - first.xyz;
            const float reach = metal::length(local);
            const auto bisect = [&](const Noise_sample held, const float4 step) {
                const float3 nearest = metal::clamp(lattice.local.xyz - step.xyz, 0.0F, jitter);
                const float limit = 2.0F * (held.value + reach);
                const auto candidate = [&] {
                    const float4 site = cell_site(lattice.cell, step, 3, jitter, lattice_seed);
                    const float3 delta = site.xyz - lattice.local.xyz;
                    const float distance = metal::dot(0.5F * delta - local, safe_normalize(delta));
                    return distance < held.value ? Noise_sample{distance, lattice.origin + site} : held;
                };
                const bool reachable = metal::any(step.xyz != 0.0F) && metal::length_squared(step.xyz + nearest - lattice.local.xyz) <= limit * limit;
                return reachable ? candidate() : held;
            };
            const auto wall = lattice_fold<5>(Noise_sample{FLT_MAX, first}, 3, bisect, [](const Noise_sample value) { return value; });
            const float3 normal = safe_normalize(wall.site.xyz - first.xyz);
            const float2 steps = grains.differential(-normal);
            const float period = 1.0F + 2.0F * metal::abs(wall.value) + metal::dot(metal::abs(steps), float2(1.0F));
            const float4 edge = Band_profile{boundary / period}(wall.value / period, steps / period);
            const auto tone = [&](const float4 grain) { return 2.0F * white(grain, branch(seed, 5U)).w - 1.0F; };
            const float mark = metal::mix(tone(first), tone(wall.site), footprint_half_plane(wall.value, steps));
            const float tangent = metal::length_squared((to_chart * normal).xy);
            const float variance = 0.5F * tangent * metal::max(0.0F, edge.w - edge.z * edge.z) / (boundary * boundary);
            const float tint = mark * (1.0F - edge.y);
            return float3(tint, tint - 0.5F * (edge.y - crystal_mean.y), variance * (mark + 0.5F) * (mark + 0.5F));
        };
        const float3 mineral = visible > 0.0F && (record.mineral_contrast != 0.0F || record.mineral_relief != 0.0F) ? crystal() : float3(0.0F);
        const float trans = 1.0F - veins;
        const float impurities = metal::smoothstep(-0.22F, 0.52F, cloud);
        const float4 matrix_tone = metal::mix(premultiply(record.ground), premultiply(record.cloud), impurities + (1.0F - impurities) * safe_div(contact, trans));
        const float4 ground = matrix_tone * float4(float3(metal::max(0.0F, 1.0F + record.mineral_contrast * visible * mineral.x)), 1.0F);
        const float4 pigment = ground * trans + premultiply(record.vein, veins);
        const float relief = minor.relief + (1.0F - minor.coverage) * major.relief;
        const float lithic = 1.0F - minor.coverage;
        const float crystal_spread = (7.0F / 36.0F) * crystal_mean.w / (boundary * boundary);
        const float variance = record.vein_relief * record.vein_relief * (lithic * lithic * major.variance + minor.variance)
                               + trans * micro_slope * micro_slope * metal::mix(crystal_spread, mineral.z, visible * visible);
        const float roughness = phase_roughness(field.finish.roughness, record.vein_roughness, veins + 0.25F * contact, variance);
        const float height = trans * visible * record.mineral_relief * mineral.y + record.vein_relief * relief;
        return field.built(unpremultiply(pigment), height, roughness, float4(veins, cloud, major.coverage, minor.coverage), (1.0F - minor.coverage) * major.direction + minor.direction);
    }
};

static inline auto material_orientation(const Stone, const float2 moment, const metal::float3x3) -> float2 { return moment; }

struct Terrazzo {
    shader_terrazzo record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float density = metal::saturate(record.density);
        const float largest = 0.5F * record.largest_chip;
        const bool populated = density > 0.0F && largest > 0.0F && record.chips > 0U;
        return populated ? section(field, at, largest, density) : field.built(record.binder, 0.0F, field.finish.roughness, float4(0.0F, 0.0F, 0.0F, 1.0F), float2(0.0F));
    }

    auto section(const Material_field field, const Surface_location at, const float largest, const float density) const -> Surface_material {
        const device float4* const palette = field.items<float4>();
        const float wear = 1.0F - metal::saturate(record.wear);
        const float grade = metal::saturate(record.grading);
        const float fine = 1.0F - grade;
        const float ratio = metal::clamp(0.5F * record.smallest_chip / largest, FLT_MIN, 1.0F);
        const float3 shares = metal::select(float3(grade * grade, 2.0F * grade * fine, fine * fine), float3(1.0F, 0.0F, 0.0F), ratio == 1.0F);
        const float intensity = Aggregate_stock::intensity(density);
        const float angularity = metal::saturate(record.angularity);
        constexpr uint bands = 3U;
        const auto stocks = fold(0U, bands, 1U, metal::array<Aggregate_stock, bands>{}, [&](const uint index, metal::array<Aggregate_stock, bands> held) {
            const float2 radii = largest * metal::pow(float2(ratio), (float(index) + float2(1.0F, 0.0F)) / float(bands));
            held[index] = Aggregate_stock::graded(radii, intensity * shares[index], FLT_MAX, angularity, -INFINITY, float2(0.0F), branch(field.finish.seed, index + 5U), 0U);
            return held;
        });
        const float4 average = fold(0U, record.chips, 1U, float4(0.0F), [&](const uint index, const float4 sum) { return sum + premultiply(palette[index]); }) / float(record.chips);
        const auto color = [&](const uint index, const float4 mark, const float3 point, const float width, const float) {
            const uint chip = metal::min(uint(mark.x * float(record.chips)), record.chips - 1U);
            const float mineral = filtered_gradient(point * 6.0F + 13.0F * mark.yzw, 6.0F * width, branch(stocks[index].seed, 13U));
            const float tint = 1.0F + 0.16F * (2.0F * mark.z - 1.0F) + 0.17F * wear * mineral;
            return premultiply(palette[chip] * float4(float3(tint), 1.0F));
        };
        const auto chips = aggregate_section(stocks, at, float2(0.0F), record.chip_relief * wear * wear, color, [&](const uint) { return average; });
        const float coverage = metal::saturate(chips.coverage.x + chips.coverage.y);
        const float4 pigment = chips.pigment + premultiply(record.binder, 1.0F - coverage);
        const float variance = 0.5F * metal::max(0.0F, chips.energy - metal::length_squared(chips.slope));
        const float roughness = phase_roughness(field.finish.roughness, record.chip_roughness, coverage, variance);
        return field.built(unpremultiply(pigment), chips.height, roughness, float4(coverage, chips.coverage.xy, 1.0F - coverage), float2(0.0F));
    }
};

#endif
