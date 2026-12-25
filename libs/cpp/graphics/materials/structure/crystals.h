#pragma once

#include "fractures.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_crystal_phases = 8, material_crystal_siblings = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_crystal_phase {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the volume its crystals take");
    float size PARAMETER(parameter_unit_meter, 0.000001F, 1.0F, "Median width of the ball or disc a crystal would fill") USUAL(0.0002F, 0.03F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of that width") USUAL(0.3F, 0.7F);
    float nucleation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the growth over which nuclei keep appearing, 0 starting all at once");
    simd_float2 aspect MEANING("Width and thickness of a crystal over its length: equal at 1, tabular with a small thickness, needle with both small");
    float faceting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flat faces at 1, rounded at 0");
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Wander of an outline over the width of the crystal") USUAL(0.0F, 0.6F);
    float arms PARAMETER(parameter_unit_one, 0.0F, 12.0F, "Arms that outrun the rest of the front, 0 for a compact crystal");
    float lag PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Slowness of the front across an arm over its slowness along it");
    float branching PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Distance between side branches of an arm over the radius, 0 for a plain arm") USUAL(0.03F, 0.2F);
    float alignment PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Crystals lying at random at 0, all along the fabric at 1");
    float affinity PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Change of the logarithm of its share per unit of enrichment");
    float mantle PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Mean share of the radius another phase overgrows, up to twice that on a single crystal");
    uint32_t overgrowth PARAMETER(parameter_unit_one, 0, 7, "Phase of that mantle");
    uint32_t generation PARAMETER(parameter_unit_one, 0, 7, "Order of growth, up to 4 phases of one generation competing for the same nuclei and earlier ones keeping their shape");
} material_crystal_phase;

typedef struct material_crystals {
    material_crystal_phase phases[material_crystal_phases];
    simd_float2 fabric MEANING("Inclination and azimuth of the pole tabular crystals face, in radians");
    float domain PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of a patch whose crystals share their enrichment and their fabric, 0 for one patch") USUAL(0.01F, 0.1F);
    float clustering PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of the enrichment between patches");
    float swing PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn of the fabric from patch to patch");
    float merging PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth over which two crystals show through each other where they meet") USUAL(0.0F, 0.0003F);
    uint32_t count PARAMETER(parameter_unit_one, 1, 8, "Phases in use, in order of their generation");
    uint32_t confluent PARAMETER(parameter_unit_one, 0, 1, "Last generation growing until its crystals meet at 1, or stopping at its size at 0");
    uint32_t seed MEANING("Draw of the block");
} material_crystals;

typedef struct material_dendrite {
    float ridge PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance between the ridges side branches leave, and between the planes that step a tilted crystal") USUAL(0.0001F, 0.001F);
    float relief PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Slope of the ridges on a crystal lying flat") USUAL(0.0F, 0.1F);
    float terrace PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Slope of the steps on a crystal standing upright") USUAL(0.05F, 0.5F);
    float groove PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Depth of the valley where two crystals meet");
    float groove_width PARAMETER(parameter_unit_meter, 0.000001F, 0.01F, "Reach of that valley into a crystal");
    float wander PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Bend of a ridge over the distance between ridges");
} material_dendrite;

#ifdef __METAL_VERSION__

#include "../../shading/geometry.h"
#include "../../shading/gradient_noise.h"

struct Crystal_setting {
    float3 pole;
    Dual<3> enrichment;
};

struct Growth_front {
    float time;
    float3 slope;

    auto distance() const -> Dual<3> { return Dual<3>(time, slope) * (1.0F / metal::max(metal::length(slope), FLT_MIN)); }

    friend auto operator-(const Growth_front a, const Growth_front b) -> Growth_front { return {a.time - b.time, a.slope - b.slope}; }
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
    Dual<3> arrival;
    Dual<3> edge;
    float4 draw;
    float reach;
    float arm;
    float population;
    uint phase;
    uint key;

    auto along_axis(const float3 axis) const -> Dual<3> { return {metal::dot(local, axis), frame * axis}; }

    auto lamella(const float3 axis, const float pitch, const float variation, const Dual<3> bend, const Surface_location at) const -> Lamella;

    auto facet(const float3 axis, const float limit, const Surface_location at) const -> Facet;
};

struct Dendrite_ridge {
    Dual<2> relief;
    float2 across;
    float upright;
};

struct Crystal_nucleus {
    metal::float4x4 habit;
    float3 pole;
    float3 offset;
    float4 turn;
    float4 draw;
    float radius;
    float birth;
    uint kind;
    uint key;

    auto aspect() const -> float3 { return float3(1.0F, habit[1].xy); }

    auto frame() const -> metal::float3x3;

    auto front(const float3 local, const float width) const -> Growth_front;

    auto reached(const Wander wander, const float window, const float pixel) const -> Growth_front;
};

struct Crystal_brood {
    metal::float4x4 growth;
    metal::float4x4 shape;
    metal::float4x4 outline;
    metal::float4x4 extent;
    float3 patch;
    float cell;
    float covering;
    float longest;
    float finest;
    uint first;
    uint last;
    uint field;
    uint seed;
    bool confluent;

    template <int Rank>
    auto nucleus(const Lattice_point at, const float3 corner, const Crystal_setting setting) const -> Crystal_nucleus;
};

struct Crystal_contest {
    Growth_front fronts[2];
    float3 corners[2];

    auto entered(const Growth_front front, const float3 corner) const -> Crystal_contest {
        return front.time < fronts[0].time ? Crystal_contest{{front, fronts[0]}, {corner, corners[0]}} : front.time < fronts[1].time ? Crystal_contest{{fronts[0], front}, {corners[0], corner}} : *this;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DISTRIBUTIONS]

constexpr constant float standard_reach = 2.4494897F;

static inline auto standard_draw(const float draw) -> float { return standard_reach * triangular_quantile(draw); }

// --- [HABIT]

template <int Rank>
constexpr constant float unit_ball = Rank == 3 ? 4.0F / 3.0F * M_PI_F : M_PI_F;

static inline auto arm_valley(const material_crystal_phase phase) -> float2 {
    const float2 valley = bearing(M_PI_F / metal::max(phase.arms, 2.0F));
    return float2(valley.x + (phase.branching > 0.0F ? valley.y / valley.x : phase.lag) * valley.y, valley.y);
}

static inline auto arm_heading(const float arms, const float2 at) -> float2 {
    const float turn = math_tau / arms;
    return bearing(turn * metal::rint(metal::precise::atan2(at.y, at.x) / turn));
}

inline auto Crystal_nucleus::frame() const -> metal::float3x3 {
    const float alignment = habit[1].w;
    const float3 free = shading::cap_direction(bearing(math_tau * turn.x), 2.0F * turn.y);
    const metal::float3x3 level = shading::basis(metal::mix(free, metal::copysign(1.0F, metal::dot(free, pole)) * pole, alignment), float3(1.0F, 0.0F, 0.0F));
    const metal::float2x2 spin = rotation(math_tau * turn.z * (1.0F - alignment));
    return level * metal::float3x3(float3(spin[0], 0.0F), float3(spin[1], 0.0F), float3(0.0F, 0.0F, 1.0F));
}

inline auto Crystal_nucleus::front(const float3 local, const float width) const -> Growth_front {
    const float3 p = local / aspect();
    const float arms = habit[2].x;
    const float lag = habit[2].y;
    const float branching = habit[2].z;
    const auto starred = [&] {
        const float2 arm = arm_heading(arms, p.xy);
        const float2 beside = metal::copysign(1.0F, metal::dot(p.xy, float2(-arm.y, arm.x))) * float2(-arm.y, arm.x);
        const float2 folded(metal::dot(p.xy, arm), metal::dot(p.xy, beside));
        const auto branched = [&] {
            const float2 fork = bearing(math_tau / arms);
            const float2 root(1.0F, -fork.x / fork.y);
            const float level = metal::dot(folded, root) / branching;
            const float gap = level - metal::rint(level);
            const float seen = noise_visibility(width / branching);
            const float slowness = lag * fork.y;
            return float3(float2(1.0F, (1.0F - fork.x) / fork.y) + metal::copysign(seen * slowness, gap) * root, slowness * branching * (metal::mix(0.25F, metal::abs(gap), seen) - metal::copysign(seen, gap) * level));
        };
        const float3 rate = branching > 0.0F ? branched() : float3(1.0F, lag, 0.0F);
        return float3(rate.x * arm + rate.y * beside, metal::dot(rate.xy, folded) + rate.z);
    };
    const auto compact = [&] {
        const float span = metal::length(p.xy);
        return float3(p.xy / metal::max(span, FLT_MIN), span);
    };
    const float3 plan = arms > 0.0F ? starred() : compact();
    const float rounded = metal::length(float2(plan.z, p.z));
    const float3 size = metal::abs(p);
    const float largest = metal::max3(size.x, size.y, size.z);
    const float chamfer = 0.5F * (size.x + size.y + size.z);
    const float3 face = chamfer > largest ? float3(0.5F) : size.x >= largest ? float3(1.0F, 0.0F, 0.0F) : size.y >= largest ? float3(0.0F, 1.0F, 0.0F) : float3(0.0F, 0.0F, 1.0F);
    const float faceting = habit[1].z;
    return {metal::mix(rounded, metal::max(chamfer, largest), faceting), metal::mix(float3(plan.xy * plan.z, p.z) / metal::max(rounded, FLT_MIN), metal::copysign(face, p), faceting) / aspect()};
}

// --- [NUCLEATION]

static inline auto fabric_setting(const material_crystals crystals, const Dual<3> enrichment = 0.0F) -> Crystal_setting {
    const float2 dip = bearing(crystals.fabric.x);
    return {float3(dip.y * bearing(crystals.fabric.y), dip.x), enrichment};
}

template <int Rank>
static inline auto bred(const material_crystals crystals, const uint first, const float open) -> Crystal_brood {
    constexpr float power = 1.0F / float(Rank);
    constexpr float order = float(Rank) + 1.0F;
    constexpr float chamfered = Rank == 3 ? 20.0F / 3.0F : 4.0F;
    const uint generation = crystals.phases[first].generation;
    const uint most = Steps<material_crystal_phases>(crystals.count).count;
    const Crystal_brood none{metal::float4x4(0.0F), metal::float4x4(0.0F), metal::float4x4(0.0F), metal::float4x4(0.0F), float3(0.0F), 0.0F, 0.0F, 0.0F, INFINITY, first, first, branch(crystals.seed, generation), crystals.seed, false};
    const auto joined = [&](const uint sibling, const Crystal_brood held) {
        const material_crystal_phase phase = crystals.phases[held.last];
        const float2 valley = arm_valley(phase);
        const float plan = phase.arms > 0.0F ? phase.arms * valley.y / valley.x : M_PI_F;
        const float unit = metal::mix(metal::powr(plan * unit_ball<Rank> / M_PI_F, -power), metal::powr(chamfered, -power), phase.faceting);
        const float slender = Rank == 3 ? phase.aspect.x * phase.aspect.y : phase.aspect.x;
        const float radius = 0.5F * phase.size * metal::powr(unit_ball<Rank> / slender, power) * unit;
        const float reach = 1.0F / metal::mix(phase.arms > 0.0F ? metal::min(1.0F, valley.x) : 1.0F, M_SQRT1_2_F, phase.faceting);
        const float grown = phase.nucleation > 0.0F ? (1.0F - metal::powr(1.0F - phase.nucleation, order)) / (order * phase.nucleation) : 1.0F;
        const float volume = unit_ball<Rank> * metal::powr(0.5F * phase.size, float(Rank)) * grown * metal::exp(0.5F * float(Rank * Rank) * phase.spread * phase.spread);
        const float4 lane = float4(uint4(0U, 1U, 2U, 3U) == sibling);
        return Crystal_brood{held.growth + Dual<4>::outer(float4(radius, phase.spread, phase.nucleation, phase.affinity), lane),
            held.shape + Dual<4>::outer(float4(phase.aspect, phase.faceting, phase.alignment), lane),
            held.outline + Dual<4>::outer(float4(phase.arms, phase.lag, phase.branching, phase.raggedness * phase.size), lane),
            held.extent + Dual<4>::outer(float4(phase.share, phase.share / volume, phase.size, reach), lane),
            held.patch, held.cell, held.covering,
            metal::max(held.longest, radius * reach * metal::exp(phase.spread * standard_reach)),
            metal::min(held.finest, phase.size),
            held.first, held.last + 1U, held.field, held.seed, held.confluent};
    };
    const Crystal_brood kin = fold(Steps<material_crystal_siblings>(most - first), none, joined, [&](const Crystal_brood held) { return crystals.phases[held.last].generation == generation; });
    const metal::float4x4 totals = metal::transpose(kin.extent);
    const float2 share_number(metal::dot(totals[0], float4(1.0F)), metal::dot(totals[1], float4(1.0F)));
    const bool confluent = kin.last == most && crystals.confluent != 0U;
    const float covering = confluent ? 1.0F : metal::min(share_number.x / open, 1.0F - FLT_EPSILON);
    const float extended = confluent ? 1.0F : -metal::log(1.0F - covering);
    const float cell = metal::powr(share_number.x / (share_number.y * extended), power);
    return {kin.growth, kin.shape, kin.outline, kin.extent, float3(safe_div(cell, crystals.domain), crystals.clustering, 1.0F - metal::cos(crystals.swing)), cell, covering, kin.longest, kin.finest, first, kin.last, kin.field, kin.seed, confluent};
}

template <int Rank>
inline auto Crystal_brood::nucleus(const Lattice_point at, const float3 corner, const Crystal_setting setting) const -> Crystal_nucleus {
    constexpr float overlap = 0.75F;
    constexpr uint half_word = 0xFFFFU;
    constexpr uint spare_bits = 0x1FFU;
    const uint4 words = hashed(lattice_neighbor(at.cell, float4(corner, 0.0F)), field);
    const float4 place = unit_draws(words);
    const uint4 second = pcg(words);
    const float4 low = float4(second & half_word) * 0x1p-16F;
    const float4 high = float4(second >> 16U) * 0x1p-16F;
    const float3 seat = place.xyz * float3(1.0F, 1.0F, float(Rank == 3));
    const float3 offset = (corner + seat - at.local.xyz) * cell;
    const float3 home = metal::floor((at.origin.xyz + corner + seat) * patch.x + overlap * float3(words.xyz & spare_bits) * 0x1p-9F);
    const float4 mood = drawn(int4(int3(home), 0), seed);
    const float richness = setting.enrichment.value + metal::dot(setting.enrichment.slope, offset) + patch.y * standard_draw(mood.x);
    const float4 weight = metal::transpose(extent)[1] * metal::exp(metal::transpose(growth)[3] * richness);
    const float3 reached(weight.x, weight.x + weight.y, weight.x + weight.y + weight.z);
    const uint3 beyond = uint3(place.w * (reached.z + weight.w) >= reached);
    const uint kind = beyond.x + beyond.y + beyond.z;
    const float4 lane = float4(uint4(0U, 1U, 2U, 3U) == kind);
    const metal::float4x4 habit(growth * lane, shape * lane, outline * lane, extent * lane);
    const float birth = habit[0].z * low.w;
    const float swelling = confluent ? 0.0F : habit[0].w * richness / float(Rank);
    return {habit,
        patch.z > 0.0F ? shading::basis(setting.pole) * shading::cap_direction(bearing(math_tau * mood.y), patch.z * mood.z) : setting.pole,
        offset,
        low,
        float4(high.yzw, unit_draws(pcg(second)).x),
        habit[0].x * (1.0F - birth) * metal::exp(habit[0].y * standard_draw(high.x) + swelling),
        birth,
        kind,
        second.x ^ words.w};
}

// --- [IMPINGEMENT]

inline auto Crystal_nucleus::reached(const Wander wander, const float window, const float pixel) const -> Growth_front {
    const metal::float3x3 axes = frame();
    const float amplitude = habit[2].w;
    const Growth_front grown = front((amplitude * wander.shift.xyz - offset) * axes / radius, pixel / radius);
    const float3 slope = axes * grown.slope / radius;
    const float3 far = offset / window;
    const float3 fed = metal::max(1.0F - far * far * far * far, 0.0F);
    const float speed = (1.0F - birth) / metal::max(fed.x * fed.y * fed.z, FLT_MIN);
    return {birth + grown.time * speed, (slope + amplitude * (float4(slope, 0.0F) * wander.rate)) * speed};
}

template <int Rank>
static inline auto contested(const Crystal_brood brood, const Lattice_point at, const Wander wander, const Crystal_setting setting, const float horizon, const float pixel) -> Crystal_contest {
    constexpr uint3 axes(0U, 1U, 2U);
    constexpr float window = 1.5F;
    const float4 strays = metal::transpose(brood.outline)[3];
    const float slack = metal::length(wander.shift.xyz) * metal::max(metal::max(strays.x, strays.y), metal::max(strays.z, strays.w));
    const float3 flat(1.0F, 1.0F, float(Rank == 3));
    const float3 near = metal::select(float3(-1.0F), float3(1.0F), at.local.xyz > 0.5F);
    const Growth_front never{horizon, float3(0.0F)};
    return fold(Steps<1U << uint(2 * Rank)>(), Crystal_contest{{never, never}, {float3(0.0F), float3(0.0F)}}, [&](const uint index, const Crystal_contest best) {
        const float3 step = float3((uint3(index) >> axes) & 1U) * flat;
        const float3 ring = float3((uint3(index) >> (axes + uint(Rank))) & 1U) * flat;
        const float3 corner = near * (step + ring * (2.0F * step - 1.0F));
        const float3 gap = metal::max(metal::max(corner - at.local.xyz, at.local.xyz - corner - 1.0F), 0.0F) * flat;
        const auto raced = [&] {
            const Crystal_nucleus seed = brood.nucleus<Rank>(at, corner, setting);
            const float nearest = (metal::length(seed.offset) - slack) / (seed.radius * seed.habit[3].w);
            const bool late = seed.birth + nearest * (1.0F - seed.birth) >= best.fronts[1].time;
            return late ? best : best.entered(seed.reached(wander, window * brood.cell, pixel), corner);
        };
        return metal::length(gap) * brood.cell - slack < best.fronts[1].time * brood.longest ? raced() : best;
    });
}

template <int Rank, typename State, typename Visit>
static inline auto grown(const material_crystals crystals, const Surface_location at, const Crystal_setting setting, const State ground, const Visit visit) -> State {
    constexpr float outline_exponent = 0.75F;
    constexpr uint outline_octaves = 5U;
    constexpr uint crowds = 4U;

    struct Progress {
        State state;
        float open;
        float left;
        uint next;
    };

    struct Sample {
        Crystallite crystal;
        Dual<2> weight;
    };

    const float pixel = at.footprint();
    const auto generation = [&](const uint, const Progress before) {
        const Crystal_brood brood = bred<Rank>(crystals, before.next, before.left);
        const float resolved = 1.0F - metal::smoothstep(0.35F, 1.0F, pixel / brood.finest);
        const float horizon = brood.confluent ? FLT_MAX : 1.0F + 2.0F * (pixel + crystals.merging) / brood.finest;
        const Lattice_point lattice = lattice_split(Noise_point(at.point * float3(1.0F, 1.0F, float(Rank == 3)) / brood.cell));
        const Growth_front never{horizon, float3(0.0F)};
        const auto raced = [&] { return contested<Rank>(brood, lattice, wander<outline_octaves>(at.point, brood.finest, outline_exponent, 1.0F, pixel, branch(brood.field, 1U)), setting, horizon, pixel); };
        const Crystal_contest won = resolved > 0.0F ? raced() : Crystal_contest{{never, never}, {float3(0.0F), float3(0.0F)}};
        const Dual<3> outline = brood.confluent ? Dual<3>(-FLT_MAX) : (won.fronts[0] - Growth_front{1.0F, float3(0.0F)}).distance();
        const Dual<3> meeting = won.fronts[1].time < horizon ? (won.fronts[0] - won.fronts[1]).distance() : Dual<3>(-FLT_MAX);
        const Dual<2> covered = won.fronts[0].time < horizon ? coverage(along(outline, at), crystals.merging) * (before.open * resolved) : Dual<2>(0.0F);
        const Dual<2> nearer = coverage(along(meeting, at), crystals.merging);

        const auto distinct = [&](const uint slot) {
            const uint rank = slot & 1U;
            const bool outer = (slot & 2U) != 0U;
            const Dual<2> part = covered * (rank == 0U ? nearer : 1.0F - nearer);
            const auto described = [&] {
                const Growth_front front = won.fronts[rank];
                const Crystal_nucleus seed = brood.nucleus<Rank>(lattice, won.corners[rank], setting);
                const metal::float3x3 frame = seed.frame();
                const float3 local = -seed.offset * frame;
                const uint kind = brood.first + seed.kind;
                const float mantle = crystals.phases[kind].mantle;
                const Dual<3> rim = mantle > 0.0F ? (front - Growth_front{1.0F - 2.0F * mantle * seed.draw.w, float3(0.0F)}).distance() : Dual<3>(-FLT_MAX);
                const Dual<2> core = coverage(along(rim, at));
                const uint grown_as = outer ? metal::min(crystals.phases[kind].overgrowth, uint(material_crystal_phases) - 1U) : kind;
                const float2 arm = seed.habit[2].x > 0.0F ? arm_heading(seed.habit[2].x, local.xy / seed.aspect().xy) : float2(1.0F, 0.0F);
                return Sample{{frame, local, Dual<3>(front.time, front.slope), max(max(outline, rank == 0U ? meeting : -meeting), outer ? -rim : rim), seed.draw, brood.longest, metal::precise::atan2(arm.y, arm.x), 1.0F, grown_as, outer ? branch(seed.key, grown_as) : seed.key},
                    part * (outer ? 1.0F - core : core)};
            };
            return part.value > 0.0F ? described() : Sample{};
        };

        const auto crowded = [&](const uint slot) {
            const uint kind = slot - crowds;
            const float cell = metal::exp2(metal::ceil(metal::log2(pixel)));
            const uint key = branch(brood.field, slot);
            const float4 draw = unit_draws(lattice_split(Noise_point(at.point / cell)).cell, key);
            const float4 shares = metal::transpose(brood.extent)[0];
            const float4 richer = shares * metal::exp(metal::transpose(brood.growth)[3] * setting.enrichment.value);
            const float mean = metal::min(1.0F, brood.covering * richer[kind] / metal::dot(brood.confluent ? richer : shares, float4(1.0F)));
            const float size = brood.extent[int(kind)].z;
            const float population = metal::max(1.0F, cell * cell / (size * size));
            const float part = metal::saturate(mean + metal::sqrt(mean * (1.0F - mean) / population) * standard_draw(draw.x));
            return Sample{{metal::float3x3(1.0F), float3(0.0F), Dual<3>(0.5F), Dual<3>(-0.5F * size), draw, 0.0F, 0.0F, population, brood.first + kind, key}, Dual<2>(before.open * (1.0F - resolved) * part)};
        };

        const uint until = crowds + (resolved < 1.0F ? brood.last - brood.first : 0U);
        const uint start = resolved > 0.0F ? 0U : crowds;
        const Progress settled = fold(Steps<crowds + uint(material_crystal_siblings)>(until - start), before, [&](const uint round, const Progress held) {
            const uint slot = start + round;
            const Sample found = slot < crowds ? distinct(slot) : crowded(slot);
            const bool closing = brood.confluent && slot >= crowds && slot + 1U == until;
            const Dual<2> weight = closing ? Dual<2>(held.open) : min(found.weight, held.open);
            const auto visited = [&] { return Progress{visit(held.state, found.crystal, min(weight * (1.0F / (1.0F - held.open + weight.value)), 1.0F)), held.open - weight.value, held.left, held.next}; };
            return weight.value > 0.0F ? visited() : held;
        });
        return Progress{settled.state, brood.confluent ? 0.0F : settled.open, before.left * (1.0F - brood.covering), brood.last};
    };

    const Steps<material_crystal_phases> phases(crystals.count);
    return fold(phases, Progress{ground, 1.0F, 1.0F, 0U}, generation, [&](const Progress held) { return held.next < phases.count && held.open > 0.0F; }).state;
}

// --- [INTERIOR]

inline auto Crystallite::lamella(const float3 axis, const float pitch, const float variation, const Dual<3> bend, const Surface_location at) const -> Lamella {
    const Dual<3> level = along_axis(axis) * (1.0F / pitch) + bend;
    const auto wall = [&](const float whole) { return whole + variation * (unit_draws(int4(int(whole), 0, 0, 0), key).x - 0.5F); };
    const float nearest = metal::rint(level.value);
    const Dual<3> gap = level - wall(nearest);
    const float rate = metal::length(gap.slope);
    const float base = nearest - float(gap.value < 0.0F);
    const Dual<3> place = (level - wall(base)) * (1.0F / (wall(base + 1.0F) - wall(base)));
    return {int(base), along(place, at), along(abs(gap) * (1.0F / rate), at), noise_visibility(at.footprint() * rate) / population};
}

inline auto Crystallite::facet(const float3 axis, const float limit, const Surface_location at) const -> Facet {
    const float3 outward = safe_normalize(metal::cross(at.dx, at.dy));
    const float3 pole = frame * axis;
    const float rise = metal::dot(pole, outward);
    const float level = metal::copysign(metal::max(metal::abs(rise), FLT_EPSILON), rise);
    const float steepness = metal::length(pole - rise * outward) / metal::abs(level);
    const auto single = [&] {
        const float buried = -metal::dot(pole, frame * local) / level - steepness * reach;
        return Facet{{buried, -at.differential(pole) / level}, metal::saturate(1.0F - steepness * steepness / (limit * limit))};
    };
    const auto many = [&] {
        const float variance = 0.25F * limit * limit;
        const float2 drift = limit * (draw.xy - 0.5F) / metal::sqrt(population);
        const float seen = 0.5F * (1.0F - metal::rsqrt(1.0F + limit * limit));
        const float2 slope = drift.x * float2(at.dx.x, at.dy.x) + drift.y * float2(at.dx.y, at.dy.y);
        return Facet{{0.0F, slope, metal::float2x2(0.0F), 0.0F, variance * (1.0F - 1.0F / population)}, metal::saturate(seen + metal::sqrt(seen / population) * (draw.z - 0.5F))};
    };
    return population > 1.0F ? many() : single();
}

static inline auto ridged(const material_dendrite dendrite, const material_crystal_phase habit, const Crystallite crystal, const Surface_location at) -> Dendrite_ridge {
    const float3 outward = safe_normalize(metal::cross(at.dx, at.dy));
    const float3 pole = crystal.frame[2];
    const float lying = crystal.population > 1.0F ? 0.5F : metal::abs(metal::dot(pole, outward));
    const float2 arm = bearing(crystal.arm);
    const float2 beside(-arm.y, arm.x);
    const float side = metal::copysign(1.0F, metal::dot(crystal.local.xy, beside));
    const float2 turn = habit.arms > 0.0F ? bearing(math_tau / habit.arms) : float2(1.0F, 0.0F);
    const float3 branch_axis(side * turn.y * arm - turn.x * beside, 0.0F);
    const float reach = 4.0F * dendrite.ridge;
    const float4 noise = dendrite.wander > 0.0F ? gradient_noise_slope(at.point / reach, crystal.key) * noise_visibility(at.footprint() / reach) : float4(0.0F);
    const Dual<3> bend = Dual<3>(noise.w, noise.xyz / reach) * dendrite.wander;
    const Lamella ridge = crystal.lamella(branch_axis, dendrite.ridge, 0.6F, bend, at);
    const Lamella step = crystal.lamella(float3(0.0F, 0.0F, 1.0F), dendrite.ridge, 0.6F, bend, at);
    const float2 steep(dendrite.relief * lying * lying, dendrite.terrace);
    const Dual<2> valley = exp(min(along(crystal.edge, at), 0.0F) * (1.0F / dendrite.groove_width)) * (-dendrite.groove / crystal.population);
    const Dual<2> relief = ridge.contact * (steep.x * ridge.resolved) + step.place * (dendrite.ridge * steep.y * step.resolved) + valley;
    const float2 hidden = 1.0F - float2(ridge.resolved, step.resolved);
    const float upright = 1.0F - lying * lying;
    const float lost = hidden.x * steep.x * steep.x + hidden.y * steep.y * steep.y * upright;
    const float3 across = metal::mix(crystal.frame * branch_axis, pole - metal::dot(pole, outward) * outward, upright);
    return {Dual<2>(relief.value, relief.slope, relief.curvature, relief.variance, relief.slope_variance + lost * metal::length_squared(at.dx)), safe_normalize(at.differential(across)) / metal::sqrt(crystal.population), upright};
}

#endif
