#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/field.h"
#include "graphics/effects/materials/grains.h"
#include "graphics/effects/materials/profiles.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Timber {
    shader_timber record;

    static auto vessel_sizes() -> float3 { return float3(0.07F, 0.22F, 0.32F); }

    auto axial_spread() const -> float {
        const float bend = record.bend_frequency * record.fiber_distortion;
        return 1.5F * bend * bend;
    }

    auto rings(const Material_field field, const float radius) const -> float2 {
        const float year = metal::floor(radius);
        const float last = (field.drawn(float2(year, 0.0F), 6U).x - 0.5F) * float(year > 0.0F);
        const float next = field.drawn(float2(year + 1.0F, 0.0F), 6U).x - 0.5F;
        const float t = radius - year;
        const float variation = 0.5F * metal::saturate(record.growth_variation);
        const float width = 6.0F * t * (1.0F - t);
        return float2(radius + variation * metal::mix(last, next, metal::smoothstep(0.0F, 1.0F, t)), 1.0F + variation * (next - last) * width);
    }

    static auto vessel_profile(const float flush) -> float2 { return metal::mix(float2(0.52F, 0.46F), float2(1.0F, 0.88F), flush); }

    auto mean_lumens(const float flush) const -> float4 {
        const auto mean = [&](const float spring) {
            const float2 profile = vessel_profile(spring);
            const float2 limits = vessel_sizes().xy;
            const float2 radius = limits * profile.x;
            const float square = uniform_mean_square(radius);
            const float cube = 0.25F * (radius.x + radius.y) * metal::dot(radius, radius);
            return (M_PI_F * profile.y)
                   * float4(square,
                       0.5F * cube / limits.y * (1.0F - record.plate_rise * record.plate_share),
                       square * (1.0F - record.plate_rise * (2.0F - record.plate_rise) * record.plate_share),
                       0.5F * record.plate_share * square);
        };
        return metal::mix(mean(0.0F), mean(1.0F), flush);
    }

    auto face(const Material_field field, const float2 direction, const float latewood, const float rays, const float4 pores, const float2 fiber, const float tone, const float projection) const
        -> metal::float3x4 {
        const float lumen = metal::fdim(pores.x, pores.w);
        const float dense = metal::saturate(record.contrast) * latewood * (1.0F - 0.58F * rays);
        const float4 tissue = metal::mix(premultiply(record.earlywood), premultiply(record.latewood), dense);
        const float age = metal::saturate(record.age * (0.25F + 0.6F * lumen + 0.25F * (1.0F - latewood)));
        const float4 wood = metal::mix(tissue, premultiply(record.patina), age);
        const float shade = metal::max(0.0F, 1.0F + 0.07F * fiber.x + 0.18F * tone + 0.08F * rays - 0.46F * lumen);
        const float depth = 0.095F * record.pore_depth;
        const float height = record.ring_spacing * ((0.012F + 0.027F * age) * (latewood - record.latewood_fraction) + record.tissue_relief * fiber.x + 0.014F * rays - depth * pores.y);
        const float2 intrinsic = metal::saturate(field.finish.surface.roughness * (float2(1.04F, 0.89F) + 0.13F * age + 0.23F * lumen - 0.08F * rays));
        const float2 phases = roughness_variance(intrinsic);
        const float slope = depth / (vessel_sizes().z * vessel_sizes().y);
        const float variance = metal::mix(phases.x, phases.y, latewood) + 2.0F * slope * slope * pores.z * projection + fiber.y;
        return metal::float3x4(wood * float4(float3(shade), 1.0F), float4(latewood, rays, pores.x, height), float4(direction, variance, 1.0F));
    }

    auto ray_sheets(const Material_field field, const float phase, const float2 steps, const float width, const float3 axial) const -> float {
        const auto gathered = [&] {
            const float sector = metal::floor(phase);
            const float local = phase - sector;
            const auto sheet = [&](const float offset) {
                const float key = float(cell_index(sector + offset, record.ray_count));
                const float4 mark = field.drawn(float2(key, 0.0F), 5U);
                const float center = offset + 0.25F + 0.5F * mark.x;
                const float radius = width * (0.3F + 0.4F * mark.y);
                const float distance = metal::abs(local - center);
                const float area = box_positive(radius - distance, steps).x - box_positive(-radius - distance, steps).x;
                const float length = metal::mix(1.8F, 8.0F, mark.z);
                return area > 0.0F ? area * Band_profile{0.26F}(axial.x / length + mark.w, axial.yz / length).x : 0.0F;
            };
            return sheet(-1.0F) + sheet(0.0F) + sheet(1.0F);
        };
        return crossfade(detail_weight(steps.x + steps.y), gathered, [&] { return 0.52F * width; });
    }

    auto stock(const Material_field field, const Surface_location at, const metal::float3x3 frame, const metal::float3x3 chart, const float2 board, const bool shared) const -> metal::float3x4 {
        const float4 draw = shared ? float4(0.5F) : field.drawn(board, 1U);
        const float width = metal::length(record.board * frame[1].xy);
        const float3 offset = (1.0F - float(shared)) * float3(draw.x * metal::length(record.board), (draw.y - 0.5F) * width, (draw.z + 0.5F) * width);
        const float3 delta = at.point - record.stock.xyz - (1.0F - float(shared)) * float3(board * record.board, 0.0F);
        const auto trunk = Surface_location{delta * frame + offset, at.dx * frame, at.dy * frame} * float3(1.0F / record.ring_spacing);
        const float3 warp_frequency(record.bend_frequency, 0.37F, 0.37F);
        const auto bent = trunk * warp_frequency;
        const float bend_span = bent.footprint();
        const auto warp = [&](const uint lane) {
            const auto octave = [&](const float frequency) {
                const float4 slope = gradient_noise_slope(bent.point * frequency, branch(field.finish.seed, lane));
                return float4(slope.xyz * (warp_frequency * frequency), slope.w);
            };
            return record.fiber_distortion != 0.0F ? record.fiber_distortion * filtered_octaves(float4(0.0F), bend_span, {2.0F, 0.55F, 2.2F}, octave) : float4(0.0F);
        };
        const float4 tangential = warp(1U);
        const float4 vertical = warp(2U);
        const float2 radial = trunk.point.yz + float2(tangential.w, vertical.w);
        const float3 across = float3(0.0F, 1.0F, 0.0F) + tangential.xyz;
        const float3 up = float3(0.0F, 0.0F, 1.0F) + vertical.xyz;
        const float2 dx(metal::dot(trunk.dx, across), metal::dot(trunk.dx, up));
        const float2 dy(metal::dot(trunk.dy, across), metal::dot(trunk.dy, up));
        const float radius = metal::length(radial);
        const Surface_location section{float3(radial, trunk.point.x), float3(dx, trunk.dx.x), float3(dy, trunk.dy.x)};
        const auto footprint = chart_footprint(section);
        const float bound = footprint.reach();
        const float2 radial_normal = safe_div(radial, float2(radius));
        const float curvature = safe_div(bound * bound, metal::max(radius, bound));
        const auto spread = [&](const float2 direction) { return metal::abs(section.differential(float3(direction, 0.0F))) + 0.5F * curvature; };
        const float ring_fraction = metal::saturate(record.latewood_fraction);
        const float2 growth = rings(field, radius);
        const float2 ring_steps = growth.y * spread(radial_normal);
        const float latewood = Band_profile{0.5F * ring_fraction}(growth.x + 0.5F * ring_fraction + 0.25F * growth.y * curvature, ring_steps).x;
        const float flush = 0.45F * (1.0F - ring_fraction);
        const float2 angular = float2(-radial_normal.y, radial_normal.x);
        const float angle = metal::precise::atan2(radial.y, radial.x + float(radius == 0.0F));
        const float ray_scale = float(record.ray_count) * (0.5F * M_1_PI_F);
        const float2 ray_steps = spread(angular) * ray_scale / metal::max(radius, bound + FLT_EPSILON);
        const float ray_share = metal::min(0.5F, record.ray_width * ray_scale / metal::max(radius, FLT_EPSILON));
        const float3 ray_normal = safe_normalize(frame * (angular.x * across + angular.y * up));
        const float ray_face = 0.38F + 0.62F * metal::abs(metal::dot(chart[2], ray_normal));
        const float3 axial(trunk.point.x, trunk.dx.x, trunk.dy.x);
        const float rays =
            record.ray_count > 0U && record.ray_visibility > 0.0F ? metal::saturate(record.ray_visibility * ray_face * ray_sheets(field, angle * ray_scale, ray_steps, ray_share, axial)) : 0.0F;
        const float3 lumen_sizes = vessel_sizes();
        const auto vessels = footprint / float2(lumen_sizes.z);
        const auto lumen = [&](const float2 cell, const float2 location) {
            const float4 mark = field.drawn(cell, 3U);
            const float2 center = lumen_sizes.y + (1.0F - 2.0F * lumen_sizes.y) * mark.xy;
            const float phase = rings(field, lumen_sizes.z * metal::length(cell + center)).x;
            const float2 profile = vessel_profile(float(metal::fract(phase) < flush));
            const float r = profile.x * metal::mix(lumen_sizes.x, lumen_sizes.y, mark.z);
            const auto open = [&] {
                const auto disk = disc_moments(location - center, vessels.dx, vessels.dy, r);
                const float2 bowl = disk.bowl(r);
                const float length = lumen_sizes.z * metal::mix(1.1F, 3.2F, mark.z);
                const float plate = Band_profile{0.5F * record.plate_share}(axial.x / length + mark.x, axial.yz / length).x;
                const float depth = bowl.x * (r / lumen_sizes.y) * (1.0F - record.plate_rise * plate);
                return float4(disk.area, depth, bowl.y * (1.0F - record.plate_rise * (2.0F - record.plate_rise) * plate), plate * (disk.area - bowl.x));
            };
            return mark.w < profile.y ? open() : float4(0.0F);
        };
        const auto mean = [&] { return mean_lumens(Band_profile{0.5F * flush}(growth.x - 0.5F * flush, ring_steps + 0.5F * lumen_sizes.z * growth.y).x); };
        const float4 pores = disc_population(vessels, float4(0.0F), lumen, mean);
        const float3 fiber = safe_normalize(frame * metal::cross(across, up));
        const float3 frequency(0.18F, 3.8F, 3.8F);
        const auto grain = Surface_location{section.point.zxy, section.dx.zxy, section.dy.zxy} * frequency;
        const float grain_span = grain.footprint();
        const float visible = detail_weight(grain_span);
        const float signal = filtered_gradient(grain.point, grain_span, branch(field.finish.seed, 4U));
        const float projection = 0.5F * (metal::length_squared(((frame * across) * chart).xy) + metal::length_squared(((frame * up) * chart).xy));
        const float power = projection * (0.5F * record.tissue_relief * record.tissue_relief) * frequency.y * frequency.y * (1.0F - visible * visible);
        const float bend_visibility = detail_weight(bend_span);
        const float2 heading = axial_moment((fiber * chart).xy) / (1.0F + axial_spread() * (1.0F - bend_visibility * bend_visibility));
        const float2 ray_heading = axial_moment((safe_normalize(frame * (radial_normal.x * across + radial_normal.y * up)) * chart).xy);
        return face(field, metal::mix(heading, ray_heading, rays), latewood, rays, pores, float2(signal, power), draw.w - 0.5F, projection);
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 azimuth = bearing(-record.cut_angle);
        const float2 pitch = bearing(record.stock.w);
        const float3 along(azimuth * pitch.x, pitch.y);
        const float3 across(-azimuth.y, azimuth.x, 0.0F);
        const metal::float3x3 frame(along, across, metal::cross(along, across));
        const auto chart = surface_chart(at);
        const bool shared = record.continuous_stock != 0U;
        const float2 board = at.point.xy / record.board;
        const float2 cell = metal::floor(board);
        const float2 local = metal::fract(board) - 0.5F;
        const Chart_footprint footprint{local, at.dx.xy / record.board, at.dy.xy / record.board};
        const float2 span = footprint.span();
        const float2 inset = metal::max(0.0F, 0.5F - record.joint / record.board);
        const float resolved = 1.0F - metal::smoothstep(0.5F, 1.0F, metal::max(span.x, span.y));
        const auto averaged = [&] {
            const float late = metal::saturate(record.latewood_fraction);
            const float2 tangent = (along * chart).xy;
            const float2 direction = axial_moment(tangent) / (1.0F + axial_spread());
            const float width = metal::length(record.board * across.xy) / record.ring_spacing;
            const float rays = metal::saturate(0.36F * record.ray_visibility * metal::min(0.5F, float(record.ray_count) * (0.5F * M_1_PI_F) * record.ray_width / width));
            const float projection = 1.0F - 0.5F * metal::length_squared(tangent);
            const float power = projection * (0.5F * record.tissue_relief * record.tissue_relief) * (3.8F * 3.8F);
            return face(field, (1.0F - rays) * direction, late, rays, mean_lumens(0.45F * (1.0F - late)), float2(0.0F, power), 0.0F, projection);
        };
        const auto gathered = [&] {
            const Chart_footprint windows{board, footprint.dx, footprint.dy};
            return windows.cells(float2(0.0F), metal::float3x4(0.0F), [&](const float2 id, const float2 position, const metal::float3x4 held) {
                const float2 center = 0.5F - position;
                const Chart_footprint relative{float2(0.0F), footprint.dx, footprint.dy};
                const auto portion = relative.clipped(at, center - inset, center + inset);
                return portion.area > 0.0F ? held + stock(field, portion.at, frame, chart, id, shared) * portion.area : held;
            });
        };
        const auto broad = [&] {
            const float2 coverage(Band_profile{inset.x}(local.x, float2(footprint.dx.x, footprint.dy.x)).x, Band_profile{inset.y}(local.y, float2(footprint.dx.y, footprint.dy.y)).x);
            return (shared ? stock(field, at, frame, chart, cell, true) : averaged()) * (coverage.x * coverage.y);
        };
        const auto sample = crossfade(resolved, gathered, broad);
        const float4 details = sample[1];
        const float4 response = sample[2];
        const float seam = metal::saturate(1.0F - response.w);
        const float roughness = variance_roughness(response.z + seam * roughness_variance(metal::mix(field.finish.surface.roughness, 1.0F, 0.3F)));
        const float4 color = unpremultiply(sample[0] + premultiply(record.patina, seam));
        return field.built(color, details.w - record.joint * seam, roughness).marked(float4(details.xyz, seam)).oriented(response.xy).identified(hashed(lattice_split(cell).cell, field.finish.seed).x);
    }
};

static inline auto material_orientation(const Timber, const float2 moment, const metal::float3x3) -> float2 { return moment; }

#endif
