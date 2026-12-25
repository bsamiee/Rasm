#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/grains.h"
#include "graphics/effects/materials/profiles.h"
#include "graphics/shading/voronoi.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Stone {
    shader_stone record;

    auto section(const Material_field field, const Surface_location at, const Surface_location pixel, const float cut) const -> Surface_material {
        const auto orientation = [](const float2 angles) {
            const auto strike = rotation(angles.x);
            const float2 dip = bearing(angles.y);
            return metal::float3x3(float3(strike[0] * dip.x, dip.y), float3(strike[1], 0.0F), float3(-strike[0] * dip.y, dip.x));
        };
        const auto frame = orientation(record.cut_angles);
        const bool paired = record.bookmatched != 0U;
        const float reflection = metal::select(1.0F, -1.0F, paired && metal::fract(0.5F * cut) > 0.0F);
        const float across_slab = metal::fma(-cut, record.slab.x, at.point.x);
        const float crosscut = reflection > 0.0F ? across_slab : record.slab.x - across_slab;
        const float3 block(metal::select(at.point.x, crosscut, paired), at.point.y, metal::fma(cut, record.cut_spacing, at.point.z));
        const metal::float3x3 cut_frame(frame[0] * reflection, frame[1], frame[2]);
        const Surface_location stock{frame * block, cut_frame * at.dx, cut_frame * at.dy};
        const auto tangents = surface_axes(cut_frame * pixel);
        const auto to_chart = metal::transpose(metal::any(tangents[2] != 0.0F) ? tangents : cut_frame);
        const auto fabric = orientation(record.vein_angles);
        const float pitch = record.vein_scale;
        const uint seed = field.finish.seed;
        const auto bedding = [&](const metal::float3x3 axes) { return metal::transpose(axes) * stock * float3(1.0F / pitch); };
        const auto country = bedding(orientation(record.vein_angles + float2(-0.56F, 0.24F))) * float3(0.38F, 0.61F, 0.27F);
        const float cloud = filtered_gradient(country.point, country.footprint(), branch(seed, 1U));
        const float4 band = Band_profile::primitive(2.0F);
        const float sharpness = safe_div(record.sharpness, 1.0F + record.sharpness);
        const auto direction = [](const float2 across) { return -axial_moment(safe_normalize(across)); };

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
            constexpr float2 shortest(0.25F, 0.29F);
            constexpr float2 longest(0.46F);
            constexpr float variation = 0.63F;
            constexpr float offset = 0.55F;
            constexpr float halo_width = 1.7F;
            constexpr float halo_shift = 0.15F;
            const auto section = bedding(axes);
            const auto seam = to_chart * axes;
            const float width = 0.5F * aperture * metal::max(record.vein_width, 0.0F) / pitch;
            const float visible = width > 0.0F ? detail_weight(section.footprint()) : 0.0F;
            const float2 patch = section.point.yz / span;
            const float2 row = metal::floor(patch);
            const auto texture = [&](const float3 frequency, const uint layer) {
                const auto local = section * frequency;
                const float weight = detail_weight(local.footprint());
                return weight > 0.0F ? weight * gradient_noise_slope(local.point, branch(stream, layer)) * float4(frequency, 1.0F) : float4(0.0F);
            };
            const float4 bend = visible > 0.0F && record.vein_bend != 0.0F ? texture(float3(0.39F, 0.38F, 0.25F), 1U) + 0.23F * texture(float3(1.7F, 1.3F, 1.0F), 2U) : float4(0.0F);
            const float4 phase = float4(1.0F, 0.0F, 0.0F, section.point.x) + record.vein_bend * bend;
            const float trace = metal::floor(phase.w);
            const float center = metal::fract(phase.w) - 0.5F;
            const float radius = width * metal::length(phase.xyz);
            const auto sheet = [&](const float neighbor, const Fracture held) {
                const float3 key(trace + neighbor, row);
                const float4 mark = white(key, stream);
                const float2 reach = metal::mix(shortest, longest, white(key, branch(stream, 3U)).xy);
                const float2 p = (patch - row - 0.5F - 0.08F * (mark.yz - 0.5F)) / reach;
                const float cap = metal::saturate(1.0F - metal::length_squared(p));
                const float opening = radius * (1.0F - variation + 2.0F * variation * mark.w);
                const float rim = opening * cap * cap;
                const float distance = center - neighbor - offset * (mark.x - 0.5F);
                const float3 gradient = float3(0.0F, (-4.0F * opening * cap) * p / (reach * span));
                const float relative = metal::clamp(safe_div(distance, rim), -1.0F, 1.0F);
                const float3 normal = phase.xyz - relative * gradient;
                const float2 steps = section.differential(normal);
                const float4 core = Band_profile{rim}.isolated(distance, steps);
                const float halo = Band_profile{halo_width * rim}.isolated(distance - rim * (mark.z - halo_shift), steps).x - core.x;
                const float2 across = (seam * normal).xy / pitch;
                const float slope = safe_div(metal::length_squared(across), 2.0F * rim * rim);
                const float coverage = metal::mix(core.y, core.x, sharpness);
                const Fracture found{coverage, core.y, slope * metal::max(0.0F, metal::fma(-core.z, core.z, core.w)), metal::max(0.0F, halo), coverage * direction(across)};
                return held + found * (1.0F - held.coverage);
            };
            const auto resolved = [&] {
                const float footprint = 0.5F * metal::dot(metal::abs(section.differential(phase.xyz)), float2(1.0F));
                const float2 transverse = 0.5F * (metal::abs(section.dx.yz) + metal::abs(section.dy.yz)) / (span * shortest);
                const float spread = (8.0F / 3.0F) * metal::rsqrt(3.0F) * metal::length(transverse);
                const float bound = 0.5F * offset + footprint + radius * (1.0F + variation) * (halo_width + 1.0F - halo_shift + spread);
                const float first = metal::ceil(center - bound);
                const uint count = uint(metal::clamp(metal::floor(center + bound) - first + 1.0F, 0.0F, 64.0F));
                return fold(0U, count, 1U, Fracture{}, [&](const uint i, const Fracture held) { return sheet(first + float(i), held); }, [](const Fracture held) { return held.coverage < 1.0F; });
            };
            const float2 reach = 0.5F * (shortest + longest);
            const float average = (math_tau / 3.0F) * width * reach.x * reach.y;
            const float2 across = seam[0].xy;
            const float spread = safe_div(average * band.w * metal::length_squared(across), 4.0F * pitch * pitch * width * width);
            const float coverage = metal::saturate(average * metal::mix(0.5F * band.y, 1.0F, sharpness));
            const Fracture mean{coverage, metal::saturate(0.5F * average * band.y), spread, (halo_width - 1.0F) * average, coverage * direction(across)};
            return crossfade(visible, resolved, [&] { return mean; });
        };
        const auto major = family(fabric, float2(7.0F, 4.5F), 1.25F, branch(seed, 2U));
        const float angle = (white(float3(0.0F), branch(seed, 3U)).x - 0.5F) * 0.38F;
        const auto minor = family(fabric * orientation(float2(0.46F + angle, -0.29F)), float2(4.3F, 3.0F), 0.45F, branch(seed, 3U));
        const float lithic = 1.0F - minor.coverage;
        const float veins = metal::fma(lithic, major.coverage, minor.coverage);
        const float contact = metal::min(1.0F - veins, metal::max(major.halo, minor.halo));
        const float mineral_scale = record.mineral_scale > 0.0F ? record.mineral_scale : 0.01F * pitch;
        const auto grains = stock * float3(1.0F / mineral_scale);
        const float visible = detail_weight(grains.footprint());
        const float micro_slope = record.mineral_relief / mineral_scale;
        constexpr float boundary = 0.13F;
        const float4 crystal_mean = boundary * band;
        const auto crystal = [&] {
            constexpr float jitter = 0.82F;
            const uint lattice_seed = branch(seed, 4U);
            const Cell_lattice lattice{grains.point, jitter, lattice_seed};
            const Voronoi_site first = voronoi_nearest(lattice, 2.0F);
            const auto [wall, neighbor] = voronoi_edge(lattice, first);
            const float3 normal = wall.normal.xyz;
            const float2 steps = grains.differential(-normal);
            const float4 edge = Band_profile{boundary}.isolated(wall.distance, steps);
            const uint tone_seed = branch(seed, 5U);
            const auto tone = [&](const int4 grain) { return 2.0F * unit_draws(grain, tone_seed).w - 1.0F; };
            const float mark = metal::mix(tone(first.cell), tone(neighbor), box_positive(-wall.distance, steps).x);
            const float tangent = metal::length_squared((to_chart * normal).xy);
            const float variance = 0.5F * tangent * metal::max(0.0F, metal::fma(-edge.z, edge.z, edge.w)) / (boundary * boundary);
            const float tint = mark * (1.0F - edge.y);
            return float3(tint, tint - 0.5F * (edge.y - crystal_mean.y), variance * (mark + 0.5F) * (mark + 0.5F));
        };
        const float3 mineral = visible > 0.0F && (record.mineral_contrast != 0.0F || record.mineral_relief != 0.0F) ? crystal() : float3(0.0F);
        const float trans = 1.0F - veins;
        const float impurities = metal::smoothstep(-0.22F, 0.52F, cloud);
        const float4 matrix_tone = metal::mix(premultiply(record.ground), premultiply(record.cloud), impurities + (1.0F - impurities) * safe_div(contact, trans));
        const float4 ground = matrix_tone * float4(float3(metal::max(0.0F, 1.0F + record.mineral_contrast * visible * mineral.x)), 1.0F);
        const float4 pigment = ground * trans + premultiply(record.vein, veins);
        const float relief = metal::fma(lithic, major.relief, minor.relief);
        const float crystal_spread = (7.0F / 36.0F) * crystal_mean.w / (boundary * boundary);
        const float variance = record.vein_relief * record.vein_relief * (lithic * lithic * major.variance + minor.variance)
                               + trans * micro_slope * micro_slope * metal::mix(crystal_spread, mineral.z, visible * visible);
        const float roughness = phase_roughness(field.finish.surface.roughness, record.vein_roughness, veins + 0.25F * contact, variance);
        const float height = trans * visible * record.mineral_relief * mineral.y + record.vein_relief * relief;
        return field.built(unpremultiply(pigment), height, roughness).marked(float4(veins, cloud, major.coverage, minor.coverage)).oriented(lithic * major.direction + minor.direction);
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float pitch = record.slab.x;
        const auto footprint = chart_footprint(at) / float2(pitch, 1.0F);
        const float cut = metal::floor(footprint.center.x);
        const float reach = 0.5F * footprint.span().x;
        const float local = footprint.center.x - cut;
        const bool paired = record.bookmatched != 0U;
        const bool crossed = (paired || record.cut_spacing != 0.0F) && (local < reach || local + reach > 1.0F);
        const auto raw = field.untinted();
        const auto stock = [&](const Surface_location site, const float index) {
            const auto material = section(raw, site, at, index);
            return metal::float3x4(premultiply(material.color()), material.features, float4(material.heights.x, roughness_variance(material.surface.roughness), material.orientation));
        };
        const auto sampled = [&] {
            const float first = metal::floor(local - reach);
            const uint count = uint(metal::clamp(metal::ceil(local + reach) - first, 0.0F, 64.0F));
            const Chart_footprint phase{float2(local, 0.0F), footprint.dx, footprint.dy};
            const auto sample = [&](const uint index, const metal::float3x4 sum) {
                const float lower = first + float(index);
                const auto portion = phase.clipped(at, float2(lower, -FLT_MAX), float2(lower + 1.0F, FLT_MAX));
                return portion.area > 0.0F ? sum + portion.area * stock(portion.at, cut + lower) : sum;
            };
            return fold(0U, count, 1U, metal::float3x4(0.0F), sample);
        };
        const auto averaged = [&] {
            const float compact = paired ? metal::min(1.0F, safe_div(0.5F, reach, 1.0F)) : 1.0F;
            const float3 gradient(compact - 1.0F, 0.0F, record.cut_spacing / pitch);
            const Surface_location bulk{at.point, at.dx + gradient * at.dx.x, at.dy + gradient * at.dy.x};
            const auto opened = [&] {
                const float2 steps(footprint.dx.x, footprint.dy.x);
                const float phase = 0.5F * (footprint.center.x - 0.5F);
                const float share = Band_profile{0.25F}(phase, 0.5F * steps).x;
                const float even = 2.0F * metal::floor(0.5F * cut);
                const auto leaf = [&](const float index) {
                    const float shift = (index - cut + 0.5F - local) * pitch;
                    return stock({bulk.point + float3(shift, 0.0F, 0.0F), bulk.dx, bulk.dy}, index);
                };
                return crossfade(share, [&] { return leaf(even); }, [&] { return leaf(even + 1.0F); });
            };
            return paired ? opened() : stock(bulk, cut);
        };
        const auto filtered = [&] {
            const auto moments = crossfade(detail_weight(0.5F * reach), sampled, averaged);
            return field.built(unpremultiply(moments[0]), moments[2].x, variance_roughness(moments[2].y)).marked(moments[1]).oriented(moments[2].zw);
        };
        return crossed ? filtered() : section(field, at, at, cut);
    }
};

static inline auto material_orientation(const Stone, const float2 moment, const metal::float3x3) -> float2 { return moment; }

struct Terrazzo {
    shader_terrazzo record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float density = metal::saturate(record.density);
        const float largest = 0.5F * record.largest_chip;
        const bool populated = density > 0.0F && largest > 0.0F && record.chips > 0U;
        return populated ? section(field, at, largest, density) : field.built(record.binder, 0.0F, field.finish.surface.roughness).marked(float4(0.0F, 0.0F, 0.0F, 1.0F)).oriented(float2(0.0F));
    }

    auto section(const Material_field field, const Surface_location at, const float largest, const float density) const -> Surface_material {
        const device float4* const palette = field.items<float4>();
        const float wear = 1.0F - metal::saturate(record.wear);
        const float grade = metal::saturate(record.grading);
        const float fine = 1.0F - grade;
        const float ratio = metal::clamp(0.5F * record.smallest_chip / largest, FLT_MIN, 1.0F);
        const float3 shares = metal::select(float3(grade * grade, 2.0F * grade * fine, fine * fine), float3(1.0F, 0.0F, 0.0F), ratio == 1.0F);
        const float angularity = metal::saturate(record.angularity);
        const float4 radii = largest * float4(1.0F, metal::powr(float2(ratio), float2(1.0F, 2.0F) / 3.0F), ratio);
        const material_packing stock{
            .grading = {.openings = 2.0F * radii, .passing = float4(1.0F, shares.y + shares.z, shares.z, 0.0F), .finest = radii.w},
            .shape = angular_shape(angularity),
            .volume = metal::min(density, particle_crowding),
            .seed = branch(field.finish.seed, 5U)
        };
        const auto color = [&](const uint index, const float4 mark, const float3 point, const float width) {
            constexpr uint largest_palette = 256U;
            const uint count = metal::min(record.chips, largest_palette);
            const auto mean = [&] { return fold(0U, count, 1U, float4(0.0F), [&](const uint chip, const float4 sum) { return sum + premultiply(palette[chip]) / float(count); }); };
            const uint chip = metal::min(uint(mark.x * float(count)), count - 1U);
            const float mineral = filtered_gradient(point * 6.0F + 13.0F * mark.yzw, 6.0F * width, branch(stock.seed, 13U + index));
            const float tint = 1.0F + 0.16F * (2.0F * mark.z - 1.0F) + 0.17F * wear * mineral;
            return metal::isinf(width) ? mean() : premultiply(palette[chip] * float4(float3(tint), 1.0F));
        };
        const auto chips = stone_moments(stock, at, material_exposure{.cut = 4.0F * largest}, record.chip_relief * wear * wear, color);
        const float coverage = metal::saturate(chips.coverage.x + chips.coverage.y);
        const float4 pigment = chips.pigment + premultiply(record.binder, 1.0F - coverage);
        const float variance = 0.5F * chips.variance();
        const float roughness = phase_roughness(field.finish.surface.roughness, record.chip_roughness, coverage, variance);
        return field.built(unpremultiply(pigment), chips.height, roughness).marked(float4(coverage, chips.coverage.xy, 1.0F - coverage)).oriented(float2(0.0F));
    }
};

#endif
