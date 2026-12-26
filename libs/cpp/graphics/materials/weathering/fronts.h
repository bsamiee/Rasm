#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_front_generations = 8 };

#ifdef __METAL_VERSION__
constexpr constant float growth_hurst = 0.5F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_preference {
    packed_float3 facing PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Direction a face must look to grow fast, out of the wall in the third axis, its length the logarithm of the rate gained")
        USUAL(-3.0F, 3.0F);
    float edge PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of raised edges, as the logarithm of the rate, negative where growth avoids them");
    float seam PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of the border of a unit");
    float pit PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of hollows");
    float shade PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of places that see no sky, negative for growth that needs light");
    float moisture PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of soaked and flooded places");
    float runoff PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Pull of places water runs over, negative for what rain washes off");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from which an edge, a border or a hollow is felt, and depth of water that counts as flooded") USUAL(0.0005F, 0.05F);
    float clustering PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of the logarithm of the rate between rich and poor places");
    float cluster PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between rich places") USUAL(0.02F, 2.0F);
} material_preference;

typedef struct material_sites {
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
} material_sites;

typedef struct material_fronts {
    material_preference preference MEANING("Where growth starts first and runs fastest");
    material_sites sites MEANING("Where it starts and how it spreads from there");
    simd_float2 drift PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Distance gravity or wind carries a front in one unit of dose. Beyond the speed, fronts trail as wedges");
    float grain PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Longest wavelength of the outline, 0 for the spacing");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance the ground bends paths and borders aside over one grain") USUAL(0.0F, 0.02F);
    uint32_t seed MEANING("Draw of the sites");
    float scoring PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Longest starting cut over the site spacing along the drift, 0 for point sources");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_state held, const Dual<2> dose, const float edge_delay = 0.0F) const -> struct Front;
    auto within(const material_sites others, const uint index) const -> material_fronts;
    auto drawn(const Surface_state held) const -> struct Front_ground;
#endif
} material_fronts;

static_assert(sizeof(material_preference) == 48U && sizeof(material_sites) == 24U && sizeof(material_fronts) == 96U && alignof(material_fronts) == 8U);

#ifdef __METAL_VERSION__

#include "../../shading/gradient_noise.h"
#include "../structure/fractures.h"

struct Front {
    Dual<2> age;
    Dual<2> depth = -1.0F / FLT_EPSILON;
    Dual<2> seam;
    Dual<2> radius;
    Dual<2> covered;
    float2 offset;
    float4 draws;
    uint parent;
    float size;
    float since;

    auto beyond(const float reach) const -> Dual<2> { return reach > 0.0F ? exp(min(depth, 0.0F) * (1.0F / reach)) : Dual<2>(); }
};

struct Unit_fields {
    Wander field;
    Surface_location at;
    float scale;

    auto operator[](const int lane) const -> Dual<2> { return Dual<2>(field.shift[lane], at.differential(float3(field.rate[0][lane], field.rate[1][lane], field.rate[2][lane]))) * scale; }
};

struct Colony {
    float2 origin;
    float wait;
    float pace;
    float2 cut;
    float outlet;
};

struct Front_ground {
    material_sites sites;
    uint seed;
    float2 axis;
    float2 cell;
    float carry;
    Dual<2> along;
    Dual<2> across;
    Dual<2> rate;
    Unit_fields bends;
    float grain;
    float scoring;

    auto colony(const int3 site) const -> Colony {
        const float4 draws = unit_draws(int4(site, 0), seed);
        const float3 scar = scoring > 0.0F ? unit_draws(int4(site, 1), seed).xyz : float3(0.0F);
        return {
            (float2(site.xy) + draws.xy) * metal::ldexp(cell, int2(-site.z)),
            -sites.delay * metal::log(draws.z),
            sites.speed * metal::ldexp(metal::exp2(sites.speed_spread * (2.0F * draws.w - 1.0F)), -site.z),
            scar.xy * metal::ldexp(scoring * cell.x, -site.z - 1),
            scar.z
        };
    }

    auto strayed(const int size) const -> Dual<2> {
        const auto smoothed = [&] {
            return Unit_fields{wander(bends.at.point, grain, growth_hurst, 1.0F, metal::max(bends.at.footprint(), metal::ldexp(grain, -size)), branch(seed, 2U)), bends.at, bends.scale}[2];
        };
        return (size > 0 ? bends[2] - smoothed() : bends[2]) * (sites.raggedness * sites.spacing * metal::exp2(-growth_hurst * float(size)));
    }

    auto place(const int size) const -> float2 { return metal::ldexp(float2(along.value, across.value) / cell, int2(size)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NORMALIZED_NOISE]

template <uint Octaves = wander_octaves>
static inline auto unit_fields(const Surface_location at, const float reach, const float hurst, const uint seed) -> Unit_fields {
    constexpr metal::float3x3 oblique(float3(2.0F, -2.0F, 1.0F) / 3.0F, float3(1.0F, 2.0F, 2.0F) / 3.0F, float3(-2.0F, -1.0F, 2.0F) / 3.0F);
    const Surface_location turned = oblique * at;
    const Wander field = wander<Octaves>(turned.point, reach, hurst, 1.0F, at.footprint(), seed);
    return {field, turned, 1.0F / field.deviation};
}

// --- [GROWTH_RATE]

static inline auto growth_rate(const material_preference preference, const Surface_state held, const uint seed) -> Dual<2> {
    constexpr float strongest = 0.25F * float(FLT_MAX_EXP) * M_LN2_F;
    const auto around = held.surroundings;
    const float closeness = safe_div(1.0F, preference.reach);
    const auto [slope, convexity] = held.shape(preference.reach);
    const float2 bend = metal::saturate(float2(convexity.x, -convexity.y) * preference.reach);
    const float near = preference.seam * metal::exp(safe_div(metal::min(held.edge.value, 0.0F), preference.reach, -INFINITY));
    const float fixed = metal::dot(metal::normalize(float3(-slope, 1.0F)), float3(preference.facing)) + metal::dot(bend, float2(preference.edge, preference.pit))
                        + preference.shade * (1.0F - around.sky.w) + preference.runoff * (1.0F - metal::exp(-metal::length(around.runoff) * closeness));
    const Dual<2> soaked = max(1.0F - exp(around.water * -closeness), held.moisture);
    const Dual<2> pull = min(held.edge, 0.0F).mapped(near, near * closeness) + soaked * preference.moisture + fixed;
    const Dual<2> placed = preference.clustering * preference.cluster > 0.0F ? pull + unit_fields(held.site, preference.cluster, growth_hurst, seed)[0] * preference.clustering : pull;
    return exp(max(min(placed, strongest), -strongest));
}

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

inline auto material_fronts::within(const material_sites others, const uint index) const -> material_fronts { return {.sites = others, .grain = grain, .wander = wander, .seed = branch(seed, index)}; }

inline auto material_fronts::drawn(const Surface_state held) const -> Front_ground {
    const float carried = metal::length(drift);
    const float carry = safe_div(carried, sites.speed);
    const float stretch = metal::sqrt(1.0F + carry);
    const float2 axis = safe_div(drift, float2(carried), float2(1.0F, 0.0F));
    const float2 side(-axis.y, axis.x);
    const metal::float3x3 turned(float3(axis.x / stretch, side.x * stretch, 0.0F), float3(axis.y / stretch, side.y * stretch, 0.0F), float3(0.0F));
    const Surface_location at = turned * held.site;
    const float longest = grain > 0.0F ? grain : sites.spacing;
    const Unit_fields ground = sites.raggedness + wander > 0.0F ? unit_fields(at, longest, growth_hurst, branch(seed, 2U)) : Unit_fields{};
    return {
        sites,
        seed,
        axis,
        sites.spacing * float2(stretch, 1.0F / stretch),
        carry,
        plane_axis(held.site, axis) + ground[0] * wander,
        plane_axis(held.site, side) + ground[1] * wander,
        growth_rate(preference, held, branch(seed, 1U)),
        ground,
        longest,
        scoring
    };
}

inline auto material_fronts::operator()(const Surface_state held, const Dual<2> dose, const float edge_delay) const -> Front {
    struct Nearest_arrivals {
        float2 arrival;
        int3 winner;
        int3 second;
    };

    struct Front_arrival {
        Dual<2> arrival;
        Dual<2> along;
        Dual<2> across;
        Dual<2> path;
        float pace;
        float wait;
    };

    const bool bordered = edge_delay > 0.0F && sites.speed > 0.0F && held.edge.value > -FLT_MAX;
    const Dual<2> radius = max(-held.edge, 0.0F);
    const Dual<2> opened = bordered ? radius * (1.0F / sites.speed) + edge_delay : Dual<2>(INFINITY);
    const auto edge_only = [&]() -> Front {
        const Dual<2> rate = growth_rate(preference, held, branch(seed, 1U));
        const Dual<2> passed = (dose * rate).without_unresolved_variance() - opened;
        return {.age = passed / rate, .depth = passed * sites.speed, .radius = radius, .covered = coverage(-passed), .parent = held.element, .since = dose.value - edge_delay / rate.value};
    };
    const auto spread = [&]() -> Front {
        constexpr float growth_exponent = 1.0F / 3.0F;
        const Steps<material_front_generations> sizes(metal::max(sites.generations, 1U));
        const Front_ground ground = drawn(held);
        const Dual<2> exposure = (dose * ground.rate).without_unresolved_variance();
        const float2 cell = ground.cell;
        const float pixel = metal::max(metal::length(ground.along.slope) / cell.x, metal::length(ground.across.slope) / cell.y);
        const auto resolved = [&](const int generation) { return noise_visibility(metal::ldexp(pixel, generation)); };

        const auto runner = [&](const int3 site, const Dual<2> outline) -> Front_arrival {
            const float2 support = site.z == 0 ? float2(1.0F, 1.5F) : float2(0.5F, 1.0F);
            const float2 size = metal::ldexp(cell, int2(-site.z));
            const Colony colony = ground.colony(site);
            const Dual<2> along = ground.along - colony.origin.x;
            const Dual<2> x = along - min(max(along, -colony.cut.x), colony.cut.y);
            const Dual<2> y = ground.across - colony.origin.y;
            const Dual<2> away = max(length(along * (1.0F / size.x), y * (1.0F / size.y)), FLT_EPSILON);
            const Dual<2> closed = 1.0F - coverage(away - 0.5F * (support.x + support.y), support.y - support.x) * resolved(site.z);
            const float widened = metal::powr(away.value, growth_exponent);
            const Dual<2> strayed = outline * away.mapped(widened, growth_exponent * widened / away.value);
            const Dual<2> path = max(drift_adjusted_distance(x, y, ground.carry), FLT_EPSILON * sites.spacing);
            const Dual<2> bent = strayed.value > 0.0F ? path + strayed : path * path / (path - strayed);
            const Dual<2> arrival = bent * (1.0F / colony.pace) + colony.wait;
            return {arrival + closed * (arrival + exposure), x, y, bent, colony.pace, colony.wait};
        };
        const Nearest_arrivals race = fold(sizes, Nearest_arrivals{float2(INFINITY), int3(0), int3(0)}, [&](const uint generation, const Nearest_arrivals before) {
            const int size = int(generation);
            const int span = size == 0 ? 4 : 3;
            const Dual<2> outline = ground.strayed(size);
            const int2 base = int2(metal::floor(ground.place(size) - 0.5F * float(size == 0))) - 1;
            return fold(Steps<16U>(uint(span * span)), before, [&](const uint index, const Nearest_arrivals best) {
                const int3 site(base + int2(int(index) % span, int(index) / span), size);
                const float arrival = runner(site, outline).arrival.value;
                return arrival < best.arrival.x   ? Nearest_arrivals{float2(arrival, best.arrival.x), site, best.winner}
                       : arrival < best.arrival.y ? Nearest_arrivals{float2(best.arrival.x, arrival), best.winner, site}
                                                  : best;
            });
        });
        const Front_arrival point = runner(race.winner, ground.strayed(race.winner.z));
        const bool from_edge = opened.value < point.arrival.value;
        const Front_arrival first = from_edge ? Front_arrival{opened, {}, {}, radius, sites.speed, edge_delay} : point;
        const Dual<2> second = from_edge ? point.arrival : min(opened, runner(race.second, ground.strayed(race.second.z)).arrival);

        const float lost = fold(sizes, 0.0F, [&](const uint generation, const float sum) { return sum + 1.0F - resolved(int(generation)); });
        const auto averaged = [&]() -> Front {
            constexpr metal::array<float2, 4> gauss_legendre{{{0.0694318442F, 0.1739274226F}, {0.3300094782F, 0.3260725774F}, {0.6699905218F, 0.3260725774F}, {0.9305681558F, 0.1739274226F}}};
            constexpr float series_reach = 0.5F;
            const float span = exposure.value;
            const float wedge = metal::max(ground.carry, 1.0F);
            const float swept = M_PI_F - metal::acos(1.0F / wedge) + metal::sqrt((wedge - 1.0F) * (wedge + 1.0F));
            const float wait = metal::max(sites.delay, FLT_EPSILON * span);
            const float reach = sites.speed * wait / sites.spacing;
            const float crowding = lost * swept * sites.speed_moment(2.0F) * reach * reach;
            const float scored = lost * scoring * (cell.x / sites.spacing) * sites.speed_moment(1.0F) * reach;
            const auto filled = [&](const float time) {
                const float waits = time / wait;
                const float series = waits * waits * waits * (1.0F / 3.0F - waits * (1.0F / 12.0F - waits * (1.0F / 60.0F - waits / 360.0F)));
                const float started = shading::removed_share(waits);
                const float area = metal::select(waits * (waits - 2.0F) + 2.0F * started, series, waits < series_reach);
                return shading::removed_share(crowding * area + scored * (waits - started));
            };
            const auto moments = [&](const auto... node) {
                return (... + (span * gauss_legendre[node].y * filled(span * (1.0F - gauss_legendre[node].x)) * float2(1.0F, 2.0F * span * gauss_legendre[node].x)));
            };
            const float share = filled(span);
            const float2 moment = safe_div(moments(0U, 1U, 2U, 3U), float2(share));
            const Dual<2> age(moment.x, 0.0F, metal::float2x2(0.0F), metal::max(moment.y - moment.x * moment.x, 0.0F));
            return {.age = age, .depth = age.value * sites.speed, .covered = share};
        };
        const Front mean = metal::min(lost, exposure.value) > FLT_EPSILON ? averaged() : Front{};
        const Dual<2> passed = exposure - first.arrival;
        const Dual<2> reached = coverage(-passed);
        const Dual<2> covered = 1.0F - (1.0F - reached) * (1.0F - mean.covered);
        const float spotted = covered.value - reached.value;
        const float unresolved = safe_div(spotted, covered.value);
        const float seen = 1.0F - unresolved;
        const uint4 words = hashed(int4(race.winner, 1), seed);
        return {
            (passed * seen + mean.age * unresolved) / ground.rate,
            passed * (first.pace * (1.0F - spotted)) + mean.depth * spotted,
            (second - first.arrival) * (0.5F * first.pace * seen) + 0.5F * sites.spacing * unresolved,
            first.path * seen,
            covered,
            rotation(ground.axis) * float2(first.along.value, first.across.value),
            metal::mix(float4(0.5F), unit_draws(words), seen),
            words.x,
            metal::ldexp(sites.spacing, -race.winner.z),
            metal::mix(mean.age.value, exposure.value - first.wait, seen) / ground.rate.value
        };
    };
    return metal::min(sites.spacing, sites.speed) > 0.0F ? spread() : bordered ? edge_only() : Front{};
}

#endif
