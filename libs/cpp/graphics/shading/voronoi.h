#pragma once

#ifdef __METAL_VERSION__
#include "gradient_noise.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Noise_sample {
    float value;
    float4 site;
};

struct Voronoi_site {
    float order;
    float4 site;
    int4 cell;
};

struct Voronoi_neighbors {
    Voronoi_site first;
    Voronoi_site second;
    bool complete;
};

struct Voronoi_plane {
    float distance;
    float4 normal;
};

struct Voronoi_face {
    Voronoi_plane plane;
    int4 neighbor;
};

struct Voronoi_section {
    Voronoi_plane edge;
    float2 interval;
};

struct Cell_metric {
    int rank;
    float exponent;
    float support;

    static auto localized(const int rank, const float exponent, const float randomness) -> Cell_metric {
#pragma METAL fp math_mode(safe)
        return {rank, exponent, rank == 1 || exponent >= 1.0F ? INFINITY : 0.5F * float(rank) * (1.0F + randomness) + 2.0F};
    }

    auto order(const float4 delta) const -> float;

    auto distance(const float order) const -> float {
        return rank == 1 || exponent == 1.0F || exponent == INFINITY ? order : exponent == 2.0F ? metal::sqrt(order / float(rank)) : metal::precise::exp(order);
    }

    auto reach(const float order) const -> float {
        const auto radial = [&] {
            const float spread = metal::precise::log(float(rank)) / exponent;
            return metal::isfinite(spread) ? metal::precise::exp(order + spread) : INFINITY;
        };
        const float radius = rank == 1 || exponent == INFINITY ? order : exponent == 1.0F ? order * float(rank) : exponent == 2.0F ? metal::sqrt(order) : radial();
        return metal::min(radius, support);
    }
};

struct Cell_lattice {
    Lattice_point point;
    int rank;
    float randomness;
    uint field;

    Cell_lattice(const Noise_point sample, const float jitter, const uint seed)
        : point(lattice_split(sample)), rank(sample.rank), randomness(jitter > 0.0F ? metal::min(jitter, 1.0F) : 0.0F), field(seed) {}

    auto metric(const float exponent) const -> Cell_metric { return Cell_metric::localized(rank, exponent, randomness); }

    auto gap(const float4 center, const float4 offset) const -> float4 { return ranked(center - metal::clamp(center, offset, offset + randomness), rank); }

    template <bool Expand, bool Sphere, typename T, typename Step>
    auto within(const float4 center, const float window, const float4 scanned, const T initial, const Step step) const -> T {
        const float radius = metal::nextafter(window, INFINITY);
        const int4 first = int4(ranked(metal::ceil(center - radius - randomness), rank));
        const int4 last = int4(ranked(metal::floor(center + radius), rank));
        const int4 size = last - first + 1;
        const int4 stride(1, size.x, size.x * size.y, size.x * size.y * size.z);
        const float squared = radius * radius;
        const auto visited = [&](const uint index, const T held) {
            const float4 offset = float4(first + int4(int(index)) / stride % size);
            const bool covered = Expand && metal::all(metal::abs(offset - scanned) <= 1.0F);
            const auto reaches = [&] { return metal::length_squared(gap(center, offset)) <= squared; };
            return !covered && (!Sphere || reaches()) ? step(held, offset) : held;
        };
        const bool beyond = !Expand || metal::any(float4(first) < scanned - 1.0F || float4(last) > scanned + 1.0F);
        return beyond && metal::all(first <= last) ? fold(0U, uint(stride.w * size.w), 1U, initial, visited) : initial;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [METRICS]

static inline auto cell_axis_maximum(const float4 value) -> float { return metal::max(metal::max(value.x, value.y), metal::max(value.z, value.w)); }

static inline auto cell_exponential_loss(const float4 power, const float4 raised) -> float4 {
    const float4 half_power = 0.5F * metal::max(power, -1.0F);
    return metal::select(1.0F - raised, -2.0F * metal::precise::exp(half_power) * metal::precise::sinh(half_power), power >= -1.0F);
}

inline auto Cell_metric::order(const float4 delta) const -> float {
#pragma METAL fp math_mode(safe)
    const float4 magnitude = ranked(metal::abs(delta), rank);
    const float largest = cell_axis_maximum(magnitude);
    const float shoulder = support - largest;
    const auto mean = [&](const float4 value) { return metal::dot(ranked(value, rank), float4(1.0F / float(rank))); };
    const auto logarithm = [&] {
        const float peak = metal::precise::log(largest);
        const float4 ratio = metal::select(metal::precise::log(magnitude) - peak, float4(-INFINITY), magnitude == 0.0F);
        const float4 power = exponent * ratio;
        const float4 raised = metal::precise::exp(power);
        const auto mean_logarithm = [&] {
            const float4 loss = cell_exponential_loss(power, raised);
            const float deficit = mean(loss);
            const auto shallow = [&] { return mean(metal::select(ratio, -loss / exponent, metal::abs(power) >= FLT_EPSILON)); };
            return deficit < FLT_EPSILON ? shallow() : -2.0F * metal::precise::atanh(deficit / (2.0F - deficit)) / exponent;
        };
        const float power_mean = peak + (exponent >= 0.125F ? metal::precise::log(mean(raised)) / exponent : mean_logarithm());
        const auto localized = [&] {
            const float coverage = smootherstep(shoulder);
            const float penalty = (1.0F - exponent) * (1.0F - coverage) / coverage;
            return metal::precise::log(metal::precise::exp(power_mean) + penalty);
        };
        return shoulder >= 1.0F ? power_mean : localized();
    };
    return shoulder <= 0.0F       ? INFINITY
           : rank == 1            ? magnitude.x
           : exponent == 1.0F     ? mean(magnitude)
           : exponent == 2.0F     ? metal::length_squared(magnitude)
           : exponent == INFINITY ? largest
           : largest > 0.0F       ? logarithm()
                                  : -INFINITY;
}

// --- [SITES]

static inline auto cell_site_reach(const int rank, const float randomness, const float exponent) -> float {
    const float axis = (1.0F + randomness) * 0.5F;
    const float reach = rank == 1 ? axis : exponent == 2.0F ? axis * metal::sqrt(float(rank)) : axis * metal::precise::powr(float(rank), 1.0F / exponent);
    return metal::min(reach, Cell_metric::localized(rank, exponent, randomness).support);
}

static inline auto cell_site(const int4 cell, const float4 offset, const int rank, const float randomness, const uint field) -> float4 {
    return randomness == 0.0F ? offset : offset + ranked(unit_draws(lattice_neighbor(cell, offset), field) * randomness, rank);
}

static inline auto cell_precedes(const int4 cell, const int4 other) -> bool {
    const bool4 earlier = cell < other;
    const bool4 later = cell > other;
    return earlier.w || (!later.w && (earlier.z || (!later.z && (earlier.y || (!later.y && earlier.x)))));
}

static inline auto voronoi_precedes(const float4 at, const Voronoi_site candidate, const Voronoi_site held) -> bool {
    const auto tied = [&] {
        const float2 squared(metal::distance_squared(at, candidate.site), metal::distance_squared(at, held.site));
        return squared.x < squared.y || (squared.x == squared.y && cell_precedes(candidate.cell, held.cell));
    };
    return candidate.order < held.order || (candidate.order == held.order && candidate.order != INFINITY && tied());
}

template <bool Pair = true>
static inline auto voronoi_ranked(const Cell_lattice lattice, const Cell_metric metric, const float maximum_reach) -> Voronoi_neighbors {
    const Voronoi_site farthest{INFINITY, float4(0.0F), int4(0)};
    const float4 at = lattice.point.local;
    const auto ceiling = [](const Voronoi_neighbors held) { return (Pair ? held.second : held.first).order; };
    const auto regular = [&] {
        const int4 upper = lattice_neighbor(lattice.point.cell, ranked(float4(1.0F), lattice.rank));
        const bool4 choose_upper = at > 0.5F || (at == 0.5F && upper < lattice.point.cell);
        const float4 point = metal::select(float4(0.0F), float4(1.0F), choose_upper);
        const Voronoi_site first{metric.order(point - at), point, lattice_neighbor(lattice.point.cell, point)};
        const auto next = [&](const uint face, const Voronoi_site held) {
            const bool4 axis = uint4(0U, 1U, 2U, 3U) == face / 2U;
            const float4 site = point + metal::select(float4(0.0F), float4((face & 1U) != 0U ? 1.0F : -1.0F), axis);
            const Voronoi_site candidate{metric.order(site - at), site, lattice_neighbor(lattice.point.cell, site)};
            return voronoi_precedes(at, candidate, held) ? candidate : held;
        };
        return Voronoi_neighbors{first, Pair ? fold(0U, 2U * uint(lattice.rank), 1U, farthest, next) : farthest, true};
    };
    const auto nearer = [&](const Voronoi_neighbors held, const float4 offset) {
        const int4 cell = lattice_neighbor(lattice.point.cell, offset);
        const float4 site = cell_site(lattice.point.cell, offset, lattice.rank, lattice.randomness, lattice.field);
        const Voronoi_site incoming{metric.order(site - at), site, cell};
        return voronoi_precedes(at, incoming, held.first)            ? Voronoi_neighbors{incoming, held.first, held.complete}
               : Pair && voronoi_precedes(at, incoming, held.second) ? Voronoi_neighbors{held.first, incoming, held.complete}
                                                                     : held;
    };
    const auto pruned = [&](const Voronoi_neighbors held, const float4 offset) {
        return metric.order(lattice.gap(at, offset)) <= metal::nextafter(ceiling(held), INFINITY) ? nearer(held, offset) : held;
    };
    const auto neighbor = [&](const Voronoi_neighbors held, const float4 offset) {
        const bool inexpensive = metric.exponent == 1.0F || metric.exponent == 2.0F || metric.exponent == INFINITY;
        return inexpensive ? pruned(held, offset) : nearer(held, offset);
    };
    const auto jittered = [&] {
        const Voronoi_neighbors local = lattice_fold<3>(Voronoi_neighbors{farthest, farthest, true}, lattice.rank, neighbor);
        const int digits = metal::numeric_limits<int>::digits / lattice.rank;
        const float addressable = metal::nextafter(metal::ldexp(1.0F, digits - 1), 0.0F) - 2.0F;
        const float reach = metric.reach(ceiling(local));
        const float span = metal::min3(reach, maximum_reach, addressable);
        const Voronoi_neighbors closest = lattice.within<true, false>(at, span, float4(0.0F), local, pruned);
        return Voronoi_neighbors{closest.first, closest.second, span >= reach || span >= metric.reach(ceiling(closest))};
    };
    return lattice.randomness > 0.0F ? jittered() : regular();
}

template <bool Pair = true>
static inline auto voronoi_ranked(const Cell_lattice lattice, const float exponent) -> Voronoi_neighbors {
    const Cell_metric metric = lattice.metric(exponent);
    return voronoi_ranked<Pair>(lattice, metric, metric.support);
}

static inline auto voronoi_nearest(const Cell_lattice lattice, const float exponent) -> Voronoi_site { return voronoi_ranked<false>(lattice, exponent).first; }

template <typename Then>
static inline auto cell_ranked(const Noise_point point, const float exponent, const float randomness, const uint field, const Then then) {
    const Cell_lattice lattice{point, randomness, field};
    const Cell_metric metric = lattice.metric(exponent);
    const Voronoi_neighbors nearest = voronoi_ranked(lattice, metric, metric.support);
    const auto placed = [&](const Voronoi_site found) { return Noise_sample{metric.distance(found.order), lattice.point.origin + found.site}; };
    return then(placed(nearest.first), placed(nearest.second));
}

static inline auto cell_smoothed(const Cell_lattice lattice, const float exponent, const float2 widths) -> Noise_sample {
#pragma METAL fp math_mode(safe)
    const Cell_metric metric = lattice.metric(exponent);
    const float limit = metal::min(metric.support, cell_site_reach(lattice.rank, lattice.randomness, exponent) + 1.0F);
    const auto blended = [&](const Noise_sample held, const float4 offset) {
        const float4 site = cell_site(lattice.point.cell, offset, lattice.rank, lattice.randomness, lattice.field);
        const float4 delta = site - lattice.point.local;
        const float shoulder = limit - cell_axis_maximum(metal::abs(delta));
        const auto included = [&] {
            const float window = smootherstep(metal::min(1.0F, shoulder));
            const float measure = metric.distance(metric.order(delta));
            const float distance = measure + widths.x * (1.0F - window) / window;
            const auto softened = [&] {
                const float mix = metal::smoothstep(0.0F, 1.0F, 0.5F + 0.5F * ((held.value - distance) / widths.x));
                const float2 correction = widths * (mix * (1.0F - mix));
                return Noise_sample{metal::mix(held.value, distance, mix) - correction.x, metal::mix(held.site, site, mix) - ranked(float4(correction.y), lattice.rank)};
            };
            return distance == INFINITY ? held : held.value == INFINITY ? Noise_sample{distance, site} : softened();
        };
        return shoulder > 0.0F ? included() : held;
    };
    return lattice.within<false, false>(lattice.point.local, limit, float4(0.0F), Noise_sample{INFINITY, float4(0.0F)}, blended);
}

// --- [BOUNDARIES]

static inline auto voronoi_bisector(const float4 local, const float4 first, const float4 other) -> Voronoi_plane {
    const float4 delta = other - first;
    const float4 normal = safe_normalize(delta);
    return {metal::any(normal != 0.0F) ? metal::dot(metal::fma(float4(0.5F), delta, first - local), normal) : INFINITY, normal};
}

static inline auto voronoi_edge(const Cell_lattice lattice, const Voronoi_site closest) -> Voronoi_face {
    const float4 local = lattice.point.local;
    const auto measure = [&](const Voronoi_face held, const float4 offset) {
        const Voronoi_plane plane = voronoi_bisector(local, closest.site, cell_site(lattice.point.cell, offset, lattice.rank, lattice.randomness, lattice.field));
        return plane.distance < held.plane.distance ? Voronoi_face{plane, lattice_neighbor(lattice.point.cell, offset)} : held;
    };
    const Voronoi_face nearby = lattice_fold<3>(Voronoi_face{{INFINITY, float4(0.0F)}, closest.cell}, lattice.rank, measure);
    const float reach = metal::distance(closest.site, local) + 2.0F * metal::max(nearby.plane.distance, 0.0F);
    const Voronoi_face face = lattice.randomness > 0.0F ? lattice.within<true, true>(local, reach, float4(0.0F), nearby, measure) : nearby;
    return {{metal::max(face.plane.distance, 0.0F), face.plane.normal}, face.neighbor};
}

static inline auto voronoi_metric_edge(const Cell_lattice lattice, const Voronoi_site closest, const float exponent, const float reach, const float pixel) -> Voronoi_plane {
#pragma METAL fp math_mode(safe)
    const float4 at = lattice.point.local;
    const Cell_metric metric = lattice.metric(exponent);
    const float window = metal::min(reach, metal::distance(at, closest.site) + 1.0F + metal::sqrt(float(lattice.rank)) * lattice.randomness);
    const float4 margin = ranked(float4(window), lattice.rank);
    const auto measure = [&](const float4 delta) { return metric.order(delta); };
    const float upper = measure(metal::abs(at - closest.site) + margin);
    const float bound = window + metric.reach(upper);
    const float step = metal::clamp(0.5F * pixel, metal::sqrt(FLT_EPSILON), 0.5F);
    const auto scores = [&](const float4 point, const float4 site) { return float2(measure(point - closest.site), measure(point - site)); };
    const auto crosses = [&](const float4 point, const Voronoi_site other) {
        const float2 order = scores(point, other.site);
        return voronoi_precedes(point, {order.y, other.site, other.cell}, {order.x, closest.site, closest.cell});
    };
    const auto boundary = [&](const float4 end, const Voronoi_site other) {
        const float4 delta = end - at;
        const float tolerance = metal::max(0.25F * pixel / metal::max(metal::length(delta), FLT_MIN), FLT_EPSILON);
        const auto bisect = [&](const uint, const float2 interval) {
            const float center = 0.5F * (interval.x + interval.y);
            return crosses(metal::fma(float4(center), delta, at), other) ? float2(interval.x, center) : float2(center, interval.y);
        };
        const float2 interval = fold(0U, uint(metal::numeric_limits<float>::digits), 1U, float2(0.0F, 1.0F), bisect, [&](const float2 bracket) { return bracket.y - bracket.x > tolerance; });
        return metal::fma(float4(0.5F * (interval.x + interval.y)), delta, at);
    };

    struct Crossing {
        float4 point;
        Voronoi_site other;
        float squared;
    };

    const auto visit = [&](const Crossing held, const float4 offset) {
        const int4 address = lattice_neighbor(lattice.point.cell, offset);
        const auto sampled = [&] {
            const float4 site = cell_site(lattice.point.cell, offset, lattice.rank, lattice.randomness, lattice.field);
            const Voronoi_site other{0.0F, site, address};
            const float4 width = ranked(float4(metal::sqrt(held.squared)), lattice.rank);
            const auto locate = [&] {
                const float4 near = metal::clamp(site, at - width, at + width);
                const auto concave = [&] {
                    const auto preference = [&](const float4 p) {
                        const float4 from = metal::abs(p - closest.site);
                        const float4 to = metal::abs(p - site);
                        const float4 high = metal::precise::log(metal::max(from, to));
                        const float4 relative = exponent * (metal::precise::log(metal::min(from, to)) - high);
                        const float4 magnitude = metal::precise::exp(exponent * high) * cell_exponential_loss(relative, metal::precise::exp(relative));
                        return metal::select(metal::copysign(magnitude, from - to), float4(0.0F), from == to);
                    };
                    const float4 low = at - width;
                    const float4 high = at + width;
                    const float4 a = preference(low);
                    const float4 b = preference(high);
                    const float4 side = metal::select(low, high, b > a);
                    return metal::select(side, near, preference(near) > metal::max(a, b));
                };
                const float4 corner = exponent < 1.0F ? concave() : at + width * metal::sign(site - closest.site);
                const auto approached = [&](const Crossing best, const float4 end) {
                    const float4 point = boundary(end, other);
                    const float squared = metal::distance_squared(at, point);
                    return squared < best.squared ? Crossing{point, other, squared} : best;
                };
                const Crossing first = crosses(near, other) ? approached(held, near) : held;
                return metal::any(corner != near) && crosses(corner, other) ? approached(first, corner) : first;
            };
            return measure(metal::max(metal::abs(site - at) - width, 0.0F)) <= upper ? locate() : held;
        };
        const float4 gap = metal::abs(lattice.gap(at, offset));
        return metal::any(address != closest.cell) && measure(metal::max(gap - margin, 0.0F)) <= upper ? sampled() : held;
    };
    const Crossing start{at, closest, window * window};
    const Crossing first = lattice.within<false, false>(at, bound, float4(0.0F), start, visit);
    const auto plane = [&] {
        const auto normal_at = [&](const float4 point) {
            const auto read = [&](const float4 p) {
                const float2 order = scores(p, first.other.site);
                return order.x == order.y ? 0.0F : metal::clamp(order.x - order.y, -FLT_MAX, FLT_MAX);
            };
            const float4 normal = fold(0U, uint(lattice.rank), 1U, float4(0.0F), [&](const uint axis, const float4 held) {
                const bool4 component = uint4(0U, 1U, 2U, 3U) == axis;
                const float4 offset = metal::select(float4(0.0F), float4(step), component);
                return metal::select(held, float4(0.5F * read(point + offset) - 0.5F * read(point - offset)), component);
            });
            const float4 unit = safe_normalize(normal);
            return metal::any(unit != 0.0F) ? unit : safe_normalize(first.other.site - closest.site);
        };
        const float4 normal = normal_at(first.point);
        const float4 end = metal::fma(float4(metal::sqrt(first.squared)), normal, at);
        const auto projected = [&] {
            const float4 point = boundary(end, first.other);
            return Voronoi_plane{metal::distance(at, point), normal_at(point)};
        };
        return crosses(end, first.other) ? projected() : Voronoi_plane{metal::sqrt(first.squared), normal};
    };
    return metal::any(first.other.cell != closest.cell) ? plane() : Voronoi_plane{INFINITY, float4(0.0F)};
}

static inline auto voronoi_radius(const Cell_lattice lattice, const Voronoi_site closest) -> float {
    const auto packed = [&] {
        const float4 center = float4(as_type<int4>(as_type<uint4>(closest.cell) - as_type<uint4>(lattice.point.cell)));
        const auto measure = [&](const float gap, const float4 offset) {
            const auto squared = [&] { return metal::distance_squared(closest.site, cell_site(lattice.point.cell, offset, lattice.rank, lattice.randomness, lattice.field)); };
            return metal::any(offset != center) ? metal::min(gap, squared()) : gap;
        };
        const float local = lattice_fold<3>(INFINITY, lattice.rank, [&](const float gap, const float4 offset) { return measure(gap, center + offset); });
        return 0.5F * metal::sqrt(lattice.within<true, true>(closest.site, metal::sqrt(local), center, local, measure));
    };
    return lattice.randomness > 0.0F ? packed() : 0.5F;
}

static inline auto voronoi_section(const Cell_lattice lattice, const Voronoi_site closest, const float4 origin, const float4 axis) -> Voronoi_section {
#pragma METAL fp math_mode(safe)
    const float reach = (1.0F + lattice.randomness) * metal::sqrt(float(lattice.rank));
    const float4 from = lattice.point.local - (closest.site + origin);
    const auto clipped = [&](const Voronoi_section held, const float4 offset) {
        const float4 neighbor = cell_site(lattice.point.cell, offset, lattice.rank, lattice.randomness, lattice.field);
        const Voronoi_plane plane = voronoi_bisector(lattice.point.local, closest.site, neighbor);
        const float slope = metal::dot(plane.normal, axis);
        const float margin = plane.distance + metal::dot(plane.normal, from);
        const float2 interval = slope < 0.0F    ? float2(metal::max(held.interval.x, margin / slope), held.interval.y)
                                : slope > 0.0F  ? float2(held.interval.x, metal::min(held.interval.y, margin / slope))
                                : margin < 0.0F ? float2(INFINITY, -INFINITY)
                                                : held.interval;
        return Voronoi_section{plane.distance < held.edge.distance ? plane : held.edge, interval};
    };
    const Voronoi_section start{{INFINITY, float4(0.0F)}, float2(-INFINITY, INFINITY)};
    return lattice.within<false, true>(closest.site, reach, float4(0.0F), start, clipped);
}

#endif
