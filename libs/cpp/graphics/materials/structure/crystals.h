#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "constituents.h"
#include "fractures.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/geometry.h"
#include "layering.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_crystal_phases = 8, material_crystal_siblings = 4 };

#ifdef __METAL_VERSION__
constexpr constant float standard_reach = 2.4494897F;
constexpr constant float growth_window = 1.5F;

template <int Rank>
constexpr constant float unit_ball = Rank == 3 ? 4.0F / 3.0F * M_PI_F : M_PI_F;

template <int Rank>
constexpr constant float3 active_crystal_axes = float3(1.0F, 1.0F, float(Rank == 3));
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_crystal_habit {
    float size PARAMETER(parameter_unit_meter, 0.000001F, 1.0F, "Median width of the ball or disc a crystal would fill") USUAL(0.0002F, 0.03F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of that width") USUAL(0.3F, 0.7F);
    float nucleation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the growth over which nuclei keep appearing, 0 starting all at once");
    float width PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Width of a crystal over its length, small for a needle");
    float thickness PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Thickness of a crystal over its length, small for a tablet");
    float faceting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flat faces at 1, rounded at 0");
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Wander of an outline over the width of the crystal") USUAL(0.0F, 0.6F);
    float arms PARAMETER(parameter_unit_one, 0.0F, 12.0F, "Arms that outrun the rest of the front, 0 for a compact crystal");
    float lag PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Slowness of the front across an arm over its slowness along it");
    float branching PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Distance between side branches of an arm over the radius, 0 for a plain arm") USUAL(0.03F, 0.2F);
    float alignment PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Crystals lying at random at 0, all along the fabric at 1");
    float mantle PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Mean share of the radius in the later-grown rim, up to twice that on a single crystal");
} material_crystal_habit;

typedef struct material_crystal_population {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share occupied by these crystals before enrichment");
    float affinity PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Change of the logarithm of its share per unit of enrichment");
} material_crystal_population;

typedef struct material_crystal_phase {
    material_crystal_habit habit;
    material_crystal_population population;
    uint32_t overgrowth PARAMETER(parameter_unit_one, 0, material_crystal_phases - 1, "Phase forming the mantle");
    uint32_t generation PARAMETER(
        parameter_unit_one, 0, material_crystal_phases - 1, "Order of growth, up to 4 phases of one generation competing for the same nuclei and earlier ones keeping their shape");
} material_crystal_phase;

typedef struct material_crystals {
    float inclination PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Angle from the depth of the block to the pole tabular crystals face");
    float azimuth PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of that pole across the face of the block");
    float domain PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of a patch whose crystals share their enrichment and their fabric, 0 for one patch") USUAL(0.01F, 0.1F);
    float clustering PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of the enrichment between patches");
    float swing PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn of the fabric from patch to patch");
    float merging PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth over which two crystals show through each other where they meet") USUAL(0.0F, 0.0003F);
    uint32_t confluent PARAMETER(parameter_unit_one, 0, 1, "Last generation growing until its crystals meet at 1, or stopping at its size at 0");
    uint32_t seed MEANING("Draw of the block");
} material_crystals;

typedef struct material_grain {
    float size PARAMETER(parameter_unit_meter, 0.000001F, 0.1F, "Median width of a crystal across the pole of the undeformed layers, crystals growing anew after the folds") USUAL(0.0001F, 0.003F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of that width, 0 for crystals of one size") USUAL(0.0F, 0.6F);
    float elongation PARAMETER(parameter_unit_one, 0.05F, 50.0F, "Length of a crystal along that pole over its width");
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Wander of a border over the width of the crystal, straight at 0 and sutured toward 1") USUAL(0.0F, 0.5F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of tone between crystals of one mineral");
    float polish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of roughness between crystals, each taking the abrasive by the way it lies");
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Spread of height between crystals");
#ifdef __METAL_VERSION__
    auto operator()(const struct Strata_point at, const uint field) const -> struct Grain_sample;
#endif
} material_grain;

typedef struct material_dendrite {
    float ridge PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance between the ridges side branches leave, and between the planes that step a tilted crystal") USUAL(0.0001F, 0.001F);
    float relief PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Slope of the ridges on a crystal lying flat") USUAL(0.0F, 0.1F);
    float terrace PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Slope of the steps on a crystal standing upright") USUAL(0.05F, 0.5F);
    float groove PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Depth of the valley where two crystals meet");
    float groove_width PARAMETER(parameter_unit_meter, 0.000001F, 0.01F, "Reach of that valley into a crystal");
    float wander PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Bend of a ridge over the distance between ridges");
} material_dendrite;

#ifdef __METAL_VERSION__

struct Crystal_setting {
    float3 pole;
    Dual<3> enrichment;
    float3 upright = 0.0F;
};

struct Lamella {
    int index;
    Dual<2> place;
    Dual<2> contact;
    float resolved;
};

struct Facet {
    Dual<2> plane;
    float seen;
};

struct Crystallite {
    metal::float3x3 frame;
    float3 local;
    float3 active;
    Dual<3> arrival;
    Dual<3> edge;
    float4 draw;
    float reach;
    float population;
    uint phase;
    uint key;

    auto along_axis(const float3 axis) const -> Dual<3> { return {metal::dot(local, axis), (frame * axis) * active}; }

    auto walls(const Lattice<1> cell, const float variation) const -> float4 {
        const uint4 row = cell.row<false>(int2(-1, 0), key);
        return float4(-1.0F, 0.0F, 1.0F, 2.0F) - cell.local.x + variation * (unit_draws(cell_word(row, 0)) - 0.5F);
    }

    auto lamella(const float3 axis, const float pitch, const float variation, const Dual<3> bend, const Surface_location at) const -> Lamella;

    auto facet(const float3 axis, const float limit, const Surface_location at) const -> Facet;
};

struct Grain_sample {
    float4 own;
    float4 other;
    Dual<2> beyond;
    float seen = 0.0F;
    Dual<2> edge = -FLT_MAX;
    float3 pole;
    Dual_vector<3, 3> travel;
    uint key;
    float step;
    metal::float2x2 steepness;

    template <typename Level>
    auto mean(const Level level) const -> Dual<2> {
        return (level(own) * (1.0F - beyond) + level(other) * beyond) * seen;
    }

    template <typename Level>
    auto relief(const float variance, const Level level) const -> Dual<2> {
        const float lost = (variance + step * step / 12.0F) * (1.0F - seen * seen);
        return mean([&](const float4 draw) { return level(draw) + step * (draw.z - 0.5F); }) + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), lost, steepness * lost);
    }

    auto relief() const -> Dual<2> {
        return relief(0.0F, [](const float4) { return 0.0F; });
    }
};

struct Dendrite_ridge {
    Dual<2> relief;
    float2 grain;
    float upright;
};

struct Crystal_generation {
    float share;
    float finest;
    float covering;
    float raggedness;
    Dual<3> richness;
    uint first;
    uint last;
    bool confluent;
};

struct Crystal_species {
    material_crystal_habit habit;
    float affinity;
    float cell;
    float radius;
    float extent;
    Dual<3> swell;
    float even;
    uint field;
};

struct Nucleation_site {
    uint4 words;
    float3 place;
    float3 offset;
    Dual<3> feed;
    float size;
    float birth;
};

struct Crystal_nucleus {
    metal::float3x3 frame;
    float4 draw;
    float radius;
    uint key;
};

struct Crystal_arrival {
    float time = FLT_MAX;
    float3 corner;
    uint phase;
};

struct Crystal_arrivals {
    Crystal_arrival first;
    Crystal_arrival second;

    auto insert_arrival(const Crystal_arrival rival) const -> Crystal_arrivals {
        return rival.time < first.time ? Crystal_arrivals{rival, first} : rival.time < second.time ? Crystal_arrivals{first, rival} : *this;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DISTRIBUTIONS]

static inline auto standard_draw(const float draw) -> float { return standard_reach * triangular_quantile(draw); }

static inline auto half_draws(const uint4 words) -> float4 { return metal::fma(float4(words), 0x1p-16F, 0x1p-17F); }

static inline auto exponential_mean(const float rate) -> float {
    const float half_reach = 0.5F * standard_reach * rate;
    const float root = safe_div(metal::sinh(half_reach), half_reach, 1.0F);
    return root * root;
}

static inline auto exponential_draw(const float rate, const float draw) -> float { return metal::exp(rate * standard_draw(draw)) / exponential_mean(rate); }

static inline auto sampled_mean(const Dual<3> mean, const float count, const float draw) -> Dual<3> {
    const auto held = max(mean, FLT_EPSILON);
    const auto deviation = sqrt(log(1.0F + (1.0F - mean) / (held * count)));
    const auto rate = min(deviation, -log(held) / standard_reach);
    const float half_reach = 0.5F * standard_reach * rate.value;
    const float excess = half_reach > 0x1p-6F ? standard_reach * (1.0F / metal::precise::tanh(half_reach) - 1.0F / half_reach) : rate.value;
    const float sample = exponential_draw(rate.value, draw);
    return min(mean * rate.mapped(sample, sample * (standard_draw(draw) - excess)), 1.0F);
}

// --- [HABIT]

static inline auto arm_half_angle(const material_crystal_habit habit) -> float {
    constexpr float2 fewest(2.0F, 3.0F);
    return M_PI_F / metal::max(habit.arms, habit.branching > 0.0F ? fewest.y : fewest.x);
}

static inline auto arm_valley(const material_crystal_habit habit) -> float2 {
    const float2 valley = bearing(arm_half_angle(habit));
    return float2(metal::max(valley.x + (habit.branching > 0.0F ? valley.y / valley.x : habit.lag) * valley.y, FLT_EPSILON), valley.y);
}

static inline auto arm_axes(const float arms, const float2 at) -> metal::float2x2 {
    const float turn = math_tau / arms;
    const float2 arm = bearing(turn * metal::rint(metal::precise::atan2(at.y, at.x) / turn));
    const float2 side(-arm.y, arm.x);
    return metal::float2x2(arm, metal::copysign(1.0F, metal::dot(at, side)) * side);
}

[[gnu::always_inline]] static inline auto growth_front(const material_crystal_habit habit, const Dual_vector<3, 3> local, const Dual<3> width) -> Dual<3> {
    const auto point = local * (1.0F / float3(1.0F, habit.width, habit.thickness));
    const auto starred = [&] {
        const auto axes = arm_axes(habit.arms, point.value().xy);
        const auto along = dot(point, float3(axes[0], 0.0F));
        const auto side = dot(point, float3(axes[1], 0.0F));
        const auto branched = [&] {
            const float2 fork = bearing(2.0F * arm_half_angle(habit));
            const auto level = (along - side * (fork.x / fork.y)) / habit.branching;
            const auto gap = abs(level - metal::rint(level.value));
            const auto seen = frequency_clamp(width / habit.branching);
            return along + side * ((1.0F - fork.x) / fork.y) + (habit.lag * fork.y * habit.branching) * mix(0.25F, gap, seen);
        };
        return length(habit.branching > 0.0F ? branched() : along + habit.lag * side, point[2]);
    };
    const auto x = abs(point[0]);
    const auto y = abs(point[1]);
    const auto z = abs(point[2]);
    const auto chamfer = max(max(x, y), max(z, 0.5F * (x + y + z)));
    return mix(habit.arms > 0.0F ? starred() : length(point), chamfer, habit.faceting);
}

// --- [NUCLEATION]

static inline auto fabric_pole(const float inclination, const float azimuth) -> float3 {
    const float2 dip = bearing(inclination);
    return float3(dip.y * bearing(azimuth), dip.x);
}

static inline auto fabric_setting(const material_crystals& crystals) -> Crystal_setting { return {fabric_pole(crystals.inclination, crystals.azimuth), 0.0F}; }

template <typename T>
static inline auto enriched(const float affinity, const T richness) -> T {
    using metal::exp;
    using metal::max;
    using metal::min;
    constexpr float steepest = 64.0F;
    return exp(min(max(affinity * richness, -steepest), steepest));
}

template <typename Phases>
static inline auto sample_generation(const material_crystals& crystals, const Phases phases, const uint first, const uint count, const float left, const Dual<3> richness) -> Crystal_generation {
    constexpr float densest = 0.9F;
    const uint generation = phases(first).generation;
    const Crystal_generation kin = fold(
        Steps<material_crystal_siblings>(count - first),
        Crystal_generation{.share = 0.0F, .finest = INFINITY, .covering = 0.0F, .raggedness = 0.0F, .richness = 0.0F, .first = first, .last = first, .confluent = false},
        [&](const uint, const Crystal_generation held) {
            const material_crystal_phase phase = phases(held.last);
            const float share = phase.population.share;
            return Crystal_generation{
                .share = held.share + share,
                .finest = share > 0.0F ? metal::min(held.finest, phase.habit.size) : held.finest,
                .covering = 0.0F,
                .raggedness = metal::max(held.raggedness, phase.habit.raggedness),
                .richness = held.richness + share * enriched(phase.population.affinity, richness),
                .first = held.first,
                .last = held.last + 1U,
                .confluent = false
            };
        },
        [&](const Crystal_generation held) { return phases(held.last).generation == generation; });
    const bool confluent = kin.last == count && crystals.confluent != 0U;
    return with<&Crystal_generation::covering, &Crystal_generation::richness, &Crystal_generation::confluent>(
        kin, confluent ? float(kin.share > 0.0F) : metal::min(kin.share / left, densest), confluent && kin.share > 0.0F ? kin.richness / kin.share : Dual<3>(1.0F), confluent);
}

static inline auto clustered(const material_crystals& crystals, const float standard) -> float { return float(crystals.domain > 0.0F) * crystals.clustering * standard; }

template <int Rank>
static inline auto species(const material_crystals& crystals, const Crystal_generation generation, const material_crystal_phase phase, const uint index, const Dual<3> richness) -> Crystal_species {
    constexpr float power = 1.0F / float(Rank);
    constexpr float order = float(Rank) + 1.0F;
    constexpr float chamfered = Rank == 3 ? 20.0F / 3.0F : 4.0F;
    const material_crystal_habit habit = phase.habit;
    const float half_size = 0.5F * habit.size;

    const float2 valley = habit.arms > 0.0F ? arm_valley(habit) : float2(1.0F);
    const float plan = habit.arms > 0.0F ? habit.arms * valley.y / valley.x : M_PI_F;
    const float slender = habit.width * (Rank == 3 ? habit.thickness : 1.0F);
    const float2 unit = metal::powr(float2(M_PI_F / plan, unit_ball<Rank> / chamfered) / slender, power);

    const float grown = safe_div(1.0F - metal::powr(1.0F - habit.nucleation, order), order * habit.nucleation, 1.0F);
    const float volume = unit_ball<Rank> * metal::powr(half_size, float(Rank)) * grown * exponential_mean(float(Rank) * habit.spread);

    const float deviation = clustered(crystals, phase.population.affinity);
    const float even = exponential_mean(deviation);
    const auto separate = [&] {
        const float met = -metal::log(1.0F - generation.covering);
        const float excess = 0.5F * met * (exponential_mean(2.0F * deviation) / (even * even) - 1.0F);
        return met * metal::exp(excess) * safe_div(metal::sinh(excess), excess, 1.0F);
    };
    const float extended = generation.confluent ? 1.0F : separate();

    return {
        habit,
        phase.population.affinity,
        metal::powr(volume * generation.share / (phase.population.share * extended), power),
        half_size * metal::mix(unit.x, unit.y, habit.faceting),
        1.0F / metal::mix(metal::min(1.0F, valley.x), M_SQRT1_2_F, habit.faceting),
        powr(enriched(phase.population.affinity, richness) / generation.richness, power),
        even,
        branch(crystals.seed, index)
    };
}

template <int Rank>
static inline auto nucleus_lattice(const Surface_location at, const float cell) -> Lattice<3> {
    return lattice_at(at.point * active_crystal_axes<Rank> / cell);
}

static inline auto fed(const float3 far) -> float3 { return metal::max(1.0F - far * far * far * far, FLT_EPSILON); }

template <int Rank>
[[gnu::always_inline]] static inline auto sample_nucleation_site(const Crystal_species kind, const Lattice<3> at, const float3 corner) -> Nucleation_site {
    const int3 address = at.neighbor(int3(corner));
    const uint4 words = hashed(address, kind.field);
    const float3 site = unit_draws(words).xyz * active_crystal_axes<Rank>;
    const float3 away = corner + site - at.local;
    const float3 far = away / growth_window;
    const auto feed = [&](const int axis) {
        const auto distance = Dual<3>::variable(far[axis], axis).mapped(far[axis], -active_crystal_axes<Rank>[axis] / (growth_window * kind.cell));
        return max(1.0F - squared(squared(distance)), FLT_EPSILON);
    };
    return {
        words, (float3(address) + site) * kind.cell, away * kind.cell, feed(0) * feed(1) * feed(2), standard_draw(half_draws(words & 0xFFFFU).w), kind.habit.nucleation * half_draws(words >> 16U).w
    };
}

template <int Rank>
[[gnu::always_inline]] static inline auto nucleated(const material_crystals& crystals, const Crystal_species kind, const Nucleation_site site, const Crystal_setting setting) -> Crystal_nucleus {
    constexpr float overlap = 0.75F;
    constexpr uint spare_bits = 0x1FFU;
    const auto patched = [&] { return unit_draws(int4(int3(metal::floor(site.place / crystals.domain + overlap * float3(site.words.xyz & spare_bits) * 0x1p-9F)), 0), crystals.seed); };
    const bool patchy = crystals.domain > 0.0F;
    const float4 mood = patchy ? patched() : float4(0.5F, 0.0F, 0.0F, 0.0F);
    const auto gathered = [&] { return metal::powr(enriched(kind.affinity, clustered(crystals, standard_draw(mood.x))) / kind.even, 1.0F / float(Rank)); };
    const uint4 words = pcg(site.words);
    const float swinging = mood.z * (1.0F - metal::cos(crystals.swing));
    const auto swung = [&](const float3 pole) { return swinging > 0.0F ? shading::basis(pole) * shading::cap_direction(bearing(math_tau * mood.y), swinging) : pole; };
    const float4 turn = half_draws(words & 0xFFFFU);
    const float3 free = shading::cap_direction(bearing(math_tau * turn.x), 2.0F * turn.y);
    const float3 upright = swung(metal::any(setting.upright != 0.0F) ? setting.upright : setting.pole);
    const metal::float3x3 level = shading::basis(metal::mix(metal::copysign(1.0F, metal::dot(free, upright)) * free, swung(setting.pole), kind.habit.alignment), float3(1.0F, 0.0F, 0.0F));
    const metal::float2x2 spin = rotation(math_tau * turn.z * (1.0F - kind.habit.alignment));
    return {
        level * metal::float3x3(float3(spin[0], 0.0F), float3(spin[1], 0.0F), float3(0.0F, 0.0F, 1.0F)),
        half_draws(words >> 16U),
        kind.radius * metal::exp(kind.habit.spread * site.size) * (patchy ? gathered() : 1.0F),
        words.x ^ site.words.w
    };
}

// --- [IMPINGEMENT]

template <int Rank>
[[gnu::always_inline]] static inline auto growth_arrival(const Crystal_species kind, const Nucleation_site site, const Crystal_nucleus nucleus, const Wander wander, const float pixel) -> Dual<3> {
    const auto size = nucleus.radius * kind.swell;
    const float amplitude = kind.habit.raggedness * kind.habit.size;
    const auto offset = Dual_vector<3, 3>::made([&](const int axis) {
        const auto distance = Dual<3>::variable(-site.offset[axis], axis) * active_crystal_axes<Rank>[axis];
        return distance + amplitude * wander.relief(axis).without_unresolved_variance();
    });
    const auto local = metal::transpose(nucleus.frame) * offset * (1.0F / size);
    return site.birth + growth_front(kind.habit, local, pixel / size) / site.feed;
}

static inline auto growth_distance(const Dual<3> difference) -> Dual<3> {
    const auto rate = length(gradient(difference));
    return rate.value > 0.0F ? difference / rate : Dual<3>(metal::sign(difference.value) * FLT_MAX);
}

template <int Rank>
static inline auto closest_arrivals(const material_crystals& crystals,
    const Crystal_species kind,
    const uint phase,
    const bool confluent,
    const Surface_location at,
    const Wander wander,
    const Crystal_setting setting,
    const Crystal_arrivals held) -> Crystal_arrivals {
    constexpr uint3 axes(0U, 1U, 2U);
    const float pixel = at.footprint();
    const float limit = confluent ? FLT_MAX : 1.0F;
    const Lattice<3> lattice = nucleus_lattice<Rank>(at, kind.cell);
    const float3 near = metal::select(float3(-1.0F), float3(1.0F), lattice.local > 0.5F);
    const float slack = metal::length(wander.shift.xyz) * kind.habit.raggedness * kind.habit.size + 0.5F * metal::length(float2(pixel, crystals.merging));
    const float richest = clustered(crystals, metal::copysign(standard_reach, kind.affinity));
    const float reach = kind.radius * kind.swell.value * kind.extent * metal::powr(enriched(kind.affinity, richest) / kind.even, 1.0F / float(Rank));
    const float longest = reach * metal::exp(kind.habit.spread * standard_reach);
    return fold(Steps<1U << uint(2 * Rank)>(), held, [&](const uint index, const Crystal_arrivals best) {
        const float3 step = float3((uint3(index) >> axes) & 1U) * active_crystal_axes<Rank>;
        const float3 ring = float3((uint3(index) >> (axes + uint(Rank))) & 1U) * active_crystal_axes<Rank>;
        const float3 corner = near * (step + ring * (2.0F * step - 1.0F));
        const float3 gap = metal::max(metal::max(corner - lattice.local, lattice.local - corner - 1.0F), 0.0F) * active_crystal_axes<Rank>;
        const float3 feed = fed(gap / growth_window);
        const float latest = metal::min(best.second.time, limit);
        const auto consider_site = [&] {
            const Nucleation_site site = sample_nucleation_site<Rank>(kind, lattice, corner);
            const auto measured = [&] { return best.insert_arrival({growth_arrival<Rank>(kind, site, nucleated<Rank>(crystals, kind, site, setting), wander, pixel).value, corner, phase}); };
            return metal::length(site.offset) - slack < (latest - site.birth) * reach * metal::exp(kind.habit.spread * site.size) * site.feed.value ? measured() : best;
        };
        return metal::length(gap) * kind.cell - slack < latest * longest * (feed.x * feed.y * feed.z) ? consider_site() : best;
    });
}

template <int Rank, uint Phases, typename Source, typename State, typename Visit>
static inline auto grown(const material_crystals& crystals, const Source phases, const Surface_location at, const Crystal_setting setting, const State ground, const Visit visit) -> State {
    constexpr float outline_exponent = 0.75F;
    constexpr uint outline_octaves = 5U;
    constexpr uint outline_stream = 16U;
    constexpr uint crowds = 4U;
    constexpr float2 fading(0.35F, 1.0F);

    struct Progress {
        State state;
        Dual<2> open;
        float left;
        float resolved;
        Crystal_generation generation;
        Wander outline;
        Crystal_arrivals arrivals;
    };

    const float pixel = at.footprint();
    const auto richness = setting.enrichment.without_unresolved_variance();
    const uint count = fold(Steps<Phases>(), 0U, [&](const uint index, const uint last) { return phases(index).population.share > 0.0F ? index + 1U : last; });
    const auto stream_of = [&](const Crystal_generation generation) { return branch(crystals.seed, outline_stream + generation.first); };
    const auto kind_of = [&](const Crystal_generation generation, const uint index) { return species<Rank>(crystals, generation, phases(index), index, richness); };

    const auto nucleating = [&](const uint first, const Progress before) {
        const Crystal_generation generation = sample_generation(crystals, phases, first, count, before.left, richness);
        const float resolved = generation.covering > 0.0F ? 1.0F - metal::smoothstep(fading.x, fading.y, pixel / generation.finest) : 0.0F;
        const Wander outline = resolved > 0.0F && generation.raggedness > 0.0F ? wander<outline_octaves>(at.point, generation.finest, outline_exponent, 1.0F, pixel, stream_of(generation)) : Wander{};
        return Progress{.state = before.state, .open = before.open, .left = before.left, .resolved = resolved, .generation = generation, .outline = outline, .arrivals = {}};
    };

    const auto shade_generation = [&](const Progress before) {
        const Crystal_generation generation = before.generation;
        const float resolved = before.resolved;
        const auto arrived = [&](const Crystal_arrival winner) {
            const auto described = [&] {
                const Crystal_species kind = kind_of(generation, winner.phase);
                const Nucleation_site site = sample_nucleation_site<Rank>(kind, nucleus_lattice<Rank>(at, kind.cell), winner.corner);
                const Crystal_nucleus nucleus = nucleated<Rank>(crystals, kind, site, setting);
                return Crystallite{
                    .frame = nucleus.frame,
                    .local = -site.offset * nucleus.frame,
                    .active = active_crystal_axes<Rank>,
                    .arrival = growth_arrival<Rank>(kind, site, nucleus, before.outline, pixel),
                    .edge = 0.0F,
                    .draw = nucleus.draw,
                    .reach = growth_window * metal::sqrt(float(Rank)) * kind.cell,
                    .population = 1.0F,
                    .phase = winner.phase,
                    .key = nucleus.key
                };
            };
            return winner.time < FLT_MAX ? described() : Crystallite{};
        };
        const Crystallite first = arrived(before.arrivals.first);
        const Crystallite second = arrived(before.arrivals.second);
        const bool paired = before.arrivals.second.time < FLT_MAX;
        const Dual<3> outline = generation.confluent ? Dual<3>(-FLT_MAX) : growth_distance(first.arrival - 1.0F);
        const Dual<3> meeting = paired ? growth_distance(first.arrival - second.arrival) : Dual<3>(-FLT_MAX);
        const auto bounded = [&] { return generation.confluent ? Dual<2>(1.0F) : shape_coverage(along(outline, at), crystals.merging); };
        const Dual<2> covered = before.arrivals.first.time < FLT_MAX ? before.open * bounded() * resolved : Dual<2>(0.0F);
        const Dual<2> nearer = paired ? shape_coverage(along(meeting, at), crystals.merging) : Dual<2>(1.0F);
        const Dual<2> bared = generation.confluent || generation.last < count || before.open.value < 1.0F ? Dual<2>() : max(1.0F - covered - (1.0F - resolved) * generation.covering, 0.0F);

        const auto laid = [&](const Progress held, const Crystallite crystal, const Dual<2> share) {
            const Dual<2> weight = min(share, held.open);
            const Dual<2> kept = 1.0F - held.open + bared;
            const auto visited = [&] {
                return with<&Progress::state, &Progress::open>(held, visit(held.state, crystal, kept.value > 0.0F ? weight / (kept + weight) : Dual<2>(1.0F)), held.open - weight);
            };
            return weight.value > 0.0F ? visited() : held;
        };

        const auto distinct = [&](const uint place, const Progress held) {
            const bool leading = place == 0U;
            const Dual<2> part = covered * (leading ? nearer : 1.0F - nearer);
            const auto described = [&] {
                const Dual<3> outward = max(outline, leading ? meeting : -meeting);
                const Crystallite whole = with<&Crystallite::edge>(leading ? first : second, outward);
                const material_crystal_phase phase = phases(whole.phase);
                const float mantle = 2.0F * phase.habit.mantle * whole.draw.w;
                const auto mantled = [&] {
                    const Dual<3> rim = growth_distance(whole.arrival - (1.0F - mantle));
                    const Dual<2> core = shape_coverage(along(rim, at));
                    const uint grown_as = metal::min(phase.overgrowth, Phases - 1U);
                    const Crystallite crust =
                        with<&Crystallite::edge, &Crystallite::draw, &Crystallite::phase, &Crystallite::key>(whole, max(outward, -rim), whole.draw.wzyx, grown_as, branch(whole.key, grown_as));
                    return laid(laid(held, with<&Crystallite::edge>(whole, max(outward, rim)), part * core), crust, part * (1.0F - core));
                };
                return mantle > 0.0F ? mantled() : laid(held, whole, part);
            };
            return part.value > 0.0F ? described() : held;
        };

        const uint phases_in_generation = generation.last - generation.first;
        const auto crowded = [&](const uint phase_offset, const Progress held) {
            const uint index = generation.first + phase_offset;
            const material_crystal_phase phase = phases(index);
            const float block = metal::exp2(metal::ceil(metal::log2(pixel)));
            const uint4 words = hashed(nucleus_lattice<Rank>(at, block).cell, branch(stream_of(generation), crowds + phase_offset));
            const float4 draw = unit_draws(words);
            const float population = metal::max(1.0F, block * block / (phase.habit.size * phase.habit.size));
            const auto mean = min(1.0F, generation.covering * phase.population.share / generation.share * enriched(phase.population.affinity, richness) / generation.richness);
            const Crystallite crowd{
                .frame = metal::float3x3(1.0F),
                .local = float3(0.0F),
                .active = active_crystal_axes<Rank>,
                .arrival = Dual<3>(M_SQRT1_2_F),
                .edge = Dual<3>(-0.5F * phase.habit.size),
                .draw = draw,
                .reach = 0.0F,
                .population = population,
                .phase = index,
                .key = words.x
            };
            return laid(
                held, crowd, generation.confluent && phase_offset + 1U == phases_in_generation ? held.open : before.open * ((1.0F - resolved) * along(sampled_mean(mean, population, draw.y), at)));
        };

        const Progress resolved_crystals = fold(Steps<2U>(resolved > 0.0F ? 2U : 0U), before, distinct);
        const Progress shared =
            fold(Steps<(Phases < uint(material_crystal_siblings) ? Phases : uint(material_crystal_siblings))>(resolved < 1.0F ? phases_in_generation : 0U), resolved_crystals, crowded);
        return with<&Progress::open, &Progress::left>(shared, generation.confluent ? Dual<2>(0.0F) : shared.open, before.left * (1.0F - generation.covering));
    };

    return fold(
        Steps<Phases>(count),
        Progress{.state = ground, .open = 1.0F, .left = 1.0F, .resolved = 0.0F, .generation = {}, .outline = {}, .arrivals = {}},
        [&](const uint index, const Progress held) {
            const Progress grouped = index == held.generation.last ? nucleating(index, held) : held;
            const auto sample_phase_arrivals = [&] {
                return with<&Progress::arrivals>(
                    grouped, closest_arrivals<Rank>(crystals, kind_of(grouped.generation, index), index, grouped.generation.confluent, at, grouped.outline, setting, grouped.arrivals));
            };
            const Progress met = grouped.resolved > 0.0F && phases(index).population.share > 0.0F ? sample_phase_arrivals() : grouped;
            return index + 1U == met.generation.last && met.generation.covering > 0.0F ? shade_generation(met) : met;
        },
        [&](const Progress held) { return held.open.value > least_share; })
        .state;
}

// --- [EQUAL_GRAINS]

inline auto material_grain::operator()(const Strata_point at, const uint field) const -> Grain_sample {
    constexpr float bevel = 2.0F * (0.5F + level_samples.y / 3.0F) / level_samples.x;
    const float3 stretch(1.0F, 1.0F / elongation, 1.0F);
    const Surface_location flat = at.location() * stretch;
    const metal::float3x3 axes = at.axes();
    const material_crystals growth{.confluent = 1U, .seed = field};
    const material_crystal_phase phase{.habit = {.size = size, .spread = spread, .width = 1.0F, .thickness = 1.0F, .raggedness = raggedness}, .population = {.share = 1.0F}};
    const Surface_location stock{float3(0.0F), at.pixel[0], at.pixel[1]};
    const Grain_sample unseen{.own = 0.5F, .other = 0.5F, .step = relief, .steepness = stock.hidden(bevel / (size * size)).slope_covariance};
    const auto met = [&](const Grain_sample held, const Crystallite crystal, const Dual<2> share) {
        const auto entered = [&] {
            const float3 inside = crystal.frame * crystal.local / stretch;
            const float rate = metal::length(stretch * crystal.edge.slope);
            return with<&Grain_sample::own, &Grain_sample::other, &Grain_sample::seen, &Grain_sample::edge, &Grain_sample::pole, &Grain_sample::travel, &Grain_sample::key>(held,
                crystal.draw,
                crystal.draw,
                1.0F,
                rate > 0.0F ? along(crystal.edge, flat) / rate : Dual<2>(-FLT_MAX),
                safe_normalize(axes * crystal.frame[2]),
                axes * Dual_vector<3, 3>{{{at.along.mapped(-inside.x, -1.0F), at.depth.mapped(-inside.y, -1.0F), at.strike.mapped(-inside.z, -1.0F)}}},
                crystal.key);
        };
        const auto shared = [&] { return with<&Grain_sample::other, &Grain_sample::beyond>(held, crystal.draw, share); };
        return crystal.reach <= 0.0F ? with<&Grain_sample::seen>(held, held.seen * (1.0F - share.value)) : held.seen > 0.0F ? shared() : entered();
    };
    return size > 0.0F ? grown<3, 1U>(growth, [&](const uint) { return phase; }, flat, Crystal_setting{float3(0.0F, 1.0F, 0.0F), 0.0F}, unseen, met) : unseen;
}

static inline auto grained(const material_grain grain, const Grain_sample lump, const material_constituent body) -> material_constituent {
    const auto varied = [&](const int lane) { return lump.mean([lane](const float4 draw) { return 2.0F * draw[lane] - 1.0F; }).value; };
    return with<&material_constituent::color, &material_constituent::roughness>(
        body, packed_float3(metal::saturate(float3(body.solved().color) * (1.0F + grain.shade * varied(1)))), metal::saturate(body.roughness + grain.polish * varied(3)));
}

// --- [INTERIOR]

inline auto Crystallite::lamella(const float3 axis, const float pitch, const float variation, const Dual<3> bend, const Surface_location at) const -> Lamella {
    const Dual<3> level = along_axis(axis) * (1.0F / pitch) + bend;
    const Lattice<1> cell = lattice_at(level.value);
    const float4 edges = walls(cell, variation);
    const int offset = int(edges.z <= 0.0F) - int(edges.y > 0.0F);
    const float2 pair = offset < 0 ? edges.xy : offset > 0 ? edges.zw : edges.yz;
    const Dual<3> above = level.mapped(-pair.x, 1.0F);
    const Dual<3> below = level.mapped(pair.y, -1.0F);
    const auto rate = length(gradient(level.without_unresolved_variance()));
    return {
        cell.neighbor(int2(offset, 0)).x,
        along(above * (1.0F / metal::max(pair.y - pair.x, FLT_EPSILON)), at),
        along(safe_div(min(above, below), rate), at),
        frequency_clamp(at.footprint() * rate.value) / population
    };
}

inline auto Crystallite::facet(const float3 axis, const float limit, const Surface_location at) const -> Facet {
    const float3 outward = at.normal();
    const float3 pole = frame * axis;
    const float rise = metal::dot(pole, outward);
    const float level = metal::copysign(metal::max(metal::abs(rise), FLT_EPSILON), rise);
    const float steepness = metal::length(pole - rise * outward) / metal::abs(level);
    const auto single = [&] {
        const auto buried = -along(along_axis(axis), at) / level - steepness * reach;
        return Facet{buried, metal::saturate(1.0F - steepness * steepness / (limit * limit))};
    };
    const auto many = [&] {
        const float secant = metal::sqrt(1.0F + limit * limit);
        const float excess = limit * limit / (secant + 1.0F);
        return Facet{at.hidden((2.0F / 3.0F) * excess), sampled_mean(excess / (secant + 1.0F), population, draw.z).value};
    };
    return reach > 0.0F ? single() : many();
}

static inline auto ridged(const material_dendrite dendrite, const material_crystal_habit habit, const Crystallite crystal, const Surface_location at) -> Dendrite_ridge {
    constexpr float variation = 0.6F;
    constexpr float bend_length = 4.0F;
    const bool distinct = crystal.reach > 0.0F;
    const float3 outward = at.normal();
    const float3 pole = crystal.frame[2];
    const float facing = metal::dot(pole, outward);
    const float lying = distinct ? facing * facing : 1.0F / 3.0F;
    const auto feathered = [&] {
        const float2 aspect(1.0F, habit.width);
        const auto axes = arm_axes(habit.arms, crystal.local.xy / aspect);
        const float2 fork = bearing(2.0F * arm_half_angle(habit));
        return safe_normalize((axes * float2(fork.y, -fork.x)) / aspect);
    };
    const float3 branch_axis(distinct && habit.arms > 0.0F ? feathered() : bearing(math_tau * crystal.draw.x), 0.0F);
    const float2 steep(dendrite.relief * lying, dendrite.terrace * (1.0F - lying));
    constexpr float ridge_mean = 0.25F * (1.0F + variation * variation / 6.0F);
    constexpr float2 gaps(1.0F - variation, 1.0F + variation);
    const float terrace_power = metal::dot(gaps, metal::log(gaps)) / (variation * variation);
    const auto combed = [&] {
        const Dual<3> bend = dendrite.wander > 0.0F ? gradient_noise(crystal.key).scaled(1.0F / (bend_length * dendrite.ridge))(at) * dendrite.wander : Dual<3>(0.0F);
        const auto profile = [&](const float3 axis, const bool terraced) {
            const Dual<2> across = along(crystal.along_axis(axis) + bend * dendrite.ridge, at);
            const float width = metal::length(across.slope) / dendrite.ridge;
            const float seen = frequency_clamp(width);
            const float mean = terraced ? 0.5F : ridge_mean;
            const float power = terraced ? terrace_power : 1.0F;
            const auto filtered = [&] {
                const Lattice<1> cell = lattice_at(across.value / dendrite.ridge);
                const float4 walls = crystal.walls(cell, variation);
                const float span = metal::max(width, FLT_EPSILON);
                const auto ramps = [&](const float3 start, const float3 end, const float3 level, const float3 slope) {
                    const float3 low = metal::clamp(start / span, -0.5F, 0.5F);
                    const float3 high = metal::clamp(end / span, -0.5F, 0.5F);
                    const float3 share = high - low;
                    const float3 center = 0.5F * span * (low + high) - start;
                    const float3 turning = float3(metal::abs(low) < 0.5F) - float3(metal::abs(high) < 0.5F);
                    return float4(metal::dot(share, level + slope * center), metal::dot(share, slope), metal::dot(share, slope * slope), metal::dot(turning, slope) / span);
                };
                const float3 left = walls.xyz;
                const float3 right = walls.yzw;
                const float3 middle = 0.5F * (left + right);
                const float3 sign = (cell.cell.x & 1) == 0 ? float3(-1.0F, 1.0F, -1.0F) : float3(1.0F, -1.0F, 1.0F);
                return terraced ? ramps(left, right, 0.5F * (1.0F - sign), sign / (right - left)) : ramps(left, middle, 0.0F, 1.0F) + ramps(middle, right, middle - left, -1.0F);
            };
            const float4 sample = seen > 0.0F ? filtered() : float4(mean, 0.0F, power, 0.0F);
            const float slope = seen * sample.y;
            const float lost = metal::fdim(metal::mix(power, sample.z, seen * seen), slope * slope);
            return across.mapped(dendrite.ridge * metal::mix(mean, sample.x, seen), slope, seen * sample.w / dendrite.ridge) + hidden(across, lost);
        };
        return profile(branch_axis, false) * steep.x + profile(float3(0.0F, 0.0F, 1.0F), true) * steep.y;
    };
    const auto crowded = [&] {
        const float power = (6.0F * dendrite.relief * dendrite.relief + 16.0F * terrace_power * dendrite.terrace * dendrite.terrace) / 35.0F;
        return dendrite.ridge * (ridge_mean * steep.x + 0.5F * steep.y) + at.hidden(power);
    };
    const Dual<2> ridges = dendrite.ridge > 0.0F ? (distinct ? combed() : crowded()) : Dual<2>();
    const auto grooved = [&] {
        const Dual<2> edge = min(along(crystal.edge, at), 0.0F);
        const float depth = -dendrite.groove * metal::exp(edge.value / dendrite.groove_width) / crystal.population;
        const float slope = depth / dendrite.groove_width;
        return edge.mapped(depth, slope, slope / dendrite.groove_width);
    };
    const Dual<2> valley = dendrite.groove_width > 0.0F && crystal.edge.value > -FLT_MAX ? grooved() : Dual<2>();
    const float2 across = safe_normalize((metal::mix(crystal.frame * branch_axis, pole - facing * outward, 1.0F - lying) * surface_axes(at)).xy);
    const float2 grain = distinct ? float2(across.y * across.y - across.x * across.x, -2.0F * across.x * across.y) : float2(0.0F);
    return {ridges + valley, grain, 1.0F - lying};
}

#endif
