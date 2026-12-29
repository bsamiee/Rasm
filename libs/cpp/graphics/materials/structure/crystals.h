#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"
#include "layering.h"

#ifdef __METAL_VERSION__
#include "constituents.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/breakage/fractures.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "roughness.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_crystal_phases = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_crystal_habit {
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
#ifdef __METAL_VERSION__
    MEANING("Angle from an arm to the valley beside it") auto half_angle() const -> float { return M_PI_F / metal::max(arms, branching > 0.0F ? 3.0F : 2.0F); }

    MEANING("Ways out along the nearest of so many arms and off it toward the place") static auto arm(const float count, const float2 at) -> metal::float2x2 {
        const float turn = math_tau / count;
        const float2 along = bearing(turn * metal::rint(metal::precise::atan2(at.y, at.x) / turn));
        const float2 side(-along.y, along.x);
        return metal::float2x2(along, metal::copysign(1.0F, metal::dot(at, side)) * side);
    }
#endif
} material_crystal_habit;

typedef struct SUBJECT(pattern) material_crystal_population {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share occupied by these crystals before enrichment");
    float affinity PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Change of the logarithm of its share per unit of enrichment");
} material_crystal_population;

typedef struct SUBJECT(pattern) material_crystal_phase {
    material_crystal_habit habit;
    material_crystal_population population;
    uint32_t overgrowth PARAMETER(parameter_unit_one, 0, material_crystal_phases - 1, "Phase forming the mantle");
    uint32_t generation PARAMETER(parameter_unit_one, 0, material_crystal_phases - 1, "Order of growth, phases of one generation competing for the same nuclei and earlier ones keeping their shape");
#ifdef __METAL_VERSION__
    auto share() const -> float { return habit.size > 0.0F ? population.share : 0.0F; }
#endif
} material_crystal_phase;

typedef struct SUBJECT(pattern) material_crystals {
    material_attitude attitude MEANING("Direction tabular crystals lie along, their pole square to it");
    float domain PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of a patch whose crystals share their enrichment and their fabric, 0 for one patch") USUAL(0.01F, 0.1F);
    float clustering PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of the enrichment between patches");
    float swing PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn of the fabric from patch to patch");
    float merging PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth over which two crystals show through each other where they meet") USUAL(0.0F, 0.0003F);
    uint32_t confluent PARAMETER(parameter_unit_one, 0, 1, "Last generation growing until its crystals meet at 1, or stopping at its size at 0");
    uint32_t seed SEED("Draw of the block");
#ifdef __METAL_VERSION__
    auto setting() const -> struct Crystal_setting;
#endif
} material_crystals;

typedef struct SUBJECT(pattern) material_grain {
    float size PARAMETER(parameter_unit_meter, 0.000001F, 0.1F, "Median width of a crystal across the pole of the undeformed layers, crystals growing anew after the folds") USUAL(0.0001F, 0.003F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of that width, 0 for crystals of one size") USUAL(0.0F, 0.6F);
    float elongation PARAMETER(parameter_unit_one, 0.05F, 50.0F, "Length of a crystal along that pole over its width");
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Wander of a border over the width of the crystal, straight at 0 and sutured toward 1") USUAL(0.0F, 0.5F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of tone between crystals of one mineral");
    float polish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of roughness between crystals, each taking the abrasive by the way it lies");
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Spread of height between crystals");
#ifdef __METAL_VERSION__
    auto operator()(const struct Strata_point& at, const uint field) const -> struct Grain_sample;
#endif
} material_grain;

typedef struct SUBJECT(pattern) material_dendrite {
    float ridge PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance between the ridges side branches leave, and between the planes that step a tilted crystal") USUAL(0.0001F, 0.001F);
    float relief PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Slope of the ridges on a crystal lying flat") USUAL(0.0F, 0.1F);
    float terrace PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Slope of the steps on a crystal standing upright") USUAL(0.05F, 0.5F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Bend of a ridge over the distance between ridges");
} material_dendrite;

#ifdef __METAL_VERSION__

struct Crystal_setting {
    float3 pole;
    Dual<3> enrichment = 0.0F;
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
    metal::float3x3 frame = metal::float3x3(1.0F);
    float3 local = 0.0F;
    float3 active;
    Dual<3> arrival;
    Dual<3> edge;
    float4 draw;
    float reach MEANING("Farthest it can grow, 0 for a crowd of them too fine for the pixel") = 0.0F;
    float population MEANING("Crystals it stands for") = 1.0F;
    uint phase;
    uint key;

    auto along_axis(const float3 axis) const -> Dual<3> { return {metal::dot(local, axis), (frame * axis) * active}; }

    MEANING("Mean of the crystals it stands for, straying from that of all the less the more they are") auto sampled(const Dual<3>& mean, const float rank) const -> Dual<3> {
        const auto held = max(mean, FLT_EPSILON);
        const auto rate = min(sqrt(log(1.0F + (1.0F - mean) / (held * population))), -log(held) / triangular_reach);
        const float half_reach = 0.5F * triangular_reach * rate.value;
        const float excess = half_reach > 0x1p-6F ? triangular_reach * (1.0F / metal::precise::tanh(half_reach) - 1.0F / half_reach) : rate.value;
        const float sample = log_triangular(rate.value, rank);
        return min(mean * rate.mapped(sample, sample * (triangular_draw(rank) - excess)), 1.0F);
    }

    auto walls(const Lattice<1> cell, const float variation) const -> float4 {
        const uint4 row = cell.row<false>(int2(-1, 0), key);
        return float4(-1.0F, 0.0F, 1.0F, 2.0F) - cell.local.x + variation * (unit_draws(cell_word(row, 0)) - 0.5F);
    }

    auto lamella(const float3 axis, const float pitch, const float variation, const Dual<3>& bend, const Surface_location& at) const -> Lamella;

    auto facet(const float3 axis, const float limit, const Surface_location& at) const -> Facet;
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
};

template <int Rank, uint Phases, typename Source>
struct Crystal_growth {
    material_crystals crystals;
    Source phases;
    Surface_location at;
    Crystal_setting setting;
    Dual<3> richness = setting.enrichment.without_unresolved_variance();
    float pixel = at.footprint();

    template <typename State, typename Visit>
    [[gnu::always_inline]] auto operator()(const State ground, const Visit visit) const -> State {
        constexpr float outline_exponent = 0.75F;
        constexpr uint outline_octaves = 5U;
        constexpr float outline_deviation = 0.5F;
        constexpr uint outline_stream = 16U;
        constexpr uint crowds = 4U;

        struct Progress {
            State state;
            Dual<2> open = 1.0F;
            float left = 1.0F;
            Generation generation = {};
            Dual_vector<3, 3> strayed = {};
            Ranking<4U> arrivals = {};
        };

        const uint count = fold(Steps<Phases>(), 0U, [&](const uint index, const uint last) { return phases(index).share() > 0.0F ? index + 1U : last; });
        const auto stream_of = [&](const Generation& generation) { return branch(crystals.seed, outline_stream + generation.first); };

        const auto nucleating = [&](const uint first, const Progress& before) __attribute__((always_inline)) {
            const Generation next = generation(first, count, before.left);
            const auto outline = [&]() __attribute__((always_inline)) {
                const auto domain = placed(at);
                const auto sides = at.tile();
                const uint stream = stream_of(next);
                return Dual_vector<3, 3>::made([&](const int axis) __attribute__((always_inline)) {
                    return rough_volume<outline_octaves>(domain, sides, patch_wavelength * next.finest, outline_exponent, branch(stream, uint(axis))).without_unresolved_variance() * outline_deviation;
                });
            };
            const auto strayed = next.apart * next.raggedness > 0.0F ? outline() : Dual_vector<3, 3>{};
            return with<&Progress::generation, &Progress::strayed, &Progress::arrivals>(before, next, strayed, Ranking<4U>{});
        };

        const auto shaded = [&](const Progress& before) __attribute__((always_inline)) {
            const Generation& generation = before.generation;
            const float inverse = 1.0F / metal::max(1.0F - generation.apart, FLT_EPSILON);
            const bool arrived = before.arrivals.order(0U) < INFINITY;
            const bool paired = before.arrivals.order(1U) < INFINITY;
            const auto described = [&](const uint rank) __attribute__((always_inline)) -> Crystallite {
                return by_reference([&]() __attribute__((always_inline)) -> Crystallite {
                    const uint place = before.arrivals.visit(rank);
                    const uint phase = place / corners;
                    const Species kind = species(generation, phase);
                    const Lattice<3> cells = lattice(kind.cell);
                    const Site site = sited(kind, cells, corner(cells, place % corners));
                    const Nucleus nucleus = nucleated(kind, site);
                    return Crystallite{
                        .frame = nucleus.frame,
                        .local = -site.offset * nucleus.frame,
                        .active = active,
                        .arrival = arrival(kind, site, nucleus, before.strayed),
                        .draw = nucleus.draw,
                        .reach = window * metal::sqrt(float(Rank)) * kind.cell,
                        .phase = phase,
                        .key = nucleus.key
                    };
                });
            };
            const Crystallite first = arrived ? described(0U) : Crystallite{};
            const Crystallite second = paired ? described(1U) : Crystallite{};
            const Dual<3> outline = generation.confluent ? Dual<3>(-FLT_MAX) : distance(first.arrival - 1.0F);
            const Dual<3> meeting = paired ? distance(first.arrival - second.arrival) : Dual<3>(-FLT_MAX);
            const auto bounded = [&] { return generation.confluent ? Dual<2>(1.0F) : shape_coverage(along(outline, at), crystals.merging); };
            const auto outrun = [&]() __attribute__((always_inline)) {
                return generation.hidden > 0.0F ? exp(powr(max(along(first.arrival, at), FLT_EPSILON), float(Rank)) * -generation.hidden) : Dual<2>(1.0F);
            };
            const Dual<2> covered = arrived ? before.open * bounded() * outrun() : Dual<2>(0.0F);
            const Dual<2> nearer = paired ? shape_coverage(along(meeting, at), crystals.merging) : Dual<2>(1.0F);
            const metal::array<Dual<2>, 2> parts{{covered * nearer * (arrived ? drawn(phases(first.phase)) : 0.0F), covered * (1.0F - nearer) * (paired ? drawn(phases(second.phase)) : 0.0F)}};
            const Dual<2> bared =
                generation.confluent || generation.last < count || before.open.value < 1.0F ? Dual<2>() : max((1.0F - parts[0] - parts[1]) * ((1.0F - generation.covering) * inverse), 0.0F);

            const auto laid = [&](const Progress& held, const Crystallite& crystal, const Dual<2> share) __attribute__((always_inline)) -> Progress {
                return by_reference([&]() __attribute__((always_inline)) -> Progress {
                    const Dual<2> weight = min(share, held.open);
                    const Dual<2> kept = 1.0F - held.open + bared;
                    const auto visited = [&]() __attribute__((always_inline)) {
                        return with<&Progress::state, &Progress::open>(held, visit(held.state, crystal, kept.value > 0.0F ? weight / (kept + weight) : Dual<2>(1.0F)), held.open - weight);
                    };
                    return weight.value > 0.0F ? visited() : held;
                });
            };

            const auto distinct = [&](const uint place, const Progress& held) __attribute__((always_inline)) {
                const bool leading = place == 0U;
                const Dual<2> part = parts[place];
                const auto entered = [&]() __attribute__((always_inline)) {
                    const Dual<3> outward = max(outline, leading ? meeting : -meeting);
                    const Crystallite whole = with<&Crystallite::edge>(leading ? first : second, outward);
                    const material_crystal_phase phase = phases(whole.phase);
                    const float mantle = 2.0F * phase.habit.mantle * whole.draw.w;
                    const auto mantled = [&]() __attribute__((always_inline)) {
                        const Dual<3> rim = distance(whole.arrival - (1.0F - mantle));
                        const Dual<2> core = shape_coverage(along(rim, at));
                        const uint grown_as = metal::min(phase.overgrowth, Phases - 1U);
                        const Crystallite crust =
                            with<&Crystallite::edge, &Crystallite::draw, &Crystallite::phase, &Crystallite::key>(whole, max(outward, -rim), whole.draw.wzyx, grown_as, branch(whole.key, grown_as));
                        return laid(laid(held, with<&Crystallite::edge>(whole, max(outward, rim)), part * core), crust, part * (1.0F - core));
                    };
                    return mantle > 0.0F ? mantled() : laid(held, whole, part);
                };
                return part.value > 0.0F ? entered() : held;
            };

            const Progress apart = fold(Steps<2U>(generation.apart > 0.0F ? 2U : 0U), before, distinct);
            const auto crowded = [&](const uint offset, const Progress& held) __attribute__((always_inline)) {
                const uint index = generation.first + offset;
                const material_crystal_phase phase = phases(index);
                const uint stream = branch(stream_of(generation), crowds + offset);
                const float size = phase.habit.size;
                const float population = grain_population(at, size);
                const float level = Phases > 1U ? grain_deviation(at, size, 0.0F, 0.0F, stream).value * metal::sqrt(population) : 0.0F;
                const float rank = metal::clamp(normal_survival(-level), FLT_EPSILON, 1.0F - FLT_EPSILON);
                const float left = generation.covering * (1.0F - drawn(phase)) * inverse;
                const auto mean = min(1.0F, left * phase.share() / generation.share * enriched(phase.population.affinity, richness) / generation.richness);
                const Crystallite crowd{
                    .active = active,
                    .arrival = Dual<3>(M_SQRT1_2_F),
                    .edge = Dual<3>(-0.5F * phase.habit.size),
                    .draw = float4(rank, rank, 0.5F, 0.5F),
                    .population = population,
                    .phase = index,
                    .key = stream
                };
                return laid(held, crowd, generation.confluent && index + 1U == generation.fine ? held.open : apart.open * along(crowd.sampled(mean, crowd.draw.y), at));
            };
            const Progress shared = fold(Steps<Phases>(generation.fine - generation.first), apart, crowded);
            return with<&Progress::open, &Progress::left>(shared, generation.confluent ? Dual<2>(0.0F) : shared.open, before.left * (1.0F - generation.covering));
        };

        return fold(
            Steps<Phases>(count),
            Progress{.state = ground},
            [&](const uint index, const Progress& held) __attribute__((always_inline)) {
                const Progress grouped = index == held.generation.last ? nucleating(index, held) : held;
                const Progress met = drawn(phases(index)) > 0.0F ? with<&Progress::arrivals>(grouped, searched(grouped.generation, index, grouped.strayed, grouped.arrivals)) : grouped;
                return index + 1U == met.generation.last && met.generation.covering > 0.0F ? shaded(met) : met;
            },
            [&](const Progress& held) { return held.open.value > least_share; })
            .state;
    }

private:
    static constexpr constant float window MEANING("Cells a crystal can reach") = 1.5F;
    static constexpr constant float power = 1.0F / float(Rank);
    static constexpr constant float ball = Rank == 3 ? 4.0F / 3.0F * M_PI_F : M_PI_F;
    static constexpr constant float3 active = float3(1.0F, 1.0F, float(Rank == 3));
    static constexpr constant uint corners = 1U << uint(2 * Rank);

    struct Generation {
        Dual<3> richness = 0.0F;
        float share = 0.0F;
        float finest = INFINITY;
        float covering = 0.0F;
        float raggedness = 0.0F;
        float apart MEANING("Share of the area in crystals drawn one by one") = 0.0F;
        float hidden MEANING("Volume the phases too fine to draw grow to in one unit of time, were nothing in their way") = 0.0F;
        uint first = 0U;
        uint last = 0U;
        uint fine MEANING("One past the last phase too fine to draw every crystal of") = 0U;
        bool confluent = false;
    };

    struct Species {
        material_crystal_habit habit;
        float affinity;
        float cell;
        float radius;
        float extent;
        Dual<3> swell;
        float even;
        uint field;
    };

    struct Site {
        uint4 words;
        float3 place;
        float3 offset;
        Dual<3> feed;
        float size;
        float birth;
    };

    struct Nucleus {
        metal::float3x3 frame;
        float4 draw;
        float radius;
        uint key;
    };

    // --- [NUCLEATION]

    template <typename T>
    static auto enriched(const float affinity, const T richness) -> T {
        using metal::exp;
        using metal::max;
        using metal::min;
        constexpr float steepest = 64.0F;
        return exp(min(max(affinity * richness, -steepest), steepest));
    }

    auto clustered(const float standard) const -> float { return float(crystals.domain > 0.0F) * crystals.clustering * standard; }

    MEANING("Share of the crystals of a phase drawn one by one, by their own size on the picture") auto drawn(const material_crystal_phase phase) const -> float {
        return phase.share() > 0.0F ? frequency_clamp(pixel / phase.habit.size) : 0.0F;
    }

    [[gnu::always_inline]] auto generation(const uint first, const uint count, const float left) const -> Generation {
        constexpr float densest = 0.9F;
        const uint order = phases(first).generation;
        const Generation kin = fold(
            Steps<Phases>(count - first),
            Generation{.first = first, .last = first, .fine = first},
            [&](const uint, const Generation& held) __attribute__((always_inline)) {
                const material_crystal_phase phase = phases(held.last);
                const float share = phase.share();
                const float single = drawn(phase);
                const auto weight = share * enriched(phase.population.affinity, richness);
                return Generation{
                    .richness = held.richness + weight,
                    .share = held.share + share,
                    .finest = share > 0.0F ? metal::min(held.finest, phase.habit.size) : held.finest,
                    .raggedness = metal::max(held.raggedness, phase.habit.raggedness),
                    .apart = held.apart + single * weight.value,
                    .hidden = held.hidden + float(single <= 0.0F) * weight.value,
                    .first = first,
                    .last = held.last + 1U,
                    .fine = share > 0.0F && single < 1.0F ? held.last + 1U : held.fine
                };
            },
            [&](const Generation& held) { return phases(held.last).generation == order; });
        const bool confluent = kin.last == count && crystals.confluent != 0U;
        const float covering = confluent ? float(kin.share > 0.0F) : metal::min(kin.share / left, densest);
        const auto mean = confluent && kin.share > 0.0F ? kin.richness / kin.share : Dual<3>(1.0F);
        const float each = safe_div(1.0F, kin.share * mean.value);
        return with<&Generation::covering, &Generation::apart, &Generation::hidden, &Generation::richness, &Generation::confluent>(
            kin, covering, covering * each * kin.apart, each * kin.hidden * (confluent ? 1.0F : -log1p(-covering)), mean, confluent);
    }

    [[gnu::always_inline]] auto species(const Generation& generation, const uint index) const -> Species {
        return by_reference([&]() __attribute__((always_inline)) -> Species {
            constexpr float order = float(Rank) + 1.0F;
            constexpr float chamfered = Rank == 3 ? 20.0F / 3.0F : 4.0F;
            const material_crystal_phase phase = phases(index);
            const material_crystal_habit habit = phase.habit;
            const float half_size = 0.5F * habit.size;

            const auto valley_of = [&] {
                const float2 valley = bearing(habit.half_angle());
                return float2(metal::max(valley.x + (habit.branching > 0.0F ? valley.y / valley.x : habit.lag) * valley.y, FLT_EPSILON), valley.y);
            };
            const float2 valley = habit.arms > 0.0F ? valley_of() : float2(1.0F);
            const float plan = habit.arms > 0.0F ? habit.arms * valley.y / valley.x : M_PI_F;
            const float slender = habit.width * (Rank == 3 ? habit.thickness : 1.0F);
            const float2 unit = metal::powr(float2(M_PI_F / plan, ball / chamfered) / slender, power);

            const float grown = safe_div(1.0F - metal::powr(1.0F - habit.nucleation, order), order * habit.nucleation, 1.0F);
            const float volume = ball * metal::powr(half_size, float(Rank)) * grown * log_triangular_mean(float(Rank) * habit.spread);

            const float deviation = clustered(phase.population.affinity);
            const float even = log_triangular_mean(deviation);
            const auto separate = [&] {
                const float met = -log1p(-generation.covering);
                return met * exprel(met * (log_triangular_mean(2.0F * deviation) / (even * even) - 1.0F));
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
        });
    }

    auto lattice(const float cell) const -> Lattice<3> { return lattice_at(at.point * active / cell); }

    static auto corner(const Lattice<3> cells, const uint index) -> float3 {
        constexpr uint3 axes(0U, 1U, 2U);
        const float3 near = metal::select(float3(-1.0F), float3(1.0F), cells.local > 0.5F);
        const float3 step = float3((uint3(index) >> axes) & 1U) * active;
        const float3 ring = float3((uint3(index) >> (axes + uint(Rank))) & 1U) * active;
        return near * (step + ring * (2.0F * step - 1.0F));
    }

    [[gnu::always_inline]] static auto sited(const Species& kind, const Lattice<3> cells, const float3 corner) -> Site {
        const int3 address = cells.neighbor(int3(corner));
        const uint4 words = hashed(address, kind.field);
        const float4 draw = unit_draws(words);
        const float3 stands = draw.xyz * active;
        const float3 away = corner + stands - cells.local;
        const float3 far = away / window;
        const auto feed = [&](const int axis) __attribute__((always_inline)) {
            const auto distance = Dual<3>::variable(far[axis], axis).mapped(far[axis], -active[axis] / (window * kind.cell));
            return max(1.0F - squared(squared(distance)), FLT_EPSILON);
        };
        return {words, (float3(address) + stands) * kind.cell, away * kind.cell, feed(0) * feed(1) * feed(2), triangular_draw(unit_draws(words << 16U).w), kind.habit.nucleation * draw.w};
    }

    [[gnu::always_inline]] auto nucleated(const Species& kind, const Site& site) const -> Nucleus {
        return by_reference([&]() __attribute__((always_inline)) -> Nucleus {
            constexpr float overlap = 0.75F;
            constexpr uint spare_bits = 0x1FFU;
            const auto patched = [&] { return unit_draws(int4(int3(metal::floor(site.place / crystals.domain + overlap * float3(site.words.xyz & spare_bits) * 0x1p-9F)), 0), crystals.seed); };
            const bool patchy = crystals.domain > 0.0F;
            const float4 mood = patchy ? patched() : float4(0.5F, 0.0F, 0.0F, 0.0F);
            const auto gathered = [&] { return metal::powr(enriched(kind.affinity, clustered(triangular_draw(mood.x))) / kind.even, power); };
            const uint4 words = pcg(site.words);
            const float swinging = mood.z * (1.0F - metal::cos(crystals.swing));
            const auto swung = [&](const float3 pole) { return swinging > 0.0F ? graphics::shading::basis(pole) * graphics::shading::cap_direction(bearing(math_tau * mood.y), swinging) : pole; };
            const float4 turn = unit_draws(words << 16U);
            const float3 free = graphics::shading::cap_direction(bearing(math_tau * turn.x), 2.0F * turn.y);
            const float3 upright = swung(metal::any(setting.upright != 0.0F) ? setting.upright : setting.pole);
            const metal::float3x3 level =
                graphics::shading::basis(metal::mix(metal::copysign(1.0F, metal::dot(free, upright)) * free, swung(setting.pole), kind.habit.alignment), float3(1.0F, 0.0F, 0.0F));
            const float2 spin = bearing(math_tau * turn.z * (1.0F - kind.habit.alignment));
            return {
                metal::float3x3(level[0] * spin.x + level[1] * spin.y, level[1] * spin.x - level[0] * spin.y, level[2]),
                unit_draws(words),
                kind.radius * metal::exp(kind.habit.spread * site.size) * (patchy ? gathered() : 1.0F),
                words.x ^ site.words.w
            };
        });
    }

    // --- [IMPINGEMENT]

    template <typename Point, typename Width>
    [[gnu::always_inline]] static auto front(const material_crystal_habit habit, const Point& local, const Width width) {
        using metal::abs;
        using metal::dot;
        using metal::length;
        using metal::mix;
        const auto point = local * (1.0F / float3(1.0F, habit.width, habit.thickness));
        const auto starred = [&]() __attribute__((always_inline)) {
            const auto axes = habit.arm(habit.arms, float2(primal(point[0]), primal(point[1])));
            const auto along = dot(point, float3(axes[0], 0.0F));
            const auto side = dot(point, float3(axes[1], 0.0F));
            const auto branched = [&]() __attribute__((always_inline)) {
                const float2 fork = bearing(2.0F * habit.half_angle());
                const auto level = (along - side * (fork.x / fork.y)) / habit.branching;
                const auto gap = abs(level - metal::rint(primal(level)));
                const auto seen = frequency_clamp(width / habit.branching);
                return along + side * ((1.0F - fork.x) / fork.y) + (habit.lag * fork.y * habit.branching) * mix(0.25F, gap, seen);
            };
            return ::length(habit.branching > 0.0F ? branched() : along + habit.lag * side, point[2]);
        };
        const auto x = abs(point[0]);
        const auto y = abs(point[1]);
        const auto z = abs(point[2]);
        const auto chamfer = max(max(x, y), max(z, 0.5F * (x + y + z)));
        return mix(habit.arms > 0.0F ? starred() : length(point), chamfer, habit.faceting);
    }

    template <typename Stray>
    [[gnu::always_inline]] auto arrival(const Species& kind, const Site& site, const Nucleus& nucleus, const Stray& strayed) const {
        const float amplitude = kind.habit.raggedness * kind.habit.size;
        if constexpr (metal::is_same_v<metal::remove_addrspace_t<Stray>, float3>) {
            const float size = nucleus.radius * kind.swell.value;
            return site.birth + front(kind.habit, ((-site.offset * active + amplitude * strayed) * nucleus.frame) * (1.0F / size), pixel / size) / site.feed.value;
        } else {
            return by_reference([&]() __attribute__((always_inline)) -> Dual<3> {
                const auto size = nucleus.radius * kind.swell;
                const auto offset = Dual_vector<3, 3>::made([&](const int axis) { return Dual<3>::variable(-site.offset[axis], axis) * active[axis] + amplitude * strayed[axis]; });
                return site.birth + front(kind.habit, metal::transpose(nucleus.frame) * offset * (1.0F / size), pixel / size) / site.feed;
            });
        }
    }

    static auto distance(const Dual<3> difference) -> Dual<3> {
        const auto rate = length(gradient(difference));
        return rate.value > 0.0F ? difference / rate : Dual<3>(metal::sign(difference.value) * FLT_MAX);
    }

    [[gnu::always_inline]] auto searched(const Generation& generation, const uint phase, const Dual_vector<3, 3>& strayed, const Ranking<4U> held) const -> Ranking<4U> {
        const Species kind = species(generation, phase);
        const float limit = generation.confluent ? INFINITY : 1.0F;
        const Lattice<3> cells = lattice(kind.cell);
        const float3 wander = strayed.value();
        const float slack = metal::length(wander) * kind.habit.raggedness * kind.habit.size + 0.5F * metal::length(float2(pixel, crystals.merging));
        const float richest = clustered(metal::copysign(triangular_reach, kind.affinity));
        const float reach = kind.radius * kind.swell.value * kind.extent * metal::powr(enriched(kind.affinity, richest) / kind.even, power);
        const float longest = reach * metal::exp(kind.habit.spread * triangular_reach);
        return fold(Steps<corners>(), held, [&](const uint index, const Ranking<4U> best) {
            const float3 cell = corner(cells, index);
            const float3 gap = metal::max(metal::max(cell - cells.local, cells.local - cell - 1.0F), 0.0F) * active;
            const float3 near = gap / window;
            const float3 feed = metal::max(1.0F - near * near * near * near, FLT_EPSILON);
            const float latest = metal::min(best.order(1U), limit);
            const auto entered = [&] {
                const Site site = sited(kind, cells, cell);
                const bool reaching = metal::length(site.offset) - slack < (latest - site.birth) * reach * metal::exp(kind.habit.spread * site.size) * site.feed.value;
                return reaching ? best.met(arrival(kind, site, nucleated(kind, site), wander), phase * corners + index) : best;
            };
            return metal::length(gap) * kind.cell - slack < latest * longest * (feed.x * feed.y * feed.z) ? entered() : best;
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GROWTH]

[[gnu::always_inline]] inline auto material_crystals::setting() const -> Crystal_setting { return {attitude()[0]}; }

template <int Rank, uint Phases, typename Source, typename State, typename Visit>
[[gnu::always_inline]] static inline auto grown(
    const material_crystals& crystals, const Source phases, const Surface_location& at, const Crystal_setting& setting, const State ground, const Visit visit) -> State {
    return Crystal_growth<Rank, Phases, Source>{crystals, phases, at, setting}(ground, visit);
}

// --- [EQUAL_GRAINS]

[[gnu::always_inline]] inline auto material_grain::operator()(const Strata_point& at, const uint field) const -> Grain_sample {
    return by_reference([&]() __attribute__((always_inline)) -> Grain_sample {
        constexpr float bevel = 2.0F * (0.5F + level_samples.y / 3.0F) / level_samples.x;
        const float3 stretch(1.0F, safe_div(1.0F, elongation, 1.0F), 1.0F);
        const Surface_location flat = at.location() * stretch;
        const metal::float3x3 axes = at.axes();
        const material_crystals growth{.confluent = 1U, .seed = field};
        const material_crystal_phase phase{.habit = {.size = size, .spread = spread, .width = 1.0F, .thickness = 1.0F, .raggedness = raggedness}, .population = {.share = 1.0F}};
        const Surface_location stock{float3(0.0F), at.pixel[0], at.pixel[1]};
        const Grain_sample unseen{.own = 0.5F, .other = 0.5F, .step = size > 0.0F ? relief : 0.0F, .steepness = stock.unresolved_slopes(safe_div(bevel, size * size)).slope_covariance};
        const auto met = [&](const Grain_sample& held, const Crystallite& crystal, const Dual<2> share) __attribute__((always_inline)) {
            const auto entered = [&]() __attribute__((always_inline)) {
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
            return crystal.reach <= 0.0F ? with<&Grain_sample::seen>(held, held.seen * (1.0F - share.value))
                   : held.seen > 0.0F    ? with<&Grain_sample::other, &Grain_sample::beyond>(held, crystal.draw, share)
                                         : entered();
        };
        return size > 0.0F ? grown<3, 1U>(growth, [&](const uint) { return phase; }, flat, growth.setting(), unseen, met) : unseen;
    });
}

static inline auto grained(const material_grain grain, const Grain_sample& lump, const material_constituent& body) -> material_constituent {
    const auto varied = [&](const int lane) { return lump.mean([lane](const float4 draw) { return 2.0F * draw[lane] - 1.0F; }).value; };
    return with<&material_constituent::color, &material_constituent::roughness>(
        body, packed_float3(metal::saturate(float3(body.solved().color) * (1.0F + grain.shade * varied(1)))), metal::saturate(body.roughness + grain.polish * varied(3)));
}

// --- [INTERIOR]

inline auto Crystallite::lamella(const float3 axis, const float pitch, const float variation, const Dual<3>& bend, const Surface_location& at) const -> Lamella {
    const Dual<3> level = along_axis(axis) * (1.0F / pitch) + bend;
    const Lattice<1> cell = lattice_at(level.value);
    const float4 edges = walls(cell, variation);
    const int offset = int(edges.z <= 0.0F) - int(edges.y > 0.0F);
    const float2 pair = offset < 0 ? edges.xy : offset > 0 ? edges.zw : edges.yz;
    const Dual<3> above = level.mapped(-pair.x, 1.0F);
    const Dual<3> below = level.mapped(pair.y, -1.0F);
    const auto rate = level.resolved_span();
    return {
        cell.neighbor(int2(offset, 0)).x,
        along(above * (1.0F / metal::max(pair.y - pair.x, FLT_EPSILON)), at),
        along(safe_div(min(above, below), rate), at),
        frequency_clamp(at.footprint() * rate.value) / population
    };
}

inline auto Crystallite::facet(const float3 axis, const float limit, const Surface_location& at) const -> Facet {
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
        return Facet{at.unresolved_slopes((2.0F / 3.0F) * excess), sampled(excess / (secant + 1.0F), draw.z).value};
    };
    return reach > 0.0F ? single() : many();
}

static inline auto ridged(const material_dendrite dendrite, const material_crystal_habit habit, const Crystallite& crystal, const Surface_location& at) -> Dendrite_ridge {
    constexpr float variation = 0.6F;
    constexpr float bend_length = 4.0F;
    const bool distinct = crystal.reach > 0.0F;
    const float3 outward = at.normal();
    const float3 pole = crystal.frame[2];
    const float facing = metal::dot(pole, outward);
    const float lying = distinct ? facing * facing : 1.0F / 3.0F;
    const auto feathered = [&] {
        const float2 aspect(1.0F, habit.width);
        const auto axes = habit.arm(habit.arms, crystal.local.xy / aspect);
        const float2 fork = bearing(2.0F * habit.half_angle());
        return safe_normalize((axes * float2(fork.y, -fork.x)) / aspect);
    };
    const float3 branch_axis(distinct && habit.arms > 0.0F ? feathered() : bearing(math_tau * crystal.draw.x), 0.0F);
    const float2 steep(dendrite.relief * lying, dendrite.terrace * (1.0F - lying));
    constexpr float ridge_mean = 0.25F * (1.0F + variation * variation / 6.0F);
    constexpr float2 gaps(1.0F - variation, 1.0F + variation);
    const float terrace_power = metal::dot(gaps, metal::log(gaps)) / (variation * variation);
    const auto combed = [&] {
        const Dual<3> bend = dendrite.wander > 0.0F ? perlin_noise(crystal.key).scaled(1.0F / (bend_length * dendrite.ridge))(at) * dendrite.wander : Dual<3>(0.0F);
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
            return across.mapped(dendrite.ridge * metal::mix(mean, sample.x, seen), slope, seen * sample.w / dendrite.ridge) + unresolved_slopes(across, lost);
        };
        const Dual<2> branch = steep.x > 0.0F ? profile(branch_axis, false) * steep.x : Dual<2>();
        return steep.y > 0.0F ? branch + profile(float3(0.0F, 0.0F, 1.0F), true) * steep.y : branch;
    };
    const auto crowded = [&] {
        const float power = (6.0F * dendrite.relief * dendrite.relief + 16.0F * terrace_power * dendrite.terrace * dendrite.terrace) / 35.0F;
        return dendrite.ridge * (ridge_mean * steep.x + 0.5F * steep.y) + at.unresolved_slopes(power);
    };
    const Dual<2> ridges = dendrite.ridge > 0.0F ? (distinct ? combed() : crowded()) : Dual<2>();
    const float2 across = safe_normalize((metal::mix(crystal.frame * branch_axis, pole - facing * outward, 1.0F - lying) * surface_axes(at)).xy);
    const float2 grain = distinct ? float2(across.y * across.y - across.x * across.x, -2.0F * across.x * across.y) : float2(0.0F);
    return {ridges, grain};
}

#endif
