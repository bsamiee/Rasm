#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/profiles.h"

struct Surface_moments {
    float4 pigment;
    float3 coverage;
    float2 slope;
    float height;
    float energy;

    auto operator+(const Surface_moments other) const -> Surface_moments {
        return {pigment + other.pigment, coverage + other.coverage, slope + other.slope, height + other.height, energy + other.energy};
    }

    auto operator*(const float weight) const -> Surface_moments { return {pigment * weight, coverage * weight, slope * weight, height * weight, energy * weight}; }

    auto cavity(const Surface_moments other) const -> Surface_moments {
        const bool deeper = height * other.coverage.x <= other.height * coverage.x;
        return deeper ? *this + other * (1.0F - coverage.x) : other + *this * (1.0F - other.coverage.x);
    }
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

    auto support(const float3 axis) const -> float {
        const float3 toward = radii * axis;
        const float3 lengths = metal::abs(toward);
        const bool3 side = toward > 0.0F;
        const uint index = uint(side.x) + 2U * uint(side.y);
        const float clipped = float(side.z == (side.x == side.y)) * (3.0F - corners[index]) * metal::min3(lengths.x, lengths.y, lengths.z);
        return metal::select(metal::length(toward), metal::dot(lengths, float3(1.0F)) - clipped, crushed);
    }

    auto edge(const float3 point) const -> float4 {
        const auto polyhedron = [&] {
            const float3 axial = metal::abs(point);
            const float maximum = metal::max3(axial.x, axial.y, axial.z);
            const uint axis = metal::select(metal::select(0U, 1U, axial.y == maximum), 2U, axial.z == maximum);
            const float3 direction = metal::select(float3(0.0F), metal::sign(point), uint3(0U, 1U, 2U) == axis);
            const float4 diagonal = (point * metal::float4x3(corner(0U), corner(1U), corner(2U), corner(3U)) - corners) * metal::rsqrt(3.0F);
            const float side = metal::max(metal::max(diagonal.x, diagonal.y), metal::max(diagonal.z, diagonal.w));
            const uint index = metal::max3(uint(diagonal.y == side), 2U * uint(diagonal.z == side), 3U * uint(diagonal.w == side));
            return metal::select(float4(direction, maximum - 1.0F), float4(corner(index) * metal::rsqrt(3.0F), side), side > maximum - 1.0F);
        };
        return crushed ? polyhedron() : float4(point, 0.5F * (metal::length_squared(point) - 1.0F));
    }

    auto interval(const float3 point, const float3 ray) const -> Interval {
        const auto plane = [&](const Interval held, const float3 normal, const float edge) {
            const float along = metal::dot(ray, normal);
            const float gap = edge - metal::dot(point, normal);
            const float depth = safe_div(gap, along);
            const bool enter = along < 0.0F && depth > held.depth.x;
            const bool exit = along > 0.0F && depth < held.depth.y;
            const float2 bounds = metal::select(held.depth, float2(depth), bool2(enter, exit));
            return Interval{metal::select(bounds, float2(FLT_MAX, -FLT_MAX), along == 0.0F && gap < 0.0F), metal::select(held.front, normal, enter), metal::select(held.back, normal, exit)};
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
    float2 clustering;
    uint seed;
    uint priority;

    static auto intensity(const float fraction) -> float {
#pragma METAL fp math_mode(safe)
        const float clear = metal::max(1.0F - fraction, 0.5F * FLT_EPSILON);
        return clear < 1.0F ? -metal::log(clear) * (fraction / (1.0F - clear)) : fraction;
    }

    static auto graded(const float2 sizes, const float density, const float pitch_limit, const float angularity, const float cover, const float2 clustering, const uint seed, const uint priority)
        -> Aggregate_stock {
        const float volume = Aggregate_particle::volume(sizes, angularity);
        const float pitch = metal::min(pitch_limit, metal::powr(volume, 1.0F / 3.0F));
        return {sizes, pitch, density * safe_div(pitch * pitch * pitch, volume), angularity, cover, clustering, seed, priority};
    }

    struct Hit {
        float4 point;
        float4 normal_height;
        float4 mark;
        float2 order = float2(-INFINITY);
        float2 span;
        float radius;
        uint grade;
        uint priority;
        bool loose;

        auto area() const -> float { return span.y - span.x; }

        auto precedes(const Hit other) const -> bool {
            return order.x > other.order.x || (order.x == other.order.x && (priority > other.priority || (priority == other.priority && order.y > other.order.y)));
        }

        auto wider(const Hit other) const -> bool { return area() > other.area() || (area() == other.area() && precedes(other)); }
    };

    struct Section {
        Hit front;
        Hit widest;
        Hit second;
        float crossed;

        auto operator+(const Section other) const -> Section {
            const Hit nearest = other.front.precedes(front) ? other.front : front;
            const bool first = widest.wider(other.widest);
            const Hit top = first ? widest : other.widest;
            const Hit runner = first ? other.widest : widest;
            const Hit alternate = second.wider(other.second) ? second : other.second;
            return {nearest, top, runner.wider(alternate) ? runner : alternate, crossed + other.crossed};
        }
    };

    auto concentration(const float3 point, const float width) const -> float {
        const float patch = clustering.y > 0.0F ? filtered_gradient(point / clustering.x, width / clustering.x, branch(seed, 5U)) : 0.0F;
        return loading * metal::max(0.0F, 1.0F + clustering.y * patch);
    }

    auto section(const float3 point,
        const float3 offset,
        const float3 line,
        const float width,
        const float2 treatment,
        const float relief,
        const uint grade,
        const int4 address,
        const uint key,
        const float4 shape,
        const float radius,
        const Section held) const -> Section {
        const auto body = Aggregate_particle::placed(radius, shape, unit_draws(address, branch(key, 2U)), unit_draws(address, branch(key, 3U)), angularity);
        const auto inverse = metal::transpose(body.frame);
        const float3 axial = inverse[2];
        const float front = body.support(-axial);
        const float3 local = (inverse * offset) / body.radii;
        const float4 mark = unit_draws(address, branch(key, 4U));
        const float order = unit_draws(address, branch(key, 6U)).w;
        const float back = body.support(axial);
        const float retained = metal::smoothstep(0.0F, 1.0F, (back - offset.z) / (front + back));
        const float bond = metal::mix(0.12F, 0.35F, mark.y);
        const bool loose = (treatment.x > 0.0F && retained < bond) || mark.y < treatment.y * (1.0F - retained) * 0.42F;
        const float cleave = metal::smoothstep(0.0F, 1.0F, 1.0F + safe_div(mark.z - 1.0F, treatment.y));
        const float sweep = metal::max(treatment.x, treatment.y * front * cleave);
        const auto ground = [&] {
            const auto profile = [&](const float3 sample, const float4 wall, const float2 bounds) {
                constexpr float rim = 0.24F;
                const float t = metal::saturate(-wall.w / rim);
                const float lift = relief * metal::mix(0.55F, 1.45F, mark.w);
                const float3 gradient = body.frame * (wall.xyz / body.radii) * ((-6.0F * lift / rim) * t * (1.0F - t));
                return Hit{float4(sample, 0.0F), float4(gradient, lift * metal::smoothstep(0.0F, 1.0F, t)), mark, float2(0.0F, order), bounds, radius, grade, priority, false};
            };
            const float4 wall = body.edge(local);
            const float3 axis = (inverse * line) / body.radii;
            const float2 point_span = float2(-0.5F, 0.5F) * float(wall.w <= 0.0F);
            const float2 bounds = metal::any(line != 0.0F) ? metal::clamp(body.interval(local, axis).depth, -0.5F, 0.5F) : point_span;
            const auto slice = [&] {
                const float3 middle = metal::fma(axis, 0.5F * (bounds.x + bounds.y), local);
                const auto center = wall.w <= 0.0F ? profile(local, wall, bounds) : Hit{};
                return Section{center, profile(middle, body.edge(middle), bounds), Hit{}, bounds.y - bounds.x};
            };
            return bounds.y > bounds.x ? slice() : Section{};
        };
        const auto exposed = [&] {
            const float3 ray = axial / body.radii;
            const auto span = body.interval(local, ray);
            const float from = metal::select(-sweep, 0.0F, loose);
            const bool visible = span.depth.x < span.depth.y && span.depth.x <= 0.0F && span.depth.y > from;
            const float z = metal::select(metal::max(from, span.depth.x), span.depth.y, loose);
            const float3 direction = body.frame * (metal::select(span.front, span.back, loose) / body.radii);
            const float transverse = metal::length(direction.xy) * metal::max(0.06F, width / radius);
            const float rise = safe_div(metal::sign(direction.z), metal::length(float2(direction.z, transverse)));
            const bool shoulder = z > from;
            const float3 gradient = float(shoulder) * float3(rise * direction.xy, 1.0F);
            const float ordering = metal::select(-z, -safe_div(1.0F, z, FLT_MAX), loose);
            const Hit hit{float4(metal::fma(ray, z, local), float(shoulder && !loose)), float4(gradient, -z), mark, float2(ordering, order), float2(-0.5F, 0.5F), radius, grade, priority, loose};
            return visible ? Section{hit, hit, Hit{}, hit.area()} : Section{};
        };
        const auto cut = [&] { return sweep > 0.0F || loose ? exposed() : ground(); };
        return point.z - offset.z - front >= cover ? held + cut() : held;
    }

    auto sampled(const float3 point, const float3 line, const float width, const float2 treatment, const float relief, const uint grade) const -> Section {
        const auto lattice = lattice_split(point / pitch);
        const float3 position = lattice.local.xyz;
        const float limit = loading * (1.0F + clustering.y);
        const float clearance = metal::max(treatment.x, treatment.y * sizes.y);
        const float3 spread = 0.5F * metal::abs(line);
        const float3 reach = (sizes.y + spread) / pitch;
        const float3 first = metal::floor(position - reach - float3(0.0F, 0.0F, clearance / pitch));
        const uint3 count = uint3(metal::floor(position + reach) - first) + 1U;
        const uint plane = count.x * count.y;

        struct Arrival {
            float time;
            Section section;
        };

        const auto separation = [&](const float3 low, const float3 high) { return metal::length_squared(metal::max(metal::max(low - float3(0.0F, 0.0F, clearance), -high) - spread, 0.0F)); };
        const auto visit = [&](const uint index, const Section held) {
            const float3 cell = first + float3(uint3(index % count.x, index / count.x % count.y, index / plane));
            const float3 corner = (position - cell) * pitch;
            const int4 address = lattice_neighbor(lattice.cell, float4(cell, 0.0F));
            const auto event = [&](const uint ordinal, const Arrival arrival) {
                const uint key = branch(seed, ordinal);
                const float4 draw = unit_draws(address, key);
                const float time = arrival.time - metal::log(1.0F - draw.w);
                const float3 offset = corner - draw.xyz * pitch;
                const float distance = separation(offset, offset);
                const auto candidate = [&] {
                    const float4 shape = unit_draws(address, branch(key, 1U));
                    const float radius = Aggregate_particle::radius(sizes, shape.x);
                    return distance < radius * radius ? section(point, offset, line, width, treatment, relief, grade, address, key, shape, radius, arrival.section) : arrival.section;
                };
                const bool reachable = time < limit && distance < sizes.y * sizes.y && time < concentration(point - offset, 0.0F);
                return Arrival{time, reachable ? candidate() : arrival.section};
            };
            const auto arrivals = [&] { return fold(0U, UINT_MAX, 1U, Arrival{0.0F, held}, event, [&](const Arrival arrival) { return arrival.time < limit; }).section; };
            return separation(corner - pitch, corner) < sizes.y * sizes.y ? arrivals() : held;
        };
        const bool visible = loading > 0.0F && point.z + spread.z > cover;
        return visible ? fold(0U, plane * count.z, 1U, Section{}, visit) : Section{};
    }

    auto mean(const Surface_location at, const float2 treatment, const float relief, const float4 pigment, const uint grade) const -> Surface_moments {
        const float radius = Aggregate_particle::radius(sizes, 0.5F);
        const float2 aspect = Aggregate_particle::aspect(float2(0.5F));
        const float support = metal::mix(metal::sqrt((1.0F + metal::length_squared(aspect)) / 3.0F), (1.0F + aspect.x + aspect.y) * 0.5F * metal::rsqrt(3.0F), angularity);
        const float depth = metal::saturate((at.point.z - cover) / (2.0F * support * sizes.y));
        const float ratio = sizes.x / sizes.y;
        const float cutoff = metal::max(ratio, depth);
        const float first = ratio * ratio * ratio;
        const float last = cutoff * cutoff * cutoff;
        const float body = 0.5F * (1.0F + first);
        const float cap = 0.5F * (last - first) * (last + first) + depth * depth * (2.25F * (1.0F - cutoff * last) - 2.0F * depth * (1.0F - last));
        const float wall = metal::saturate(safe_div(cap, (1.0F - first) * body, metal::smoothstep(0.0F, 1.0F, depth)));
        const float h = radius * support;
        const float clearance = metal::max(treatment.x, treatment.y * treatment.y * h);
        const float lift = clearance / h;
        const float intensity = wall * Aggregate_particle::volume(sizes, angularity) * concentration(at.point, at.footprint()) / (pitch * pitch * pitch);
        const float reach = intensity * (1.0F + 0.75F * lift);
        const float loss = metal::saturate(0.21F * treatment.y + 0.16F * treatment.x / h);
        const float solid = reach * (1.0F - loss);
        const float height = solid * (0.75F * relief + 0.5F * clearance) - intensity * loss * h;
        const float wear = relief / radius;
        const float energy = reach * (3.1F * wear * wear + 0.5F * lift * lift + loss);
        return {solid * pigment, float3(solid * float(grade == 0U), solid * float(grade != 0U), reach - solid), float2(0.0F), height, energy};
    }
};

template <size_t Grades, typename Color, typename Mean>
static inline auto aggregate_section(const metal::array<Aggregate_stock, Grades> stocks, const Surface_location at, const float2 treatment, const float relief, const Color color, const Mean pigment)
    -> Surface_moments {
    struct Grade {
        float detail;
        Surface_moments mean;
    };

    const float width = at.footprint();
    const auto grades = fold(0U, Grades, 1U, metal::array<Grade, Grades>{}, [&](const uint index, metal::array<Grade, Grades> held) {
        const auto stock = stocks[index];
        const bool active = stock.loading > 0.0F && at.point.z + 0.5F * (metal::abs(at.dx.z) + metal::abs(at.dy.z)) > stock.cover;
        const auto visible = [&] {
            const float detail = detail_weight(0.5F * width / metal::max(stock.pitch, stock.sizes.y));
            return Grade{detail, detail < 1.0F ? stock.mean(at, treatment, relief, pigment(index), index) : Surface_moments{}};
        };
        held[index] = active ? visible() : Grade{};
        return held;
    });
    const bool across = metal::length_squared(at.dx) >= metal::length_squared(at.dy);
    const float3 along = metal::select(at.dy, at.dx, across);
    const float3 transverse = metal::select(at.dx, at.dy, across);
    const bool ground = metal::all(treatment == 0.0F);
    const float3 line = 0.5F * along * float(ground);
    const auto chart = metal::transpose(surface_axes(at));
    const auto filtered = [&](const float3 point) {
        const auto rays = fold(0U, Grades, 1U, metal::array<Aggregate_stock::Section, Grades>{}, [&](const uint index, metal::array<Aggregate_stock::Section, Grades> held) {
            held[index] = grades[index].detail > 0.0F ? stocks[index].sampled(point, line, width, treatment, relief, index) : Aggregate_stock::Section{};
            return held;
        });
        return fold(0U, 1U << Grades, 1U, Surface_moments{}, [&](const uint mask, const Surface_moments held) {
            const auto exact = [&](const uint index) { return (mask & (1U << index)) != 0U; };
            const float share =
                fold(0U, Grades, 1U, 1.0F, [&](const uint index, const float weight) { return weight * metal::select(1.0F - grades[index].detail, grades[index].detail, exact(index)); });
            const auto mixture = [&] {
                const auto section =
                    fold(0U, Grades, 1U, Aggregate_stock::Section{}, [&](const uint index, const Aggregate_stock::Section front) { return exact(index) ? front + rays[index] : front; });
                const auto means = fold(0U, Grades, 1U, metal::array<Surface_moments, 2>{}, [&](const uint index, metal::array<Surface_moments, 2> sum) {
                    const uint layer = stocks[index].priority * uint(ground);
                    sum[layer] = sum[layer] + grades[index].mean * float(!exact(index));
                    return sum;
                });
                const float2 candidates(metal::dot(means[0].coverage, float3(1.0F)), metal::dot(means[1].coverage, float3(1.0F)));
                const auto range = [&](const float2 rank) {
                    const float2 occlusion = candidates * rank;
                    const float2 clear = metal::exp(-occlusion);
                    const float2 mass = safe_div(float2(optical_coverage(occlusion.x), optical_coverage(occlusion.y)), candidates, rank);
                    return metal::float2x2(mass * float2(clear.y, 1.0F), clear);
                };
                const auto conditional = [&](const float2 mass) { return means[0] * mass.x + means[1] * mass.y; };
                const auto background = conditional(range(float2(1.0F))[0]);
                const auto contrast = [&](const Aggregate_stock::Hit grain) {
                    const float2 slope = (chart * grain.normal_height.xyz).xy;
                    const float3 phase = float3(!grain.loose && grain.grade == 0U, !grain.loose && grain.grade != 0U, grain.loose);
                    const float4 tint = color(grain.grade, grain.mark, grain.point.xyz, width / grain.radius, grain.point.w) * float(!grain.loose);
                    const Surface_moments surface{tint, phase, slope, grain.normal_height.w, metal::length_squared(slope)};
                    const float rank = 1.0F - grain.order.y;
                    const auto cover = range(metal::select(float2(rank, 1.0F), float2(0.0F, rank), ground && grain.priority != 0U));
                    return surface * (cover[1].x * cover[1].y) + conditional(cover[0]) + background * -1.0F;
                };
                const auto contribution = [&](const Aggregate_stock::Hit grain, const float weight) { return weight > 0.0F ? contrast(grain) * weight : Surface_moments{}; };
                const float2 area(section.widest.area(), section.second.area());
                const float2 common(metal::max(section.widest.span.x, section.second.span.x), metal::min(section.widest.span.y, section.second.span.y));
                const float2 exclusive = area - metal::max(0.0F, common.y - common.x) * float2(section.second.precedes(section.widest), !section.second.precedes(section.widest));
                const float overlap = metal::smoothstep(0.0F, 0.18F, section.crossed - area.x - area.y);
                const auto exposed = background + contribution(section.widest, exclusive.x * (1.0F - overlap)) + contribution(section.second, exclusive.y * (1.0F - overlap));
                return exposed + contribution(section.front, overlap * float(section.front.area() > 0.0F));
            };
            return share > 0.0F ? held + mixture() * share : held;
        });
    };
    const float detail = fold(0U, Grades, 1U, 0.0F, [&](const uint index, const float held) { return metal::max(grades[index].detail, held); });
    const uint samples = width > 0.0F && detail > 0.0F ? 4U : 1U;
    const auto integrate = [&](const uint index, const Surface_moments held) {
        constexpr float tap = 0.288675135F;
        const float2 offset(0.5F * float(index & 1U) - 0.25F, tap * (2.0F * float(index >> 1U) - 1.0F));
        const float3 displacement = (along * offset.x + transverse * offset.y) * float(samples > 1U);
        return held + filtered(at.point + displacement);
    };
    return fold(0U, samples, 1U, Surface_moments{}, integrate) * (1.0F / float(samples));
}

#endif
