#pragma once

#include "../structure/fractures.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_front_generations = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_preference {
    packed_float3 facing PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Direction a face must look to grow fast, out of the wall in the third axis, its length the logarithm of the rate gained") USUAL(-3.0F, 3.0F);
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
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between the starting sites of the largest colonies, one standing in each square of it");
    float delay PARAMETER(parameter_unit_one, 0.0F, 1000000.0F, "Mean wait of a site before it starts, in the unit of the dose");
    float speed PARAMETER(parameter_unit_meter, 0.00000001F, 100.0F, "Distance a front covers in one unit of dose");
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of a front from a smooth outline one spacing from its site, over the spacing") USUAL(0.0F, 1.0F);
    uint32_t generations PARAMETER(parameter_unit_one, 0, material_front_generations, "Sizes of colony, each half as wide and 4 times as many as the one before");
} material_sites;

typedef struct material_fronts {
    material_preference preference MEANING("Where growth starts first and runs fastest");
    float spacing PARAMETER(parameter_unit_meter, 0.00001F, 100.0F, "Distance between the starting sites of the largest colonies, one standing in each square of it");
    float delay PARAMETER(parameter_unit_one, 0.0F, 1000000.0F, "Mean wait of a site before it starts, in the unit of the dose");
    float speed PARAMETER(parameter_unit_meter, 0.00000001F, 100.0F, "Distance a front covers in one unit of dose");
    float speed_spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Octaves from the median speed to the fastest and slowest site") USUAL(0.0F, 2.0F);
    simd_float2 drift PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Distance gravity or wind carries a front in one unit of dose. Beyond the speed, fronts trail as wedges");
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of a front from a smooth outline one spacing from its site, over the spacing") USUAL(0.0F, 1.0F);
    float grain PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Longest wavelength of the outline, 0 for the spacing");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance the ground bends paths and borders aside over one grain") USUAL(0.0F, 0.02F);
    uint32_t seed MEANING("Draw of the sites");
    uint32_t generations PARAMETER(parameter_unit_one, 0, material_front_generations, "Sizes of colony, each half as wide and 4 times as many as the one before, 1 at 0");
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto operator()(const Surface_state held, const Dual<2> dose) const -> struct Front;
    auto within(const material_sites sites, const uint index) const -> material_fronts;
#endif
} material_fronts;

static_assert(sizeof(material_preference) == 48U && sizeof(material_sites) == 20U && sizeof(material_fronts) == 96U && alignof(material_fronts) == 8U);

#ifdef __METAL_VERSION__

#include "../../shading/gradient_noise.h"

constexpr constant float growth_hurst = 0.5F;

struct Front {
    Dual<2> age;
    Dual<2> depth;
    Dual<2> seam;
    Dual<2> radius;
    Dual<2> covered;
    float2 offset;
    float4 draws;
    uint parent;
    float size;

    auto beyond(const float reach) const -> Dual<2> { return reach > 0.0F ? exp(min(depth, 0.0F) * (1.0F / reach)) : Dual<2>(); }
};

struct Unit_fields {
    Wander field;
    Surface_location at;
    float scale;

    auto operator[](const int lane) const -> Dual<2> {
        return Dual<2>(field.shift[lane], at.differential(float3(field.rate[0][lane], field.rate[1][lane], field.rate[2][lane]))) * scale;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto unit_fields(const Surface_location at, const float reach, const float hurst, const uint seed) -> Unit_fields {
    constexpr float squared_weights = 181.0F / 231.0F;
    constexpr float corner_variance = squared_weights * squared_weights * squared_weights / 3.0F;
    return {wander(at.point, reach, hurst, 1.0F, at.footprint(), seed), at, metal::sqrt((1.0F - metal::exp2(-2.0F * hurst)) / corner_variance)};
}

static inline auto growth_rate(const material_preference preference, const Surface_state held, const uint seed) -> Dual<2> {
    constexpr float strongest = 16.0F;
    const auto around = held.surroundings;
    const float closeness = safe_div(1.0F, preference.reach);
    const float2 slope = safe_div(held.height.slope, float2(metal::length(held.site.dx), metal::length(held.site.dy)));
    const float2 bend = metal::saturate(float2(around.convexity.x, -around.convexity.y) * preference.reach);
    const float near = preference.seam * metal::exp(safe_div(metal::min(held.edge.value, 0.0F), preference.reach, -INFINITY));
    const float fixed = metal::dot(metal::normalize(float3(-slope, 1.0F)), float3(preference.facing)) + metal::dot(bend, float2(preference.edge, preference.pit)) + preference.shade * (1.0F - around.sky.w)
        + preference.runoff * (1.0F - metal::exp(-metal::length(around.runoff) * closeness));
    const Dual<2> soaked = max(1.0F - exp(around.water * -closeness), held.moisture);
    const Dual<2> pull = min(held.edge, 0.0F).mapped(near, near * closeness) + soaked * preference.moisture + fixed;
    const Dual<2> placed = preference.clustering > 0.0F ? pull + unit_fields(held.site, preference.cluster, growth_hurst, seed)[0] * preference.clustering : pull;
    return exp(max(min(placed, strongest), -strongest));
}

static inline auto travelled(const Dual<2> along, const Dual<2> across, const float carry) -> Dual<2> {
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

static inline auto average_front(const float crowding, const float delay, const float speed, const float dose) -> Front {
    constexpr metal::array<float2, 4> rule{{{0.0694318442F, 0.1739274226F}, {0.3300094782F, 0.3260725774F}, {0.6699905218F, 0.3260725774F}, {0.9305681558F, 0.1739274226F}}};
    constexpr float early = 0.5F;
    const float wait = metal::max(delay, FLT_EPSILON * dose);
    const auto covered = [&](const float time) {
        const float waits = time / wait;
        const float squares = waits < early ? waits * waits * waits * (1.0F / 3.0F - waits * (1.0F / 12.0F - waits * (1.0F / 60.0F - waits / 360.0F))) : waits * (waits - 2.0F) + 2.0F * (1.0F - metal::exp(-waits));
        return 1.0F - metal::exp(-crowding * (wait * wait * squares));
    };
    const auto moments = [&](const auto... node) { return (... + (dose * rule[node].y * covered(dose * (1.0F - rule[node].x)) * float2(1.0F, 2.0F * dose * rule[node].x))); };
    const float share = covered(dose);
    const float2 mean = safe_div(moments(0U, 1U, 2U, 3U), float2(share));
    const Dual<2> age(mean.x, 0.0F, metal::float2x2(0.0F), metal::max(mean.y - mean.x * mean.x, 0.0F));
    return {.age = age, .depth = age * speed, .covered = share};
}

inline auto material_fronts::within(const material_sites sites, const uint index) const -> material_fronts {
    return {.spacing = sites.spacing, .delay = sites.delay, .speed = sites.speed, .speed_spread = speed_spread, .raggedness = sites.raggedness, .seed = branch(seed, index), .generations = sites.generations};
}

inline auto material_fronts::operator()(const Surface_state held, const Dual<2> dose) const -> Front {
    struct Race {
        float2 arrival;
        int3 winner;
        int3 second;
    };

    struct Runner {
        Dual<2> arrival;
        Dual<2> along;
        Dual<2> across;
        float pace;
    };

    constexpr float unreached = 0.001F;
    constexpr float quickest = 0.1F;
    constexpr float growth_exponent = 1.0F / 3.0F;
    const Steps<material_front_generations> sizes(metal::max(generations, 1U));
    const float carried = metal::length(drift);
    const float carry = safe_div(carried, speed);
    const float stretch = metal::sqrt(1.0F + carry);
    const float2 axis = safe_div(drift, float2(carried), float2(1.0F, 0.0F));
    const float2 side(-axis.y, axis.x);
    const float2 cell = spacing * float2(stretch, 1.0F / stretch);
    const metal::float3x3 turned(float3(axis.x / stretch, side.x * stretch, 0.0F), float3(axis.y / stretch, side.y * stretch, 0.0F), float3(0.0F));
    const Unit_fields ground = raggedness + wander > 0.0F ? unit_fields(turned * held.site, grain > 0.0F ? grain : spacing, growth_hurst, branch(seed, 2U)) : Unit_fields{};
    const Dual<2> along = plane_axis(held.site, axis) + ground[0] * wander;
    const Dual<2> across = plane_axis(held.site, side) + ground[1] * wander;
    const Dual<2> outline = ground[2] * raggedness;
    const Dual<2> exposure = dose * growth_rate(preference, held, branch(seed, 1U));
    const float pixel = metal::max(metal::length(along.slope) / cell.x, metal::length(across.slope) / cell.y);
    const auto resolved = [&](const int generation) { return noise_visibility(metal::ldexp(pixel, generation)); };

    const auto runner = [&](const int3 site) -> Runner {
        const float2 support = site.z == 0 ? float2(1.0F, 1.5F) : float2(0.5F, 1.0F);
        const float2 size = metal::ldexp(cell, int2(-site.z));
        const float4 draws = unit_draws(int4(site, 0), seed);
        const Dual<2> x = along - (float(site.x) + draws.x) * size.x;
        const Dual<2> y = across - (float(site.y) + draws.y) * size.y;
        const float pace = speed * metal::ldexp(metal::exp2(speed_spread * (2.0F * draws.w - 1.0F)), -site.z);
        const Dual<2> away = max(length(x * (1.0F / size.x), y * (1.0F / size.y)), FLT_EPSILON);
        const Dual<2> open = coverage(away - 0.5F * (support.x + support.y), support.y - support.x) * resolved(site.z);
        const float widened = metal::powr(away.value, growth_exponent);
        const Dual<2> strayed = outline * away.mapped(widened, growth_exponent * widened / away.value) * metal::ldexp(spacing, -site.z);
        const Dual<2> path = travelled(x, y, carry);
        return {(max(path + strayed, path * quickest) * (1.0F / pace) - delay * metal::log(draws.z)) / max(open, unreached), x, y, pace};
    };
    const Race race = fold(sizes, Race{float2(INFINITY), int3(0), int3(0)}, [&](const uint generation, const Race before) {
        const int size = int(generation);
        const int span = size == 0 ? 4 : 3;
        const int2 base = int2(metal::floor(metal::ldexp(float2(along.value, across.value) / cell, int2(size)) - 0.5F * float(size == 0))) - 1;
        return fold(Steps<16U>(uint(span * span)), before, [&](const uint index, const Race best) {
            const int3 site(base + int2(int(index) % span, int(index) / span), size);
            const float arrival = runner(site).arrival.value;
            return arrival < best.arrival.x ? Race{float2(arrival, best.arrival.x), site, best.winner} : arrival < best.arrival.y ? Race{float2(best.arrival.x, arrival), best.winner, site} : best;
        });
    });
    const Runner first = runner(race.winner);
    const Runner second = runner(race.second);

    const float lost = fold(sizes, 0.0F, [&](const uint generation, const float sum) { return sum + 1.0F - resolved(int(generation)); });
    const auto averaged = [&] {
        const float spread = 2.0F * M_LN2_F * speed_spread;
        const float wedge = metal::max(carry, 1.0F);
        const float swept = M_PI_F - metal::acos(1.0F / wedge) + metal::sqrt((wedge - 1.0F) * (wedge + 1.0F));
        const float rate = speed / spacing;
        return average_front(lost * swept * safe_div(metal::sinh(spread), spread, 1.0F) * rate * rate, delay, speed, exposure.value);
    };
    const Front mean = metal::min(lost, exposure.value) > FLT_EPSILON ? averaged() : Front{};
    const Dual<2> age = exposure - first.arrival;
    const Dual<2> reached = coverage(-age);
    const Dual<2> covered = 1.0F - (1.0F - reached) * (1.0F - mean.covered);
    const float unresolved = safe_div(covered.value - reached.value, covered.value);
    const float seen = 1.0F - unresolved;
    const uint4 words = hashed(int4(race.winner, 1), seed);
    return {age * seen + mean.age * unresolved,
        age * (first.pace * seen) + mean.depth * unresolved,
        (second.arrival - first.arrival) * (0.5F * first.pace * seen) + 0.5F * spacing * unresolved,
        length(first.along, first.across) * seen,
        covered,
        axis * first.along.value + side * first.across.value,
        metal::mix(float4(0.5F), unit_draws(words), seen),
        words.x,
        metal::ldexp(spacing, -race.winner.z)};
}

#endif
