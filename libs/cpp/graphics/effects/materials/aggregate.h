#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/profiles.h"

struct Aggregate_moments {
    float4 pigment;
    float2 coverage;
    float height;
    float2 slope;
    float energy;

    auto operator+(const Aggregate_moments other) const -> Aggregate_moments {
        return {pigment + other.pigment, coverage + other.coverage, height + other.height, slope + other.slope, energy + other.energy};
    }

    auto operator*(const float weight) const -> Aggregate_moments { return {pigment * weight, coverage * weight, height * weight, slope * weight, energy * weight}; }

    auto over(const Aggregate_moments below) const -> Aggregate_moments { return *this + below * (1.0F - coverage.x - coverage.y); }
};

struct Aggregate_particle {
    struct Interval {
        float2 depth;
        float3 front;
        float3 back;
    };

    metal::float3x3 frame;
    float3 radii;
    float4 corners;
    bool crushed;

    static auto corner(const uint index) -> float3 {
        const float2 side = 2.0F * float2((uint2(index, index >> 1U) & 1U)) - 1.0F;
        return float3(side, side.x * side.y);
    }

    static auto corner_cuts() -> float2 { return float2(0.32F, 0.94F); }

    static auto aspect(const float2 draw) -> float2 { return metal::mix(float2(0.58F, 0.43F), float2(1.0F, 0.93F), draw); }

    static auto radius(const float2 sizes, const float fraction) -> float {
        const float2 cubes = sizes * sizes * sizes;
        return metal::powr(metal::mix(cubes.x, cubes.y, fraction), 1.0F / 3.0F);
    }

    static auto volume(const float2 radii, const float angularity) -> float {
        const float2 cuts = corner_cuts();
        const float removed = (cuts.x + cuts.y) * metal::length_squared(cuts) / 6.0F;
        const float box = (1.0F - removed) * (8.0F / 3.0F) * metal::rsqrt(3.0F);
        const float2 mean = aspect(float2(0.5F));
        return 0.5F * metal::dot(radii, radii * radii) * mean.x * mean.y * metal::mix(4.0F * M_PI_F / 3.0F, box, angularity);
    }

    static auto placed(const float radius, const float4 shape, const float4 turn, const float4 bevel, const float angularity) -> Aggregate_particle {
        const bool crushed = shape.y < angularity;
        const float2 phase = 2.0F * turn.yz;
        const float2 chord = metal::sqrt(float2(1.0F - turn.x, turn.x));
        const float4 spin = float4(chord.x * metal::sinpi(phase.x), chord.x * metal::cospi(phase.x), chord.y * metal::sinpi(phase.y), chord.y * metal::cospi(phase.y));
        const auto q = metal_packed_quaternion(spin);
        const metal::float3x3 frame(rotated(q, float3(1.0F, 0.0F, 0.0F)), rotated(q, float3(0.0F, 1.0F, 0.0F)), rotated(q, float3(0.0F, 0.0F, 1.0F)));
        const float2 cuts = corner_cuts();
        return {frame, radius * metal::select(1.0F, metal::rsqrt(3.0F), crushed) * float3(1.0F, aspect(shape.zw)), 3.0F - 2.0F * metal::mix(cuts.x, cuts.y, bevel), crushed};
    }

    auto depth_radius(const float3 ray) const -> float {
        const float3 extents = radii * ray;
        return crushed ? metal::dot(metal::abs(extents), float3(1.0F)) : metal::length(extents);
    }

    auto edge(const float3 point) const -> float4 {
        const auto polyhedron = [&] {
            const float3 axial = metal::abs(point);
            const float maximum = metal::max3(axial.x, axial.y, axial.z);
            const uint axis = metal::select(metal::select(0U, 1U, axial.y == maximum), 2U, axial.z == maximum);
            const float3 direction = metal::select(float3(0.0F), metal::sign(point), uint3(0U, 1U, 2U) == axis);
            const float4 lateral(point.x, -point.x, point.x, -point.x);
            const float4 vertical(point.y, point.y, -point.y, -point.y);
            const float4 diagonal = (lateral + vertical + point.z * float4(1.0F, -1.0F, -1.0F, 1.0F) - corners) * metal::rsqrt(3.0F);
            const float side = metal::max(metal::max(diagonal.x, diagonal.y), metal::max(diagonal.z, diagonal.w));
            const uint index = metal::max3(uint(diagonal.y == side), 2U * uint(diagonal.z == side), 3U * uint(diagonal.w == side));
            return metal::select(float4(direction, maximum - 1.0F), float4(corner(index) * metal::rsqrt(3.0F), side), side > maximum - 1.0F);
        };
        return crushed ? polyhedron() : float4(point, 0.5F * (metal::length_squared(point) - 1.0F));
    }

    auto interval(const float3 point, const float3 ray) const -> Interval {
        const auto plane = [&](const Interval held, const float3 normal, const float edge) {
            const float along = metal::dot(ray, normal);
            const float depth = safe_div(edge - metal::dot(point, normal), along);
            const bool enter = along < 0.0F && depth > held.depth.x;
            const bool exit = along > 0.0F && depth < held.depth.y;
            return Interval{metal::select(held.depth, float2(depth), bool2(enter, exit)), metal::select(held.front, normal, enter), metal::select(held.back, normal, exit)};
        };
        const auto polyhedron = [&] {
            const auto slab = [&](const uint index, const Interval held) {
                const float3 axis = float3(uint3(0U, 1U, 2U) == index);
                return plane(plane(held, axis, 1.0F), -axis, 1.0F);
            };
            const auto bevel = [&](const uint index, const Interval held) { return plane(held, corner(index), corners[index]); };
            const Interval bounds{float2(-FLT_MAX, FLT_MAX), float3(0.0F), float3(0.0F)};
            return fold(0U, 4U, 1U, fold(0U, 3U, 1U, bounds, slab), bevel);
        };
        const auto ellipsoid = [&] {
            const float inverse = 1.0F / metal::length_squared(ray);
            const float middle = -metal::dot(point, ray) * inverse;
            const float3 closest = metal::fma(ray, middle, point);
            const float half_chord = metal::sqrt(metal::max(0.0F, (1.0F - metal::length_squared(closest)) * inverse));
            return Interval{middle + float2(-half_chord, half_chord), closest - half_chord * ray, closest + half_chord * ray};
        };
        return crushed ? polyhedron() : ellipsoid();
    }
};

struct Aggregate_stock {
    float2 sizes;
    float pitch;
    float loading;
    float angularity;
    float cover;
    float clustering;
    uint seed;

    auto concentration(const float3 point, const float width) const -> float {
        const float scale = 6.0F * pitch;
        const float patch = clustering > 0.0F ? filtered_gradient(point / scale, width / scale, branch(seed, 5U)) : 0.0F;
        return metal::saturate(loading + clustering * loading * (1.0F - loading) * patch);
    }

    template <typename Color, typename Mean>
    auto section(const Surface_location at, const float2 treatment, const float relief, const Color color, const Mean pigment) const -> Aggregate_moments {
        struct Layer {
            Aggregate_moments moments;
            float2 order;
        };

        const float width = at.footprint();
        const float visible = detail_weight(width / metal::max(pitch, sizes.y));
        const float depth = at.point.z - cover;
        const auto chart = metal::transpose(surface_axes(at));
        constexpr float edge_width = 0.16F;
        const auto polished = [&](const float4 edge, const float amplitude) {
            const float inset = metal::saturate(-edge.w / edge_width);
            return float4((-6.0F * amplitude / edge_width) * inset * (1.0F - inset) * edge.xyz, amplitude * inset * inset * (3.0F - 2.0F * inset));
        };
        const auto resolved = [&] {
            const float3 point = at.point / pitch;
            const float3 spread = 0.5F * (metal::abs(at.dx) + metal::abs(at.dy));
            const float3 reach = (sizes.y + spread) / pitch;
            const float3 first = metal::floor(point - reach);
            const uint3 count = uint3(metal::floor(point + reach) - first) + 1U;
            const uint stride = count.x * count.y;
            const auto visit = [&](const uint index, const Layer held) {
                const float3 cell = first + float3(uint3(index % count.x, index / count.x % count.y, index / stride));
                const float4 place = white(cell, seed);
                const float3 offset = (point - cell - place.xyz) * pitch;
                const float separation = metal::length_squared(metal::max(metal::abs(offset) - spread, 0.0F));
                const auto particle = [&] {
                    const float4 shape = white(cell, branch(seed, 1U));
                    const float radius = Aggregate_particle::radius(sizes, shape.x);
                    const auto inspect = [&] {
                        const auto body = Aggregate_particle::placed(radius, shape, white(cell, branch(seed, 2U)), white(cell, branch(seed, 3U)), angularity);
                        const auto local = metal::transpose(body.frame);
                        const float3 axial = local * float3(0.0F, 0.0F, 1.0F);
                        const float extent = body.depth_radius(axial);
                        const auto expose = [&] {
                            const float3 p = (local * offset) / body.radii;
                            const float3 ray = axial / body.radii;
                            const float4 mark = white(cell, branch(seed, 4U));
                            const float retained = metal::saturate(0.5F - 0.5F * offset.z / extent);
                            const float bond = metal::mix(0.12F, 0.35F, mark.y);
                            const float deflect = treatment.y * float(mark.z > 1.0F - treatment.y);
                            const float clearance = metal::max(treatment.x, deflect * extent);
                            const bool loose = (treatment.x > 0.0F && retained < bond) || mark.y < treatment.y * (1.0F - retained) * 0.42F;
                            const float4 cut = body.edge(p);
                            const float3 dx = (local * at.dx) / body.radii;
                            const float3 dy = (local * at.dy) / body.radii;
                            const auto covered = [&](const float4 edge, const float fraction) {
                                return footprint_half_plane(edge.w, fraction * float2(metal::dot(edge.xyz, dx), metal::dot(edge.xyz, dy)));
                            };
                            const auto publish = [&](const float4 edge, const float4 profile, const float3 sample, const float skin, const float area) {
                                const auto visible_phase = [&] {
                                    const float solid = area * float(!loose);
                                    const float4 paint = solid > 0.0F ? color(mark, sample, width / radius, skin) * solid : float4(0.0F);
                                    const float2 slope = (chart * profile.xyz).xy;
                                    const Aggregate_moments moments{paint, float2(solid, area - solid), area * profile.w, area * slope, area * metal::length_squared(slope)};
                                    const float2 order(profile.w * float(skin > 0.0F || loose), -edge.w);
                                    const bool ahead = order.x > held.order.x || (order.x == held.order.x && order.y > held.order.y);
                                    return ahead ? Layer{moments.over(held.moments), order} : Layer{held.moments.over(moments), held.order};
                                };
                                return area > 0.0F ? visible_phase() : held;
                            };
                            const auto ground = [&] {
                                const float4 inset = polished(cut, relief * metal::mix(0.55F, 1.45F, mark.w));
                                const float central = covered(cut, 1.0F);
                                const auto filtered = [&] {
                                    const float3 a = 0.25F * (dx + dy);
                                    const float3 b = 0.25F * (dx - dy);
                                    const auto tap = [&](const float3 delta) { return covered(body.edge(p + delta), 0.5F); };
                                    return 0.25F * (tap(a) + tap(-a) + tap(b) + tap(-b));
                                };
                                const float span = 0.5F * (metal::length(dx) + metal::length(dy));
                                const float coverage = central > 0.0F && cut.w > -span && span > 0.05F ? filtered() : central;
                                return publish(cut, float4(body.frame * (inset.xyz / body.radii), inset.w), p, 0.0F, coverage);
                            };
                            const auto exposed = [&] {
                                const auto hit = body.interval(p, ray);
                                const float lo = metal::select(-clearance, 0.0F, loose);
                                const float2 endpoints = metal::clamp(hit.depth, lo, 0.0F);
                                const float middle = 0.5F * (endpoints.x + endpoints.y);
                                const float4 outline = body.edge(metal::fma(ray, middle, p));
                                const float distance = metal::select(endpoints.x, metal::max(hit.depth.y, 0.0F), loose);
                                const float3 normal = body.frame * (metal::select(hit.front, hit.back, loose) / body.radii);
                                const float planar = float(distance != lo && distance != 0.0F);
                                const float filter = width / radius;
                                const float transverse = filter * metal::length(normal.xy);
                                const float inverse = safe_div(metal::sign(normal.z), metal::length(float2(normal.z, transverse)));
                                const float3 slope(planar * inverse * normal.xy, planar);
                                const float skin = float(distance < 0.0F && distance > -clearance);
                                return publish(outline, float4(slope, -distance), metal::fma(ray, distance, p), skin, covered(outline, 1.0F));
                            };
                            return clearance > 0.0F || loose ? exposed() : ground();
                        };
                        return depth - offset.z >= extent && metal::abs(offset.z) <= extent + spread.z ? expose() : held;
                    };
                    return separation < radius * radius ? inspect() : held;
                };
                return separation < sizes.y * sizes.y && place.w < concentration((cell + place.xyz) * pitch, 0.0F) ? particle() : held;
            };
            const Layer empty{Aggregate_moments{}, float2(-FLT_MAX)};
            return fold(0U, stride * count.z, 1U, empty, visit).moments;
        };
        const auto mean = [&] {
            const float radius = Aggregate_particle::radius(sizes, 0.5F);
            const float h = radius * 0.5F * (1.0F + Aggregate_particle::aspect(float2(0.5F)).y);
            const float z = metal::clamp(depth / h - 1.0F, -1.0F, 1.0F);
            const float wall = 0.5F + z * (0.75F - 0.25F * z * z);
            const float intensity = Aggregate_particle::volume(sizes, angularity) * concentration(at.point, width) / (pitch * pitch * pitch);
            const float coverage = 1.0F - metal::exp(-wall * intensity);
            const float loss = metal::saturate(0.21F * treatment.y + 0.16F * treatment.x / h);
            const float crown = metal::min(treatment.x + treatment.y * h, h);
            const float solid = coverage * (1.0F - loss);
            const float height = solid * (0.75F * relief + 0.5F * crown) - coverage * loss * h;
            const float wear = relief / (edge_width * radius);
            const float slope = crown / h;
            return Aggregate_moments{solid * pigment(), float2(solid, coverage - solid), height, float2(0.0F), coverage * (0.2F * wear * wear + 0.5F * slope * slope + loss)};
        };
        const auto detail = visible > 0.0F ? resolved() * visible : Aggregate_moments{};
        return visible < 1.0F ? detail + mean() * (1.0F - visible) : detail;
    }
};

#endif
