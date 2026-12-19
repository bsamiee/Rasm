#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/profiles.h"

struct Chart_footprint {
    float2 center;
    float2 dx;
    float2 dy;

    static auto interval(const float2 point, const float2 step, const float2 low, const float2 high) -> float2 {
        const bool2 moving = step != 0.0F;
        const float2 inverse = safe_div(float2(1.0F), step);
        const float2 a = (low - point) * inverse;
        const float2 b = (high - point) * inverse;
        const bool2 inside = (point >= low) & (point <= high);
        const float2 lo = metal::select(float2(0.0F), metal::min(a, b), moving);
        const float2 hi = metal::select(float2(inside), metal::max(a, b), moving);
        const float start = metal::max3(0.0F, lo.x, lo.y);
        const float end = metal::max(start, metal::min3(1.0F, hi.x, hi.y));
        return float2(start, end);
    }

    auto span() const -> float2 { return metal::abs(dx) + metal::abs(dy); }

    auto rectangular() const -> bool { return (dx.x == 0.0F && dy.y == 0.0F) || (dx.y == 0.0F && dy.x == 0.0F); }

    auto moments(const float2 low, const float2 high) const -> metal::float2x3 {
#pragma METAL fp math_mode(safe)
        const float2 reach = 0.5F * span();
        const float2 lower = metal::max(-reach, low - center);
        const float2 upper = metal::min(reach, high - center);
        const bool interior = metal::all(-reach >= low - center) && metal::all(reach < high - center);
        const bool exterior = metal::any(reach < low - center) || metal::any(-reach >= high - center);
        const float det = wedge(dx, dy);
        const bool horizontal = metal::length_squared(dx) >= metal::length_squared(dy);
        const float2 along = horizontal ? dx : dy;
        const float major = metal::length(along);
        const auto line = [&] {
            const float2 axis = safe_normalize(along);
            const float narrow = metal::abs(metal::dot(axis, horizontal ? dy : dx));
            const float edge = 0.5F * (major + narrow);
            const float shoulder = 0.5F * (major - narrow);
            const auto band = [&](const float a, const float b, const float wa, const float wb) {
                const float2 clip = interval(axis * a, axis * (b - a), lower, upper);
                const float width = clip.y - clip.x;
                const float mid = 0.5F * (clip.x + clip.y);
                const auto sample = [&](const float t) {
                    const float2 x = center + axis * metal::mix(a, b, t);
                    const float weight = metal::mix(wa, wb, t);
                    return weight * metal::float2x3(float3(1.0F, x.x, x.x * x.x), float3(1.0F, x.y, x.y * x.y));
                };
                const float node = width * (0.5F * metal::rsqrt(3.0F));
                return 0.5F * width * (b - a) * (sample(mid - node) + sample(mid + node));
            };
            return (band(-edge, -shoulder, 0.0F, 1.0F) + band(-shoulder, shoulder, 1.0F, 1.0F) + band(shoulder, edge, 1.0F, 0.0F)) / major;
        };
        const auto polygon = [&] {
            const float2 pivot = 0.5F * (lower + upper);
            const float2 dy_ccw = metal::copysign(1.0F, det) * dy;
            const metal::float2x2 inverse(float2(dy_ccw.y, -dx.y) / metal::abs(det), float2(-dy_ccw.x, dx.x) / metal::abs(det));
            const auto integral = [](const float2 a, const float2 b) {
                const float2 sum = a + b;
                const float2 square = a * a + b * b;
                const float2 outward(b.y - a.y, a.x - b.x);
                return metal::float2x3(outward.x * float3(0.5F * sum.x, (square.x + a.x * b.x) / 6.0F, sum.x * square.x / 12.0F),
                    outward.y * float3(0.5F * sum.y, (square.y + a.y * b.y) / 6.0F, sum.y * square.y / 12.0F));
            };
            const auto edge = [&](const float2 a, const float2 b, const bool box) {
                const float2 step = b - a;
                const auto inside = [&] { return metal::all(metal::abs(a + b) < 2.0F * reach) ? interval(inverse * a, inverse * step, float2(-0.5F), float2(0.5F)) : float2(0.0F); };
                const float2 clip = box ? inside() : interval(a, step, lower, upper);
                return integral(metal::fma(float2(clip.x), step, a - pivot), metal::fma(float2(clip.y), step, a - pivot));
            };
            const auto boundary = [&](const float2 a, const float2 b, const float2 c, const float2 d, const bool box) { return edge(a, b, box) + edge(b, c, box) + edge(c, d, box) + edge(d, a, box); };
            const float2 diagonal = 0.5F * (dx + dy_ccw);
            const float2 opposite = 0.5F * (dx - dy_ccw);
            const auto pixel = boundary(-diagonal, opposite, diagonal, -opposite, false);
            const auto cell = boundary(lower, float2(upper.x, lower.y), upper, float2(lower.x, upper.y), true);
            const auto local = (pixel + cell) / metal::abs(det);
            const auto shifted = [](const float3 m, const float c) { return float3(m.x, m.y + c * m.x, m.z + c * (2.0F * m.y + c * m.x)); };
            const float2 midpoint = center + pivot;
            return metal::float2x3(shifted(local[0], midpoint.x), shifted(local[1], midpoint.y));
        };
        const float2 delta = center * center + (dx * dx + dy * dy) / 12.0F;
        const metal::float2x3 direct(float3(1.0F, center.x, delta.x), float3(1.0F, center.y, delta.y));
        const auto box = [&] {
            const float2 width = upper - lower;
            const float2 middle = center + 0.5F * (lower + upper);
            const float2 measure = safe_div(width, 2.0F * reach, float2(1.0F));
            const float2 square = middle * middle + width * width / 12.0F;
            return (measure.x * measure.y) * metal::float2x3(float3(1.0F, middle.x, square.x), float3(1.0F, middle.y, square.y));
        };
        const auto skewed = [&] { return metal::abs(det) <= metal::sqrt(FLT_EPSILON) * major * metal::min(major, 1.0F) ? line() : polygon(); };
        return exterior ? metal::float2x3(0.0F) : interior ? direct : rectangular() ? box() : skewed();
    }
};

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
        const float phase = metal::fract(at.point.y / record.laid);
        const float2 laid = harmonic(at, phase, float3(0.0F, 1.0F / record.laid, 0.0F));
        const float laid_height = 0.2F * record.fiber;
        const float laid_rate = math_tau * laid_height / record.laid * (1.0F - pressed);
        const float3 laid_sheet(float2(0.0F, -laid_rate * laid.y * metal::sinpi(2.0F * phase)) - laid_height * laid.x * pressure_slope, laid_height * (1.0F - pressed) * laid.x);
        const float3 relief = formation[0] + fiber + tooth_relief + laid_sheet + folded[0];
        const float shade = metal::max(0.0F, 1.0F + 0.10F * formation[0].z + 0.04F * fiber.z + 0.015F * laid_sheet.z);
        const float2 laid_power(0.0F, 0.5F * lift * lift * laid_rate * laid_rate);
        const float2 fiber_power = fibers[1].xy * (packing.x * packing.x);
        const float2 tooth_power = tooth[1].xy * (packing.y * packing.y);
        const float2 power = formation[1].xy * formation[1].z + fiber_power * fibers[1].z + tooth_power * tooth[1].z + laid_power * (1.0F - laid.y * laid.y);
        const float2 texture = formation[1].xy + fiber_power + tooth_power + laid_power;
        const float2 direction = safe_div(folded[2].xy + float2(texture.y - texture.x, 0.0F), float2(folded[2].z + texture.x + texture.y));
        const float roughness = variance_roughness(field.finish.roughness * (1.0F - 0.17F * pressed + 0.08F * tooth_relief.z), folded[2].z + power.x + power.y);
        return field.built(
            record.tint * float4(float3(shade), 1.0F), lift * relief.z, roughness, float4(fiber.z, tooth_relief.z, laid.x, folded[0].z), direction, 1.0F, 0.0F, float4(lift * relief.xy, 0.0F, 0.0F));
    }
};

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
        const float2 intrinsic = metal::saturate(field.finish.roughness * (float2(1.04F, 0.89F) + 0.13F * age + 0.23F * lumen - 0.08F * rays));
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
        const float bound = planar_reach(section);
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
        const float aperture = bound / lumen_sizes.z;
        const auto lumen = [&](const float2 cell, const float2 location) {
            const float4 mark = field.drawn(cell, 3U);
            const float2 center = lumen_sizes.y + (1.0F - 2.0F * lumen_sizes.y) * mark.xy;
            const float phase = rings(field, lumen_sizes.z * metal::length(cell + center)).x;
            const float2 profile = vessel_profile(float(metal::fract(phase) < flush));
            const float r = profile.x * metal::mix(lumen_sizes.x, lumen_sizes.y, mark.z);
            const auto open = [&] {
                const auto disk = disc_moments(location - center, dx / lumen_sizes.z, dy / lumen_sizes.z, r);
                const float second = disk.radial_second() / (r * r);
                const float variance = 2.0F * metal::fdim(second, metal::length_squared(disk.first / r));
                const float length = lumen_sizes.z * metal::mix(1.1F, 3.2F, mark.z);
                const float plate = Band_profile{0.5F * record.plate_share}(axial.x / length + mark.x, axial.yz / length).x;
                const float depth = metal::fdim(disk.area, second) * (r / lumen_sizes.y) * (1.0F - record.plate_rise * plate);
                return float4(disk.area, depth, variance * (1.0F - record.plate_rise * (2.0F - record.plate_rise) * plate), plate * second);
            };
            return mark.w < profile.y ? open() : float4(0.0F);
        };
        const float vessel_flush = Band_profile{0.5F * flush}(growth.x - 0.5F * flush, ring_steps + 0.5F * lumen_sizes.z * growth.y).x;
        const float4 pores = disc_population(radial / lumen_sizes.z, aperture, mean_lumens(vessel_flush), lumen);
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
        const metal::float3x3 axes = surface_axes(at);
        const metal::float3x3 chart = metal::any(axes[2] != 0.0F) ? axes : metal::float3x3(1.0F);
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
            const float3 normal = chart[2];
            const float2 depth = metal::abs(normal.z) > FLT_EPSILON ? -normal.xy / normal.z : float2(0.0F);
            const auto board_sample = [&](const float2 neighbor) {
                const float2 offset = neighbor - local;
                const auto window = Chart_footprint{float2(0.0F), footprint.dx, footprint.dy}.moments(offset - inset, offset + inset);
                const float area = metal::saturate(0.5F * (window[0].x + window[1].x));
                const auto sample = [&] {
                    const float2 center = safe_div(float2(window[0].y, window[1].y), float2(area));
                    const float2 second = safe_div(float2(window[0].z, window[1].z), float2(area));
                    const float2 variance = metal::max(0.0F, second - center * center);
                    const float2 widths = metal::sqrt(metal::saturate(safe_div(12.0F * variance, footprint.dx * footprint.dx + footprint.dy * footprint.dy, float2(1.0F))));
                    const float2 delta = center * record.board;
                    const auto shortened = [&](const float3 step) {
                        const float2 change = (widths - 1.0F) * step.xy;
                        return step + float3(change, metal::dot(depth, change));
                    };
                    const Surface_location portion{at.point + float3(delta, metal::dot(depth, delta)), shortened(at.dx), shortened(at.dy)};
                    return stock(field, portion, frame, chart, cell + neighbor, shared) * area;
                };
                return area > 0.0F ? sample() : metal::float3x4(0.0F);
            };
            const float2 next = metal::select(float2(-1.0F), float2(1.0F), local >= 0.0F);
            return board_sample(float2(0.0F)) + board_sample(next * float2(1.0F, 0.0F)) + board_sample(next * float2(0.0F, 1.0F)) + board_sample(next);
        };
        const auto broad = [&] {
            const float2 coverage = periodic_band(local, span, 2.0F * inset);
            return (shared ? stock(field, at, frame, chart, cell, true) : averaged()) * (coverage.x * coverage.y);
        };
        const auto sample = crossfade(resolved, gathered, broad);
        const float4 details = sample[1];
        const float4 response = sample[2];
        const float seam = metal::saturate(1.0F - response.w);
        const float roughness = variance_roughness(response.z + seam * roughness_variance(metal::mix(field.finish.roughness, 1.0F, 0.3F)));
        const float4 color = unpremultiply(sample[0] + premultiply(record.patina, seam));
        return field.built(color, details.w - record.joint * seam, roughness, float4(details.xyz, seam), response.xy);
    }
};

static inline auto material_orientation(const Timber, const float2 moment, const metal::float3x3) -> float2 { return moment; }

struct Fabric {
    shader_fabric record;

    auto crossing(const float2 cell) const -> float {
        constexpr uint bits = metal::numeric_limits<uint32_t>::digits;
        const uint index = cell_index(cell.y, record.rows) * record.columns + cell_index(cell.x, record.columns);
        return float(metal::extract_bits(record.warp_on_top[index / bits], index % bits, 1U));
    }

    struct Yarns {
        Surface_material surface;
        float2 areas;
        float2 dye;
        float2 roughness;
        metal::float2x2 orientation;
        metal::float2x2 slope;
    };

    template <typename Measure>
    auto gather(const float2 first, const uint2 count, const float2 widths, const Measure measure) const -> metal::float3x3 {
        const auto cell = [&](const uint index, const metal::float3x3 held) {
            const float2 offset(index % count.x, index / count.x);
            const float over = crossing(first + offset);
            const auto area = measure(offset, float2(1.0F));
            const auto warp = widths.x == 1.0F ? area : measure(offset, float2(widths.x, 1.0F));
            const auto weft = widths.y == 1.0F ? area : measure(offset, float2(1.0F, widths.y));
            const auto overlap = widths.x == 1.0F ? weft : widths.y == 1.0F ? warp : measure(offset, widths);
            return held + metal::float3x3(warp[0] - (1.0F - over) * overlap[0], weft[1] - over * overlap[1], float3(over * area[0].x, 0.0F, 0.0F));
        };
        return fold(0U, count.x * count.y, 1U, metal::float3x3(0.0F), cell);
    }

    auto distribution(const Chart_footprint footprint, const float2 widths) const -> metal::float3x3 {
        const float2 repeat(record.columns, record.rows);
        const auto rectangular = [&] {
#pragma METAL fp math_mode(safe)
            const float2 span = footprint.span();
            const float2 start = metal::fract(footprint.center) - metal::fmod(0.5F * span, repeat);
            const float2 offset = metal::floor(start);
            const float2 remaining = metal::fmod(span, repeat);
            const float2 cycles = metal::floor(span / repeat);
            const uint2 count = uint2(metal::clamp(metal::ceil(start + span) - offset, float2(1.0F), repeat));
            const auto measure = [&](const float2 cell, const float2 width) {
                const float2 inset = 0.5F * (1.0F - width);
                const auto clipped = [&](const float2 shift) {
                    const float2 edge = offset + shift;
                    const float2 a = metal::clamp(edge + inset - start, float2(0.0F), remaining);
                    const float2 b = metal::clamp(edge + 1.0F - inset - start, float2(0.0F), remaining);
                    const float2 length = b - a;
                    const float2 mid = start - edge - 0.5F + 0.5F * (a + b);
                    return metal::float3x2(length, length * mid, length * (mid * mid + length * length / 12.0F));
                };
                const auto part = clipped(cell) + clipped(cell + repeat);
                const float2 value = start - (offset + cell) - 0.5F;
                const float2 point = float2((value >= -0.5F * width) & (value < 0.5F * width));
                const float2 area = safe_div(cycles * width + part[0], span, point);
                const float2 first = safe_div(part[1], span, point * value);
                const float2 second = safe_div(cycles * width * width * width / 12.0F + part[2], span, point * value * value);
                return metal::float2x3(area.y * float3(area.x, first.x, second.x), area.x * float3(area.y, first.y, second.y));
            };
            return gather(metal::floor(footprint.center) + offset, count, widths, measure);
        };
        const auto oblique = [&] {
            const float2 u = footprint.dx / repeat;
            const float2 v = footprint.dy / repeat;
            const float narrow = metal::abs(wedge(u, v)) / metal::sqrt(metal::length_squared(u) + metal::length_squared(v));
            const float overlap = widths.x * widths.y;
            const float2 area = widths - overlap * float2(1.0F - record.warp_share, record.warp_share);
            const float2 square = area * widths * widths / 12.0F;
            const metal::float3x3 mean(float3(area.x, 0.0F, square.x), float3(area.y, 0.0F, square.y), float3(record.warp_share, 0.0F, 0.0F));
            const auto sampled = [&] {
#pragma METAL fp math_mode(safe)
                const float2 reach = 0.5F * footprint.span();
                const bool horizontal = reach.x >= reach.y;
                const float2 center = horizontal ? footprint.center : footprint.center.yx;
                const float2 dx = horizontal ? footprint.dx : footprint.dx.yx;
                const float2 dy = horizontal ? footprint.dy : footprint.dy.yx;
                const float2 axis = metal::abs(dx.x) >= metal::abs(dy.x) ? dx : dy;
                const float run = metal::max(reach.x, reach.y);
                const float slope = axis.y / axis.x;
                const float padding = 0.5F * metal::abs(wedge(dx, dy) / axis.x);
                const float start = metal::floor(center.x - run);
                const auto strip = [&](const uint index, const metal::float3x3 held) {
                    const float x = start + float(index);
                    const float2 range = center.y + slope * metal::clamp(x + float2(0.0F, 1.0F) - center.x, -run, run);
                    const float y = metal::floor(metal::min(range.x, range.y) - padding);
                    const uint rows = uint(metal::max(1.0F, metal::ceil(metal::max(range.x, range.y) + padding) - y));
                    const float2 first = horizontal ? float2(x, y) : float2(y, x);
                    const auto measure = [&](const float2 cell, const float2 width) {
                        return Chart_footprint{footprint.center - first - cell - 0.5F, footprint.dx, footprint.dy}.moments(-0.5F * width, 0.5F * width);
                    };
                    return held + gather(first, horizontal ? uint2(1U, rows) : uint2(rows, 1U), widths, measure);
                };
                return fold(0U, uint(metal::max(1.0F, metal::ceil(center.x + run) - start)), 1U, metal::float3x3(0.0F), strip);
            };
            return crossfade(1.0F - metal::smoothstep(1.0F, 4.0F, narrow), sampled, [&] { return mean; });
        };
        return footprint.rectangular() ? rectangular() : oblique();
    }

    auto evaluate(const Material_field field, const Surface_location at) const -> Yarns {
        const Chart_footprint footprint{at.point.xy * record.threads, at.dx.xy * record.threads, at.dy.xy * record.threads};
        const float2 p = footprint.center;
        const float2 span = footprint.span();
        const float2 local = metal::fract(p) - 0.5F;
        const float2 widths = metal::select(float2(1.0F), metal::saturate(record.yarn_widths), record.yarn_widths > 0.0F);
        const float2 phase = metal::fmod(p, float2(record.columns, record.rows));
        const metal::float3x3 sample = distribution({phase, footprint.dx, footprint.dy}, widths);
        const float2 areas = metal::saturate(float2(sample[0].x, sample[1].x));
        const float2 weights = safe_div(areas, float2(areas.x + areas.y));
        const float2 mean = metal::clamp(2.0F * safe_div(float2(sample[0].y, sample[1].y), areas * widths), -1.0F, 1.0F);
        const float2 square = metal::clamp(4.0F * safe_div(float2(sample[0].z, sample[1].z), areas * widths * widths), mean * mean, 1.0F);
        const float share = metal::saturate(sample[2].x);
        const float crimp = metal::saturate(record.crimp);
        const float2 sign(1.0F, -1.0F);
        const float2 crimp_resolution = 1.0F - metal::smoothstep(float2(0.25F), float2(1.5F), span.yx);
        const float2 cell = metal::floor(phase);
        const float over = crossing(cell);
        const float2 neighbor(crossing(cell + float2(0.0F, metal::sign(local.y))), crossing(cell + float2(metal::sign(local.x), 0.0F)));
        const float2 change = neighbor - over;
        const float2 middle = over + change * (0.5F - 0.5F * metal::cospi(local.yx));
        const float2 bend = metal::mix(float2(share), middle, crimp_resolution);
        const float2 lift = 1.0F + crimp * (2.0F * bend - 1.0F) * sign;
        const float2 section = (1.0F - square) * lift;
        const float2 slub_frequency(3.0F, 0.42F);
        const float spin_frequency = 0.775F + metal::abs(record.twist) * M_1_PI_F;
        const float2 spin_phase = float2(period_product(spin_frequency, p.y), period_product(spin_frequency, p.x)) + M_1_PI_F * metal::asin(mean);
        const auto turn_span = [&](const float2 step) {
            const float2 cross = step / widths;
            const float2 low = metal::asin(metal::clamp(mean - cross, -1.0F, 1.0F));
            const float2 high = metal::asin(metal::clamp(mean + cross, -1.0F, 1.0F));
            return metal::abs(spin_frequency * step.yx + (high - low) * M_1_PI_F);
        };
        const float2 step_x = turn_span(footprint.dx);
        const float2 step_y = turn_span(footprint.dy);
        const float2 response = detail_sinc(step_x) * detail_sinc(step_y);
        const float2 turn = record.twist * metal::sinpi(2.0F * spin_phase);
        const float2 chord = 2.0F / (1.0F + turn * turn);
        const float2 turn_cos = metal::mix(float2(2.0F * metal::rsqrt(1.0F + record.twist * record.twist) - 1.0F), chord - 1.0F, detail_sinc(2.0F * step_x) * detail_sinc(2.0F * step_y));
        const float2 turn_sin = turn * chord * response;
        const metal::float2x2 directions(float2(-turn_cos.x, turn_sin.x), float2(turn_cos.y, turn_sin.y));
        const float variation = metal::saturate(crimp + metal::abs(record.twist));
        const auto slub = [&](const float2 frequency, const uint lane) {
            const float resolved = detail_weight(planar_width(at, record.threads * frequency));
            return resolved > 0.0F && variation > 0.0F ? resolved * gradient_noise_slope(p * frequency, branch(field.finish.seed, lane)).xyw : float3(0.0F);
        };
        const float3 warp = slub(slub_frequency, 0U);
        const float3 weft = slub(slub_frequency.yx, 1U);
        const float2 grain(warp.z, weft.z);
        const float2 fiber = variation * grain + 0.25F * turn * response;
        const float2 dye = metal::max(0.0F, 1.0F + 0.06F * fiber);
        const float2 amplitude = record.thread_height * (1.0F + 0.09F * fiber);
        const float2 max_slope = 4.0F * amplitude * lift * record.threads / widths;
        const float2 across = -max_slope * mean;
        const float2 longitudinal = amplitude * (1.0F - square) * (crimp * M_PI_F * sign * change * metal::sinpi(local.yx) * crimp_resolution * record.threads.yx);
        const float2 spin_height = (0.045F * record.thread_height * record.twist) * section;
        const float2 spin_long = (M_PI_F * spin_frequency) * record.threads.yx * spin_height;
        const float2 spin_across = safe_div(2.0F * record.threads * spin_height, widths * metal::sqrt(1.0F - mean * mean));
        const float2 spin_slope = metal::cospi(2.0F * spin_phase) * response;
        const float2 slub_slope = 0.09F * record.thread_height * variation * section;
        const metal::float2x2 slope(float2(across.x + spin_across.x * spin_slope.x, longitudinal.x + spin_long.x * spin_slope.x) + slub_slope.x * warp.xy * slub_frequency * record.threads,
            float2(longitudinal.y + spin_long.y * spin_slope.y, across.y + spin_across.y * spin_slope.y) + slub_slope.y * weft.xy * slub_frequency.yx * record.threads);
        const float2 variance = max_slope * max_slope * (square - mean * mean) + 0.5F * (spin_long * spin_long + spin_across * spin_across) * (1.0F - response * response);
        const float2 intrinsic = field.finish.roughness * (1.0F + 0.15F * fiber);
        const float2 fitted = roughness_variance(intrinsic) + variance;
        const float4 warp_color = premultiply(record.warp * float4(float3(dye.x), 1.0F), areas.x);
        const float4 weft_color = premultiply(record.weft * float4(float3(dye.y), 1.0F), areas.y);
        const float height = metal::dot(areas, amplitude * section);
        const auto surface = field.built(unpremultiply(warp_color + weft_color),
            height,
            variance_roughness(metal::dot(weights, fitted)),
            float4(share, areas, metal::dot(weights, grain)),
            directions * weights,
            float(areas.x + areas.y > 0.0F),
            0.0F,
            float4(slope * weights, 0.0F, 0.0F));
        return {surface, areas, dye, variance_roughness(fitted), directions, slope};
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material { return evaluate(field, at).surface; }
};

#endif
