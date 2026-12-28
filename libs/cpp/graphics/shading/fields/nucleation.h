#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "coverage.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "noise.h"
#include "repeats.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { nucleation_generations = 8 };

#ifdef __METAL_VERSION__
constexpr constant float nucleation_never = 0x1p60F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct nucleation_sites {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between the starting sites of the largest colonies, one standing in each square of it, 0 for none");
    float delay PARAMETER(parameter_unit_one, 0.0F, 1000000.0F, "Mean wait of a site before it starts, in the unit of the dose");
    float speed PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance a front covers in one unit of dose, 0 for none");
    float speed_spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Octaves from the median speed to the fastest and slowest site") USUAL(0.0F, 2.0F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of a front from a smooth outline one spacing from its site, over the spacing") USUAL(0.0F, 1.0F);
    uint32_t generations PARAMETER(parameter_unit_one, 0U, 8U, "Sizes of colony, each half as wide and 4 times as many as the one before, 1 at 0");
#ifdef __METAL_VERSION__
    auto speed_moment(const float power) const -> float {
        const float span = power * M_LN2_F * speed_spread;
        return safe_div(metal::sinh(span), span, 1.0F);
    }
#endif
} nucleation_sites;

static_assert(sizeof(nucleation_sites) == 24U && alignof(nucleation_sites) == 4U);

#ifdef __METAL_VERSION__

struct Front {
    struct Draws {
        Dual<2> x;
        Dual<2> y;
        float z;
        float w;
    };

    Dual<2> age;
    Dual<2> depth = -1.0F / FLT_EPSILON;
    Dual<2> seam;
    Dual<2> radius;
    Dual<2> covered;
    Dual_vector<2, 2> offset;
    Draws draws;
    uint parent;
    float size;
    float since;

    auto beyond(const float reach) const -> Dual<2> { return reach > 0.0F ? exp(min(depth, 0.0F) * (1.0F / reach)) : Dual<2>(); }
};

struct Front_entry {
    Dual<2> arrival;
    Dual<2> path;
    float wait;
    uint name;
    bool open = false;
};

struct Front_outline {
    Dual<2> away;
    Dual<2> offset;

    Front_outline(const Dual<2> cells, const Dual<2> deviation)
        : away(cells), offset(deviation * powr(cells, 1.0F / 3.0F)) {}

    auto distance(const Dual<2> path) const -> Dual<2> { return offset.value >= 0.0F ? path + offset : path * path / (path - offset); }

    auto radius(const Dual<2> travel) const -> Dual<2> { return offset.value >= 0.0F ? max(travel - offset, 0.0F) : 0.5F * (travel + sqrt(travel * (travel - 4.0F * offset))); }
};

struct Colony {
    float2 origin;
    float wait;
    float pace;
    float2 cut;
    float outlet;
};

struct Nucleation {
    nucleation_sites sites;
    uint seed;
    float scoring;
    float carry;
    float2 axis;
    float2 cell;
    Repeating_lattice lattice;
    Dual<2> along;
    Dual<2> across;

    static auto laid(const nucleation_sites sites, const uint seed, const float2 drift, const float scoring, const float2 period) -> Nucleation;

    auto counted() const -> metal::float2x2 { return lattice.inverse * rotation(axis); }

    auto place(const int size) const -> float2 { return metal::ldexp(counted() * float2(along.value, across.value), int2(size)); }

    auto away(const Dual<2> x, const Dual<2> y, const int size) const -> Dual<2> { return max(length(counted() * Dual_vector<2, 2>{{{x, y}}}) * metal::ldexp(1.0F, size), FLT_EPSILON); }

    auto footprint() const -> Dual<2> {
        const auto cells = counted() * Dual_vector<2, 2>{{{along.without_unresolved_variance(), across.without_unresolved_variance()}}};
        return max(length(gradient(cells[0])), length(gradient(cells[1])));
    }

    auto named(const int3 site) const -> int3 { return int3(lattice.wrapped(site.xy, site.z), site.z); }

    auto rank(const int3 site) const -> float { return unit_draws(int4(named(site), 2), seed).w; }

    auto standing(const Colony colony) const -> float2 { return rotation(axis) * colony.origin; }

    auto colony(const int3 site) const -> Colony {
        const int3 name = named(site);
        const float4 draws = unit_draws(int4(name, 0), seed);
        const float3 scar = scoring > 0.0F ? unit_draws(int4(name, 1), seed).xyz : float3(0.0F);
        return {
            (lattice.cell * metal::ldexp(float2(site.xy) + draws.xy, int2(-site.z))) * rotation(axis),
            -sites.delay * metal::log(draws.z),
            sites.speed * metal::ldexp(metal::exp2(sites.speed_spread * (2.0F * draws.w - 1.0F)), -site.z),
            scar.xy * metal::ldexp(scoring * cell.x, -site.z - 1),
            scar.z
        };
    }

    template <typename Colonies, typename Strays>
    auto front(const Dual<2> dose, const Dual<2> rate, const Colonies colonies, const Strays strays, const float kept = 1.0F, const Front_entry entry = {}) const -> Front;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TRANSPORT]

static inline auto drift_adjusted_distance(const Dual<2> along, const Dual<2> across, const float carry) -> Dual<2> {
    const bool carried = carry >= 1.0F;
    const float widening = carried ? metal::rsqrt(metal::max((carry - 1.0F) * (carry + 1.0F), FLT_MIN)) : 0.0F;
    const Dual<2> ahead = carried ? max(along, 0.0F) : along;
    const Dual<2> inside = carried ? min(max(across, -ahead * widening), ahead * widening) : across;
    const Dual<2> bent = inside * carry;
    const Dual<2> squared = ahead * ahead + inside * inside;
    const Dual<2> root = sqrt(max(squared - bent * bent, 0.0F));
    const Dual<2> swept = ahead * carry + root;
    const Dual<2> reached = ahead.value < 0.0F ? (root - ahead * carry) * (1.0F / ((1.0F - carry) * (1.0F + carry))) : swept.value > 0.0F ? squared / swept : Dual<2>();
    return carried ? reached + length(along - ahead, across - inside) : reached;
}

// --- [PROPAGATION]

inline auto Nucleation::laid(const nucleation_sites sites, const uint seed, const float2 drift, const float scoring, const float2 period) -> Nucleation {
    const float carried = metal::length(drift);
    const float carry = safe_div(carried, sites.speed);
    const float stretch = metal::sqrt(1.0F + carry);
    const float2 axis = safe_div(drift, float2(carried), float2(1.0F, 0.0F));
    const float2 cell = sites.spacing * float2(stretch, 1.0F / stretch);
    const metal::float2x2 turned = rotation(axis);
    return {sites, seed, scoring, carry, axis, cell, repeating(metal::float2x2(turned[0] * cell.x, turned[1] * cell.y), period), {}, {}};
}

template <typename Colonies, typename Strays>
inline auto Nucleation::front(const Dual<2> dose, const Dual<2> rate, const Colonies colonies, const Strays strays, const float kept, const Front_entry entry) const -> Front {
    struct Nearest_arrivals {
        float2 arrival;
        int3 winner;
        int3 second;
        float depth;
        int3 deepest;
    };

    struct Front_arrival {
        Dual<2> arrival;
        Dual<2> along;
        Dual<2> across;
        Dual<2> path;
        float pace;
        float wait;

        auto depth(const Dual<2> exposure) const -> Dual<2> { return (exposure - arrival) * pace; }
    };

    struct Mean_front {
        Dual<2> age;
        Dual<2> share;
    };

    const Dual<2> exposure = (dose * rate).without_unresolved_variance();
    const auto entered = [&]() -> Front {
        const Dual<2> passed = exposure - entry.arrival;
        const Dual<2> depth = passed * sites.speed;
        return {.age = passed / rate, .depth = depth, .seam = depth, .radius = entry.path, .covered = shape_coverage(-passed), .parent = entry.name, .since = dose.value - entry.wait / rate.value};
    };
    const auto spread = [&]() -> Front {
        const Steps<nucleation_generations> sizes(metal::max(sites.generations, 1U));
        const Dual<2> pixel = footprint();
        const auto resolved = [&](const int generation) { return frequency_clamp(pixel * metal::ldexp(1.0F, generation)); };

        const auto runner = [&](const int3 site, const Dual<2> outline) -> Front_arrival {
            const float2 support = site.z == 0 ? float2(1.0F, 1.5F) : float2(0.5F, 1.0F);
            const Colony colony = colonies(site);
            const Dual<2> beside = along - colony.origin.x;
            const Dual<2> x = beside - min(max(beside, -colony.cut.x), colony.cut.y);
            const Dual<2> y = across - colony.origin.y;
            const Front_outline rim(away(beside, y, site.z), outline);
            const Dual<2> closed = 1.0F - shape_coverage(rim.away - 0.5F * (support.x + support.y), support.y - support.x) * resolved(site.z);
            const Dual<2> path = max(drift_adjusted_distance(x, y, carry), FLT_EPSILON * sites.spacing);
            const Dual<2> bent = rim.distance(path);
            const Dual<2> arrival = bent * (1.0F / colony.pace) + colony.wait;
            return {arrival + closed * (arrival + exposure), x, y, bent, colony.pace, colony.wait};
        };
        const Nearest_arrivals race = fold(sizes, Nearest_arrivals{float2(INFINITY), int3(0), int3(0), -INFINITY, int3(0)}, [&](const uint generation, const Nearest_arrivals before) {
            const int size = int(generation);
            const int span = size == 0 ? 4 : 3;
            const Dual<2> outline = strays(size);
            const int2 base = int2(metal::floor(place(size) - 0.5F * float(size == 0))) - 1;
            return fold(Steps<16U>(uint(span * span)), before, [&](const uint index, const Nearest_arrivals best) {
                const int3 site(base + int2(int(index) % span, int(index) / span), size);
                const Front_arrival found = runner(site, outline);
                const float arrival = found.arrival.value;
                const float depth = found.depth(exposure).value;
                const auto ranked = arrival < best.arrival.x
                                        ? with<&Nearest_arrivals::arrival, &Nearest_arrivals::winner, &Nearest_arrivals::second>(best, float2(arrival, best.arrival.x), site, best.winner)
                                    : arrival < best.arrival.y ? with<&Nearest_arrivals::arrival, &Nearest_arrivals::second>(best, float2(best.arrival.x, arrival), site)
                                                               : best;
                return depth > best.depth ? with<&Nearest_arrivals::depth, &Nearest_arrivals::deepest>(ranked, depth, site) : ranked;
            });
        });
        const Front_arrival point = runner(race.winner, strays(race.winner.z));
        const bool from_entry = entry.open && entry.arrival.value < point.arrival.value;
        const Front_arrival first = from_entry ? Front_arrival{entry.arrival, {}, {}, entry.path, sites.speed, entry.wait} : point;
        const Front_arrival deepest = metal::all(race.deepest == race.winner) ? point : runner(race.deepest, strays(race.deepest.z));
        const Dual<2> interior = deepest.depth(exposure);
        const Dual<2> depth = entry.open ? max(interior, (exposure - entry.arrival) * sites.speed) : interior;
        const Dual<2> following = from_entry ? point.arrival : runner(race.second, strays(race.second.z)).arrival;
        const Dual<2> second = entry.open && !from_entry ? min(entry.arrival, following) : following;

        const Dual<2> lost = fold(sizes, Dual<2>(), [&](const uint generation, const Dual<2> sum) { return sum + (1.0F - resolved(int(generation))); });
        const auto averaged = [&]() -> Mean_front {
            constexpr metal::array<float2, 4> gauss_legendre{{{0.0694318442F, 0.1739274226F}, {0.3300094782F, 0.3260725774F}, {0.6699905218F, 0.3260725774F}, {0.9305681558F, 0.1739274226F}}};
            constexpr float series_reach = 0.5F;
            const float span = exposure.value;
            const float wedge = metal::max(carry, 1.0F);
            const float swept = M_PI_F - metal::acos(1.0F / wedge) + metal::sqrt((wedge - 1.0F) * (wedge + 1.0F));
            const float wait = metal::max(sites.delay, FLT_EPSILON * span);
            const float reach = sites.speed * wait / sites.spacing;
            const float crowding = kept * swept * sites.speed_moment(2.0F) * reach * reach;
            const float scored = kept * scoring * (cell.x / sites.spacing) * sites.speed_moment(1.0F) * reach;
            const auto filled = [&](const float fraction) {
                const float waits = fraction * span / wait;
                const float series = waits * waits * waits * (1.0F / 3.0F - waits * (1.0F / 12.0F - waits * (1.0F / 60.0F - waits / 360.0F)));
                const float started = -expm1(-waits);
                const float area = metal::select(waits * (waits - 2.0F) + 2.0F * started, series, waits < series_reach);
                const float initial_distance = waits * waits * (0.5F - waits * (1.0F / 6.0F - waits * (1.0F / 24.0F - waits / 120.0F)));
                const float distance = metal::select(waits - started, initial_distance, waits < series_reach);
                const float density = crowding * area + scored * distance;
                const float load = lost.value * density;
                const float open = metal::exp(-load);
                const float growing = wait > sites.delay ? (crowding * area + density) / span : (2.0F * crowding * distance + scored * started) * (fraction / wait);
                return float3(-expm1(-load, open), open * lost.value * growing, open * density);
            };
            const auto moment = [&](const float2 node) {
                const float3 share = filled(1.0F - node.x);
                return node.y * float4(share, 2.0F * node.x * share.x);
            };
            const auto moments = [&](const auto... node) { return (... + moment(gauss_legendre[node])); };
            const float3 share = filled(1.0F);
            const float4 mean = safe_div(moments(0U, 1U, 2U, 3U), float4(share.x));
            const float2 change = span * (mean.yz - mean.x * safe_div(share.yz, float2(share.x)));
            const auto adjusted = [&](const float level, const float2 rates) { return exposure.mapped(level, rates.x) + lost.mapped(0.0F, rates.y); };
            const float variance = span * span * metal::max(mean.w - mean.x * mean.x, 0.0F);
            return {with<&Dual<2>::variance>(adjusted(span * mean.x, change + float2(mean.x, 0.0F)), variance), adjusted(share.x, share.yz)};
        };
        const Mean_front mean = metal::min(lost.value, exposure.value) > FLT_EPSILON ? averaged() : Mean_front{};
        const Dual<2> passed = exposure - first.arrival;
        const Dual<2> reached = shape_coverage(-passed);
        const Dual<2> spotted = (1.0F - reached) * mean.share;
        const Dual<2> covered = reached + spotted;
        const Dual<2> minority = min(reached, spotted);
        const Dual<2> smaller = minority.value > 0.0F ? minority / covered : Dual<2>();
        const bool nearer = reached.value >= spotted.value;
        const Dual<2> seen = nearer ? 1.0F - smaller : smaller;
        const Dual<2> unresolved = nearer ? smaller : 1.0F - smaller;
        const uint4 words = hashed(int4(named(race.winner), 1), seed);
        const float4 draws = unit_draws(words) - 0.5F;
        return {
            (passed * seen + mean.age * unresolved) / rate,
            mix(depth, mean.age.without_unresolved_variance() * sites.speed, spotted),
            (second - first.arrival) * (0.5F * first.pace * seen) + 0.5F * sites.spacing * unresolved,
            first.path * seen,
            covered,
            rotation(axis) * Dual_vector<2, 2>{{{first.along, first.across}}},
            {0.5F + draws.x * seen, 0.5F + draws.y * seen, 0.5F + draws.z * seen.value, 0.5F + draws.w * seen.value},
            words.x,
            metal::ldexp(sites.spacing, -race.winner.z),
            metal::mix(mean.age.value, exposure.value - first.wait, seen.value) / rate.value
        };
    };
    return metal::min(sites.spacing, sites.speed) > 0.0F ? spread() : entry.open ? entered() : Front{};
}

#endif
