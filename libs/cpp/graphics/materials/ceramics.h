#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/lighting.h"
#include "graphics/materials/field.h"
#include "graphics/materials/joints.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Ceramic {
    shader_ceramic record;

    struct Layers {
        Surface_material surface;
        float4 glazed;
        float4 exposed;
    };

    struct Fissure {
        float2 normal;
        float gap;
        float incidence;
    };

    struct Fracture {
        float mouth;
        float stain;
        float recession;
        float bare;
        float clay;
        float variance;

        auto joined(const Fracture later) const -> Fracture {
            const float open = 1.0F - mouth;
            return {
                mouth + open * later.mouth,
                stain + (1.0F - stain) * later.stain,
                recession + open * later.recession,
                bare + open * later.bare,
                clay + open * later.clay,
                variance + open * later.variance
            };
        }
    };

    auto cracks(const uint seed, const Rectangular_patch patch, const Surface_location at, const float thickness, const float kiln) const -> Fracture {
        const float drive = metal::saturate(record.crackle * metal::mix(0.76F, 1.24F, kiln));
        const float pitch = record.crackle_scale;
        const float2 share = safe_div(patch.span, at.span().xy, float2(1.0F));
        const float3 resolved = detail_weight(float3(1.0F, 1.6F, 2.4F) * planar_width(at, share) / pitch);
        const auto band = [&](const float2 n) { return at.differential(float3(n * share, 0.0F)); };
        const auto network = [&] {
            constexpr float jitter = 0.65F;
            constexpr float2 shift((1.0F - jitter) * 0.5F);
            const float2 point = patch.local / pitch;
            const float4 warp_x = gradient_noise_slope(float3(point, 0.0F), branch(seed, 1U));
            const float4 warp_y = gradient_noise_slope(float3(point, 0.0F), branch(seed, 2U));
            const float2 warped = point + 0.23F * float2(warp_x.w, warp_y.w) - shift;
            const float2 center = cell_ranked(warped, 2.0F, jitter, seed, [](const Noise_sample first, const Noise_sample) { return first.site.xy; });
            const auto lattice = lattice_split(center);
            const float2 local = warped - center;
            const float4 mark = unit_draws(lattice.cell, branch(seed, 3U));
            const float2 normal = bearing(math_tau * mark.x);
            const float2 tangent(-normal.y, normal.x);
            const float2 origin = (mark.y - 0.5F) * (1.0F - jitter) * normal;
            struct Cell {
                float2 normal;
                float gap;
                float2 range;
            };
            const auto boundary = [&](const Cell held, const float4 step) {
                const float2 delta = cell_site(lattice.cell, step, 2, jitter, seed).xy - lattice.local.xy;
                const float radius = 0.5F * metal::length(delta);
                const float2 n = safe_normalize(delta);
                const float gap = metal::select(FLT_MAX, radius - metal::dot(local, n), metal::any(step.xy != 0.0F));
                const float along = metal::dot(n, tangent);
                const float cut = safe_div(radius - metal::dot(origin, n), along);
                const float2 range(metal::select(held.range.x, metal::max(held.range.x, cut), along < 0.0F), metal::select(held.range.y, metal::min(held.range.y, cut), along > 0.0F));
                return Cell{metal::select(held.normal, n, gap < held.gap), metal::min(held.gap, gap), range};
            };
            const Cell cell = lattice_fold<5>(Cell{float2(0.0F), FLT_MAX, float2(-FLT_MAX, FLT_MAX)}, 2, boundary, [](const Cell value) { return value; });
            const auto plane = [&](const float2 n, const float gap, const float incidence) {
                const float2 g = n + 0.23F * (n.x * warp_x.xy + n.y * warp_y.xy);
                const float inverse = metal::fast::rsqrt(metal::length_squared(g) + FLT_MIN);
                return Fissure{g * inverse, gap * pitch * inverse, incidence};
            };
            const auto wall = plane(cell.normal, cell.gap, 1.0F);
            const float length = cell.range.y - cell.range.x;
            const float strain = drive * metal::min(length, 1.0F);
            const float growth = metal::smoothstep(0.42F, 0.62F, strain + 0.36F * (mark.z - 0.5F));
            const auto chord = plane(normal, metal::dot(local - origin, normal), growth);
            const float side = metal::copysign(1.0F, mark.w - 0.5F);
            const float2 junction = origin + tangent * metal::mix(cell.range.x, cell.range.y, 0.2F + 0.6F * metal::fract(2.0F * mark.w));
            const float2 cross = safe_normalize(tangent + (mark.z - 0.5F) * 0.65F * normal);
            const float bounded = box_positive(side * chord.gap, band(chord.normal)).x;
            const float late = growth * metal::smoothstep(0.62F, 0.92F, strain) * bounded;
            return metal::array<Fissure, 3>{wall, chord, plane(cross, metal::dot(local - junction, cross), late)};
        };
        const auto geometry = resolved.x > 0.0F ? network() : metal::array<Fissure, 3>{};
        const auto stroke = [&](const Fissure trace, const float width, const float depth, const float density, const float visible, const float uptake) {
            const float2 steps = band(trace.normal);
            const float half_width = 0.5F * width;
            const float distance = metal::abs(trace.gap);
            const float clearing = metal::saturate(1.0F - safe_div(thickness, depth, 1.0F));
            const float slope = safe_div(depth, half_width);
            const float2 center = box_positive(-distance, steps).xy;
            const auto profile = [&](const float radius) {
                const float2 right = box_positive(radius - distance, steps).xy - center;
                const float2 left = center - box_positive(-radius - distance, steps).xy;
                const float mean = metal::saturate(density * radius / pitch);
                const float3 local(right.x + left.x, metal::clamp(right.y - left.y, 0.0F, radius), right.x - left.x);
                return metal::mix(float3(metal::min(2.0F * mean, 1.0F), mean * radius, 0.0F), trace.incidence * local, visible);
            };
            const float3 top = profile(half_width);
            const float3 bare = profile(half_width * clearing);
            return Fracture{top.x, uptake * profile(half_width * (1.0F + uptake)).x, slope * top.y, bare.x, slope * bare.y, slope * slope * metal::max(metal::fma(-top.z, top.z, top.x), 0.0F)};
        };
        const float width = record.crackle_width;
        const float depth = record.crackle_depth;
        const float first = metal::smoothstep(0.0F, 0.24F, drive);
        const float second = metal::smoothstep(0.35F, 0.78F, drive);
        const float third = metal::smoothstep(0.62F, 0.96F, drive);
        const auto older = stroke(geometry[0], width, depth, 2.0F, resolved.x, metal::mix(0.22F, 0.58F, kiln));
        const auto younger = stroke(geometry[1], 0.61F * width, 0.55F * depth, second, resolved.y, 0.24F);
        const auto latest = stroke(geometry[2], 0.38F * width, 0.28F * depth, 0.55F * third, resolved.z, 0.12F);
        const auto formed = older.joined(younger).joined(latest);
        return {first * formed.mouth, first * formed.stain, first * formed.recession, first * formed.bare, first * formed.clay, first * formed.variance};
    }

    auto sampled(const Material_field field, const Surface_location at) const -> Layers {
        const float2 span = at.span().xy;
        const float2 phase = at.point.xy / record.tile;
        const float2 extent = metal::max(0.5F * record.tile - record.joint, 0.0F);
        const float short_side = metal::min(record.tile.x, record.tile.y);
        const Arris shape{extent, metal::min3(record.arris, extent.x, extent.y)};
        const auto shoulder = [&](const Rectangular_patch patch) { return shape.radius > 0.0F ? shape.lip(patch, shape.radius) : 0.0F; };
        const auto meniscus = [&](const Rectangular_patch patch, const float edge) {
            const auto pooled = [&] {
                const float drain = 0.5F * record.pool_reach;
                const float convex = shape.radius <= drain ? edge : shape.lip(patch, drain);
                return metal::fdim(shape.lip(patch, record.pool_reach), convex);
            };
            return record.pooling > 0.0F && record.pool_reach > 0.0F ? pooled() : 0.0F;
        };
        const Rectangular_patch whole{float2(0.0F), 2.0F * extent};
        const float mean_edge = shoulder(whole);
        const float mean_pool = meniscus(whole, mean_edge);
        const float grain_pitch = 0.006F * short_side;
        const float3 extinction = metal::max(record.absorption.rgb, 0.0F) / 0.001F;
        constexpr float firing_spread = 0.34F;
        const auto sample = [&](const float2 point, const float2 window, const bool mean) {
            const float2 tile = point / record.tile;
            const Rectangular_patch patch{(metal::fract(tile) - 0.5F) * record.tile, window};
            const float fill = shape.coverage(patch);
            const auto enamel = [&] {
                const auto inside = patch.clipped(extent);
                const auto cell = lattice_split(tile).cell;
                const uint seed = hashed(cell, field.finish.seed).x;
                const float4 kiln = mean ? float4(0.5F) : unit_draws(cell, branch(field.finish.seed, 1U));
                const float2 local = safe_div(inside.local, extent);
                const float2 reach = safe_div(inside.span, extent);
                const float edge = shoulder(inside);
                const float receive = meniscus(inside, edge);
                const float flow = metal::dot(kiln.yz - 0.5F, local);
                const float pool = receive * (1.0F + (1.0F - receive) * flow);
                const float deposit = 1.0F + (kiln.x - 0.5F) * firing_spread + 0.44F * (mean_edge - edge);
                const float thickness = record.glaze_thickness * metal::max(deposit + record.pooling * (pool - mean_pool), 0.0F);
                const float4 chip = shape.chips(inside, record.spall, thickness, branch(seed, 4U), mean);
                const float chipped = chip.x;
                const float unchipped = 1.0F - chipped;
                const float retained = float(thickness > 0.0F);
                const Surface_location support = mean ? Surface_location{at.point, float3(inside.span.x, 0.0F, 0.0F), float3(0.0F, inside.span.y, 0.0F)} : at;
                const auto crack = retained > 0.0F && record.crackle > 0.0F && record.crackle_width > 0.0F ? cracks(seed, inside, support, thickness, kiln.w) : Fracture{};
                const float exposed_chip = metal::clamp(chip.w, 0.0F, chipped);
                const float flat = retained * unchipped * (1.0F - crack.mouth);
                const float worn = retained * (chipped - exposed_chip);
                const float fractured = retained * unchipped * metal::fdim(crack.mouth, crack.bare);
                const float film_in_chip = metal::clamp(metal::fma(chipped, thickness, chip.z - chip.y), 0.0F, worn * thickness);
                const float film_in_crack = metal::clamp(unchipped * metal::fma(crack.mouth, thickness, crack.clay - crack.recession), 0.0F, fractured * thickness);
                const float covered = metal::saturate(flat + worn + fractured);
                const float exposed = 1.0F - covered;
                const auto transmission = [&](const float volume, const float area) {
                    const float depth = safe_div(volume, area);
                    const float deviation = mean ? metal::min(depth, 0.5F * firing_spread * record.glaze_thickness) : 0.0F;
                    const float2 meters = field.meters_per_unit * (depth + float2(-deviation, deviation));
                    return area > 0.0F ? area * coat_transmittance(extinction, meters) : float3(0.0F);
                };
                const float film = flat * thickness + film_in_chip + film_in_crack;
                const float3 tint = transmission(flat * thickness, flat) + transmission(film_in_chip, worn) + transmission(film_in_crack, fractured);
                const float grain_weight = mean ? 0.0F : detail_weight(metal::max(inside.span.x, inside.span.y) / grain_pitch);
                const float grain = grain_weight > 0.0F ? grain_weight * gradient_noise(inside.local / grain_pitch, branch(seed, 5U)) : 0.0F;
                const float temper = (kiln.z - 0.5F) * 0.24F + 0.21F * grain;
                const float stain = unchipped * crack.stain;
                const float2 pigment = (1.0F + temper - 0.57F * stain) * float2(covered, exposed);
                const float bow = metal::dot(local, local) + metal::dot(reach, reach) / 12.0F - 2.0F / 3.0F;
                const float crown = (kiln.y - 0.5F) * bow * metal::min(0.08F * record.depth, 0.006F * short_side);
                const float base = record.depth + crown - shape.radius * edge - chip.z - unchipped * crack.clay;
                const float slope = 0.09F * record.body_roughness;
                const float clay_relief = slope * grain_pitch * grain;
                const float body = base + clay_relief;
                const float smoothing = safe_div(grain_pitch, grain_pitch + 6.0F * safe_div(film, covered));
                const float surface = base + film + clay_relief * (exposed + covered * smoothing);
                const float wear = metal::saturate(worn + edge * safe_div(record.spall, record.spall + shape.radius)) * 0.2F;
                const float sheen = metal::saturate(record.glaze_roughness * (1.0F - 0.32F * metal::saturate(record.pooling * pool)) + wear);
                const float residual = (1.0F - grain_weight * grain_weight) * slope * slope;
                const float crack_spread = safe_div(crack.variance, crack.mouth);
                const float spread = covered * (roughness_variance(sheen) + residual * smoothing * smoothing) + fractured * crack_spread;
                const float clay_spread = residual + exposed_chip * (1.0F - exposed_chip) + unchipped * crack.bare * crack_spread;
                return metal::float4x4(float4(1.0F, pool, unchipped * crack.mouth, covered), float4(body, surface, spread, clay_spread), float4(pigment, 0.0F, 0.0F), float4(tint, film));
            };
            return fill > 0.0F ? enamel() * fill : metal::float4x4(0.0F);
        };
        const auto row = [&](const float y, const float sy, const bool mean) {
            return periodic_cells(
                at.point.x,
                span.x,
                at.point.x,
                record.tile.x,
                [&](const float x, const float sx) { return sample(float2(x, y), float2(sx, sy), mean); },
                [&] { return sample(float2(0.5F * record.tile.x, y), float2(record.tile.x, sy), true); });
        };
        const bool on_tile = metal::all(metal::abs(metal::fract(phase) - 0.5F) * record.tile + 0.5F * span <= 0.5F * record.tile);
        const auto face =
            on_tile
                ? sample(at.point.xy, span, false)
                : periodic_cells(
                      at.point.y, span.y, at.point.y, record.tile.y, [&](const float y, const float sy) { return row(y, sy, false); }, [&] { return row(0.5F * record.tile.y, record.tile.y, true); });
        const float2 areas = face[0].xw;
        const float mortar = metal::saturate(1.0F - areas.x);
        const float4 glazed = premultiply(record.glaze) * float4(float3(face[2].x), areas.y);
        const float4 exposed = premultiply(record.body) * float4(float3(face[2].y), metal::fdim(areas.x, areas.y)) + premultiply(record.mortar, mortar);
        const float rough = phase_roughness(record.body_roughness, record.mortar_roughness, mortar, face[1].w);
        const float border = shape.border((metal::fract(phase) - 0.5F) * record.tile);
        const auto body = field.built(unpremultiply(glazed + exposed), face[1].x, rough, float4(face[0].xyz, border));
        const float glaze = variance_roughness(safe_div(face[1].z, areas.y, roughness_variance(record.glaze_roughness)));
        const auto coated = body.coated(areas.y, glaze, face[1].y, safe_div(face[3], float4(areas.y), float4(1.0F, 1.0F, 1.0F, 0.0F)));
        return {coated, glazed, exposed};
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material { return sampled(field, at).surface; }
};

#endif
