#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "placement.h"
#ifdef __METAL_VERSION__
#include "coverage.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/sequences.h"
#include "noise.h"
#include "repeats.h"
#include "sample.h"
#include "site.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum {
    metal_scatter_levels = 16,
    metal_scatter_layers = 16,
    metal_scatter_strata = (metal_scatter_levels + 1) * metal_scatter_layers,
    metal_scatter_cells = 64,
    metal_scatter_visits = 256,
    metal_population_budget = 4096,
    metal_cluster_knots = 16
};

typedef struct metal_attitude_parameters {
    packed_float3 turn MEANING("Heading in the plane, tilt out of it and spin about the element's own axis, in radians");
    packed_float3 spread MEANING("Farthest an element departs from each angle to either side, in radians");
    packed_float3 rate MEANING("Fastest tumble about each axis, in radians a second");
} metal_attitude_parameters;

typedef struct metal_scatter_parameters {
    metal_varying_parameters density MEANING("Share of cells that hold an element. Few elements over fine cells fall at random, a full lattice is even");
    metal_varying_parameters size MEANING("Radius a draw of 1 takes, in the units of the field");
    metal_varying_parameters gain MEANING("Light or weight a draw of 1 takes");
    metal_varying_parameters attractor MEANING("Field from 0 to 1 that pulls elements up its slope");
    metal_distribution_parameters size_spread MEANING("Law of radii");
    metal_distribution_parameters gain_spread MEANING("Law of light or weight");
    metal_table_texture sites MEANING("Periodic tile of relaxed offsets and ranks in place of hashed ones");
    metal_table_texture stream MEANING("Directions elements align to, over the frame");
    metal_attitude_parameters attitude;
    packed_float4 ranks MEANING("Correlation of size, gain, tint and phase with rank, from -1 to 1. Wider cells hold the rarer ranks");
    metal_seed_parameters seed;
    packed_float2 variation MEANING("Stops of radius and of gain an element departs by, whatever its rank");
    packed_float2 travel MEANING("Distance the field has moved");
    packed_float2 fall MEANING("Distance a constant acceleration carries an element over its life");
    float spacing PARAMETER("field", 0.0F, __FLT_MAX__, "Distance between cells of the finest level");
    float separation PARAMETER("field", 0.0F, __FLT_MAX__, "Least distance between two elements of a level. At the spacing they stand still in the middle of their cells, counted from the origin");
    float evenness PARAMETER("1", 0.0F, 1.0F, "Share of chance taken out of which cells hold an element");
    float attraction PARAMETER("field", -__FLT_MAX__, __FLT_MAX__, "Farthest an element moves toward the attractor, or away from it when negative");
    float alignment PARAMETER("1", 0.0F, 1.0F, "Share of the stream's direction an element's heading takes");
    float launch PARAMETER("field", 0.0F, __FLT_MAX__, "Distance an element flies along its heading over its life");
    float wander PARAMETER("field", 0.0F, __FLT_MAX__, "Farthest an element drifts about its place");
    float wander_rate PARAMETER("Hz", 0.0F, __FLT_MAX__, "Turns that drift takes a second");
    float lifetime PARAMETER("s", 0.0F, __FLT_MAX__, "Time before another element takes the place, 0 for never");
    float onset PARAMETER("1", 0.0F, 1.0F, "Share of its life an element takes to appear, the rest spent fading");
    float time PARAMETER("s", -__FLT_MAX__, __FLT_MAX__, "Moment evaluated");
    float fade PARAMETER("1", 0.0F, 1.0F, "Range of density over which an element appears");
    float zoom PARAMETER("levels", -__FLT_MAX__, __FLT_MAX__, "Levels the view has flown past");
    float parallax PARAMETER("octaves", -__FLT_MAX__, __FLT_MAX__, "Doublings of travel from one level to the next");
    float recession PARAMETER("1", 1.0F, __FLT_MAX__, "Distance of each layer over the one before it");
    uint32_t levels PARAMETER("1", 0, metal_scatter_levels, "Levels of cells, each twice as wide as the level before it and holding a quarter of its elements");
    uint32_t layers PARAMETER("1", 0, metal_scatter_layers, "Copies of the field in depth, each farther, smaller and slower");
    uint32_t flying MEANING("Levels wrap as the view flies past them");
} metal_scatter_parameters;

typedef struct metal_cluster_parameters {
    float core PARAMETER("1", 0.0F, 1.0F, "Radius of the dense center as a share of the cluster's");
    float falloff PARAMETER("1", 0.0F, __FLT_MAX__, "Exponent of density beyond the core. 0 is even, 1 a globular halo, 2 a Plummer sphere") USUAL(0.0F, 4.0F);
    float flattening PARAMETER("1", 0.0F, 1.0F, "Largest shortening of one axis");
    float segregation PARAMETER("octaves", 0.0F, __FLT_MAX__, "Halvings of the core from one level to the next, so bright members sink");
    float knots PARAMETER("1", 0.0F, 1.0F, "Share of members held in smaller clusters inside");
    float knot_radius PARAMETER("1", 0.0F, 1.0F, "Radius of those as a share of the cluster's");
    float edge PARAMETER("1", 0.0F, 1.0F, "Outer share of the radius over which members thin to none");
    uint32_t knot_count PARAMETER("1", 0, metal_cluster_knots, "Smaller clusters inside each cluster");
} metal_cluster_parameters;

typedef struct metal_population_parameters {
    metal_scatter_parameters elements;
    metal_scatter_parameters clusters MEANING("Places of the clusters. Size is their radius and gain their count of members");
    metal_cluster_parameters cluster;
} metal_population_parameters;

typedef struct metal_population_reach {
    float levels MEANING("Farthest an element of each level shows from its place, on the nearest layer")[metal_scatter_levels];
    float margin MEANING("Distance added to that on every layer, a pixel or half the diagonal of a tile");
    float crowd MEANING("Elements of a level in a unit of area from which their mean stands for them, infinite for never");
} metal_population_reach;

typedef struct metal_population_visits {
    float elements MEANING("Places of the elements spread over the field. A wider spacing or a smaller size lowers them");
    float clusters MEANING("Places clusters can stand at. A wider spacing or a smaller size of clusters lowers them");
    float members MEANING("Places of members, in every cluster and knot that can overlap there. Fewer members or a wider core lower them");
} metal_population_visits;

typedef struct metal_scatter_coverage_parameters {
    metal_scatter_parameters scatter;
    float softness;
    uint32_t reserved;
} metal_scatter_coverage_parameters;

typedef enum __attribute__((enum_extensibility(closed))) field_scatter_reading : uint32_t {
    field_scatter_reading_covered MEANING("Share of the pixel elements cover, each as far as its gain, then the gain, draw and age of the one on top"),
    field_scatter_reading_within MEANING("Place inside the element on top along its own axes, in shares of its radius from its middle, then its draw and its radius, all 0 where none stands")
} field_scatter_reading;

typedef struct field_scatter {
    metal_scatter_parameters elements MEANING("Elements over the plane of its place, in the lengths of its basis. Its time is added to that of the field");
    field_placement place SUBJECT(pattern);
    uint32_t clock FIELD("Field whose seconds the elements live by, counted from 1, 0 for the time of the picture");
    packed_float2 drift PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Length the elements travel a second") LANES("across", "up") SUBJECT(motion);
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius over which the rim of an element fades") SUBJECT(form);
    field_scatter_reading reading;
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} field_scatter;

static_assert(sizeof(metal_attitude_parameters) == 36U && alignof(metal_attitude_parameters) == 4U);
static_assert(sizeof(metal_scatter_parameters) == 304U && alignof(metal_scatter_parameters) == 8U);
static_assert(sizeof(metal_cluster_parameters) == 32U && alignof(metal_cluster_parameters) == 4U);
static_assert(sizeof(metal_population_parameters) == 640U && alignof(metal_population_parameters) == 8U);
static_assert(sizeof(metal_scatter_coverage_parameters) == 312U && alignof(metal_scatter_coverage_parameters) == 8U);
static_assert(sizeof(field_scatter) == 352U && alignof(field_scatter) == 8U && __builtin_offsetof(field_scatter, clock) == 332U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VISITS]

static inline float metal_cluster_grown(const float core, const float falloff, const float radius) {
    const float extent = __builtin_logf(1.0F + radius * radius / (core * core));
    const float turn = (falloff - 1.0F) * extent;
    return __builtin_fabsf(turn) < __builtin_sqrtf(__FLT_EPSILON__) ? extent : (1.0F - __builtin_expf(-turn)) / (falloff - 1.0F);
}

#ifndef __METAL_VERSION__
#pragma clang unsafe_buffer_usage begin
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

static inline float metal_varying_end(const metal_varying_parameters number, const float side) { return number.value * (side * number.least > side ? number.least : 1.0F); }

static inline float metal_scatter_end(const metal_varying_parameters number, const metal_distribution_parameters law, const float stops, const float side) {
    const float draw = law.law == metal_distribution_code_fixed ? 1.0F : side > 0.0F ? law.most : law.least;
    return metal_varying_end(number, side) * draw * __builtin_exp2f(side * __builtin_fabsf(stops));
}

static inline float metal_scatter_stray(const metal_scatter_parameters scatter) {
    return __builtin_fabsf(scatter.attraction) + scatter.wander + (scatter.lifetime > 0.0F ? scatter.launch + __builtin_hypotf(scatter.fall.x, scatter.fall.y) : 0.0F);
}

static inline float metal_scatter_places(const metal_scatter_parameters scatter, const float cells) {
    const float jitter = scatter.sites.handle != 0U ? 2.0F : scatter.separation < scatter.spacing ? 1.0F - scatter.separation / scatter.spacing : 0.0F;
    const float side = __builtin_floorf(2.0F * cells + jitter) + 1.0F;
    return side * side;
}

static inline float metal_population_shown(const metal_scatter_parameters elements, const metal_population_reach reach, const uint32_t level, const float scale) {
    const int32_t row = (int32_t)level;
    return scale * (metal_scatter_stray(elements) + (reach.levels[row])) + reach.margin;
}

static inline float metal_population_margin(const metal_scatter_parameters elements, const metal_population_reach reach, const uint32_t level) {
    const float shown = metal_population_shown(elements, reach, level, 1.0F);
    const float finer = level > 0U ? metal_population_margin(elements, reach, level - 1U) : 0.0F;
    return shown > finer ? shown : finer;
}

static inline float metal_population_present(const metal_scatter_parameters elements) {
    const float sparse = metal_varying_end(elements.density, -1.0F);
    return (sparse > elements.fade ? sparse - 0.5F * elements.fade : 0.5F * sparse * sparse / elements.fade) * (elements.lifetime > 0.0F ? 0.636619772F : 1.0F);
}

static inline float metal_population_spread(const metal_scatter_parameters elements, const metal_population_reach reach, const uint32_t stratum) {
    const uint32_t flown = elements.flying != 0U ? 1U : 0U;
    const uint32_t step = stratum % (elements.levels + flown);
    const uint32_t recessions = stratum / (elements.levels + flown);
    const float scale = __builtin_powf(elements.recession, -(float)recessions);
    const float cell = elements.spacing * scale * __builtin_exp2f((float)step - (float)flown);
    const float shown = metal_population_shown(elements, reach, step > flown ? step - flown : 0U, scale);
    const float places = 2.0F + (metal_population_present(elements) < reach.crowd * cell * cell ? metal_scatter_places(elements, shown / cell) : 0.0F);
    return places + (stratum > 0U ? metal_population_spread(elements, reach, stratum - 1U) : 0.0F);
}

static inline float metal_population_gathered(const metal_population_parameters population, const metal_population_reach reach, const float scale, const uint32_t part) {
    const metal_scatter_parameters elements = population.elements;
    const metal_scatter_parameters clusters = population.clusters;
    const metal_cluster_parameters shape = population.cluster;
    const uint32_t knots = shape.knots > 0.0F ? shape.knot_count : 0U;
    const uint32_t level = part % elements.levels;
    const float share = part >= elements.levels ? shape.knots / (float)knots : knots > 0U ? 1.0F - shape.knots : 1.0F;
    const float extent = scale * (part >= elements.levels ? shape.knot_radius : 1.0F);
    const float core = shape.core > __builtin_sqrtf(__FLT_EPSILON__) ? shape.core : __builtin_sqrtf(__FLT_EPSILON__);
    const float kept =
        0.5F * (metal_cluster_grown(core, shape.falloff, 1.0F - 0.5F * shape.edge) + metal_cluster_grown(core, shape.falloff, 1.0F - shape.edge)) / metal_cluster_grown(core, shape.falloff, 1.0F);
    const float strata = metal_varying_end(elements.density, 1.0F) * (4.0F - __builtin_exp2f(2.0F - 2.0F * (float)elements.levels)) / 3.0F;
    const float finest = __builtin_acosf(-1.0F) * strata * __builtin_exp2f(2.0F * (float)level) / share;
    const float center = __builtin_fmaxf(core * __builtin_exp2f(-shape.segregation * (float)level), __builtin_sqrtf(__FLT_MIN__));
    const float whole = metal_cluster_grown(center, shape.falloff, 1.0F);
    const float wide = center * extent * metal_scatter_end(clusters.size, clusters.size_spread, clusters.variation.x, 1.0F);
    const float crowds = metal_population_present(elements) * metal_scatter_end(clusters.gain, clusters.gain_spread, clusters.variation.y, -1.0F) / (reach.crowd * finest * whole * wide * wide);
    const float averaged = crowds > 1.0F ? center * __builtin_sqrtf(__builtin_powf(crowds, 1.0F / shape.falloff) - 1.0F) : 0.0F;
    const float open = averaged < 1.0F - shape.edge ? averaged : 1.0F - shape.edge;
    const float near =
        metal_population_shown(elements, reach, level, scale) / (extent * (1.0F - shape.flattening) * metal_scatter_end(clusters.size, clusters.size_spread, clusters.variation.x, -1.0F));
    const float inner = open > 1.5F * near ? open - near : 0.5F * near;
    const float inside = metal_cluster_grown(center, shape.falloff, inner) / whole;
    const float width = near * __builtin_sqrtf(inside < 1.0F ? inside : 1.0F) / inner;
    const float cells = __builtin_sqrtf(metal_scatter_end(clusters.gain, clusters.gain_spread, clusters.variation.y, 1.0F) / (kept * finest));
    const float places = (part >= elements.levels ? (float)knots : 1.0F) * (2.0F + metal_scatter_places(elements, (width < 1.0F ? width : 1.0F) * cells));
    return places + (part > 0U ? metal_population_gathered(population, reach, scale, part - 1U) : 0.0F);
}

static inline metal_population_visits metal_population_clustered(const metal_population_parameters population, const metal_population_reach reach, const uint32_t strata) {
    const metal_population_visits spread = {
        metal_population_spread(population.elements, reach, population.elements.levels * population.elements.layers + (population.elements.flying != 0U ? population.elements.layers : 0U) - 1U),
        0.0F,
        0.0F
    };
    const metal_scatter_parameters clusters = population.clusters;
    const uint32_t kinds = population.cluster.knots > 0.0F && population.cluster.knot_count > 0U ? 2U : 1U;
    const float rim = kinds > 1U ? 1.0F + population.cluster.knot_radius : 1.0F;
    const uint32_t stratum = strata > 0U ? strata - 1U : 0U;
    const uint32_t levels = clusters.levels > 0U ? clusters.levels : 1U;
    const uint32_t recessions = stratum / levels;
    const float scale = __builtin_powf(clusters.recession, -(float)recessions);
    const float shown = scale * (metal_scatter_stray(clusters) + rim * metal_scatter_end(clusters.size, clusters.size_spread, clusters.variation.x, 1.0F))
                        + metal_population_margin(population.elements, reach, population.elements.levels - 1U);
    const float places = strata > 0U ? metal_scatter_places(clusters, shown / (clusters.spacing * scale * __builtin_exp2f((float)(stratum % levels)))) : 0.0F;
    const metal_population_visits farther = strata > 0U ? metal_population_clustered(population, reach, stratum) : spread;
    const metal_population_visits visits = {
        farther.elements,
        farther.clusters + (strata > 0U ? 1.0F + places : 0.0F),
        farther.members + (strata > 0U ? places * metal_population_gathered(population, reach, scale, kinds * population.elements.levels - 1U) : 0.0F)
    };
    return visits;
}

static inline metal_population_visits metal_population_visited(const metal_population_parameters population, const metal_population_reach reach) {
    const metal_population_visits none = {0.0F, 0.0F, 0.0F};
    return population.elements.levels > 0U ? metal_population_clustered(population, reach, population.clusters.levels * population.clusters.layers) : none;
}

#pragma clang diagnostic pop
#pragma clang unsafe_buffer_usage end
#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Scatter_lattice {
    float2 origin;
    int2 shift;
    float cell;
    float depth;
    float share;
    int layer;
    float scale = 1.0F;
    float margin = 0.0F;
    float pitch = 0.0F;
};

struct Scatter_band {
    Scatter_lattice lattice;
    Cell_window<2> window;
    float2 target;
    float slope;
    float across;
    float reach;
    bool major_x;
    uint width;
    uint count;

    static auto of(
        const Scatter_lattice lattice, const float2 at, const int2 first, const int2 last, const float reach, const bool major_x = true, const float slope = 0.0F, const float across = INFINITY)
        -> Scatter_band {
        const auto window = Cell_window<2>::between(major_x ? first : first.yx, major_x ? last : last.yx, metal_scatter_cells);
        const float2 target = (at - lattice.origin) / lattice.cell - 0.5F;
        const uint width = metal::min(window.extent.y, Steps<metal_scatter_cells>(2.0F * across + 2.0F).count);
        return {lattice, window, major_x ? target : target.yx, slope, across, reach, major_x, width, lattice.share > 0.0F ? window.extent.x * width : 0U};
    }

    auto cell(const uint index) const -> int2 {
        const int2 step = cell_at(index, uint2(width, metal_scatter_cells));
        const int column = window.low.x + step.y;
        const float low = metal::ceil(metal::nextafter(metal::fma(float(column) - target.x, slope, target.y) - across, -INFINITY));
        const int2 found(column, metal::max(window.low.y, int(metal::max(low, float(window.low.y)))) + step.x);
        return major_x ? found : found.yx;
    }
};

struct Scattered {
    float4 draw;
    float2 site;
    float size;
    float gain;
    float magnitude;
    float share;
    float age;
    uint key;
};

[[gnu::noinline]] static inline auto scatter_law(const metal_distribution_parameters given) -> Distribution { return Distribution(given); }

[[gnu::noinline]] static inline auto scatter_drawn(const Distribution law, const float rank) -> float { return law(rank); }

struct Scatter_cohort {
    uint index = 0U;
    float phase = 0.0F;
};

struct Scatter_population {
    metal_scatter_parameters scatter;
    Distribution size;
    Distribution gain;
    float density;
    float jitter;
    uint field;
    Scatter_cohort cohort;
    int2 period MEANING("Cells of the finest level after which its places repeat, 0 for never") = int2(0);

    static auto timed(const float time, const float lifetime) -> Scatter_cohort {
#pragma METAL fp math_mode(safe)
        constexpr int bits = metal::numeric_limits<uint>::digits / 2;
        const auto turned = [&] {
            const float epoch = metal::ldexp(lifetime, bits);
            const float whole = coordinate_remainder(metal::abs(time), metal::ldexp(epoch, bits));
            const float partial = coordinate_remainder(whole, epoch);
            const float remainder = coordinate_remainder(partial, lifetime);
            const uint turn = (uint(metal::rint((whole - partial) / epoch)) << bits) + uint(metal::rint((partial - remainder) / lifetime));
            return Scatter_cohort{time < 0.0F ? 0U - turn : turn, metal::copysign(remainder / lifetime, time)};
        };
        return lifetime > 0.0F && metal::isfinite(time) ? turned() : Scatter_cohort{};
    }

    [[gnu::always_inline]] Scatter_population(const metal_scatter_parameters given)
        : scatter(given),
          size(scatter_law(given.size_spread)),
          gain(scatter_law(given.gain_spread)),
          density(varying_maximum(given.density)),
          jitter(metal::is_null_texture(given.sites) ? 1.0F - metal::saturate(safe_div(given.separation, given.spacing)) : 2.0F),
          field(branch(seeded(given.seed), 1U)),
          cohort(timed(given.time, given.lifetime)) {}
};

struct Scatter_even {
    auto operator()(const float2 place) const -> float2 { return place; }

    auto share(const float2) const -> float { return 1.0F; }
};

struct Scatter_frame {
    metal::float3x2 within;

    auto operator()(const metal_varying_parameters number, const float2 site) const -> float { return varied(number, within * float3(site, 1.0F)); }

    auto operator()(const metal_table_texture stream, const float2 site) const -> float2 {
        const float2 uv = metal::saturate(within * float3(site, 1.0F));
        return bilinear(stream, uv * float2(texture_extent(stream))).xy;
    }
};

struct Scatter_numbers {
    float held;
    float2 drawn;
    float attractor;

    auto density() const -> float { return held; }

    auto values() const -> float2 { return drawn; }
};

struct Scatter_plain {
    auto operator()(const metal_varying_parameters number, const float2) const -> float { return number.value; }
};

template <typename Read>
struct Scatter_there {
    const thread metal_scatter_parameters& scatter;
    const thread Read& read;
    float2 site;

    [[gnu::always_inline]] auto density() const -> float { return scatter_density(scatter, read, site); }

    [[gnu::always_inline]] auto values() const -> float2 { return scatter_values(scatter, read, site); }
};

struct Scatter_everywhere {
    template <typename... T>
    auto operator()(const T...) const -> bool {
        return true;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RANKS]

[[gnu::noinline]] static inline auto even_strata(const uint2 cell, const uint field) -> float { return sample_sequence(cell, 0U, field)(0U).square.x; }

static inline auto even_rank(const float random, const int3 cell, const uint field, const float evenness) -> float {
    const auto ordered = [&] {
        const float strata = even_strata(as_type<uint2>(cell.xy), branch(field, as_type<uint>(cell.z)));
        return trapezoid_cdf(metal::mix(random, strata, evenness), float2(1.0F - evenness, evenness));
    };
    return evenness > 0.0F ? ordered() : random;
}

static inline auto scatter_tails(const metal_scatter_parameters scatter, const float depth) -> float2 {
    const float rarest = metal::exp2(-2.0F * float(metal::max(scatter.levels, 1U)));
    return metal::saturate((metal::exp2(-2.0F * (depth + float2(1.0F, 0.0F))) - rarest) / (1.0F - rarest));
}

// --- [LATTICES]

static inline auto scatter_levels(const metal_scatter_parameters scatter) -> uint { return metal::min(scatter.levels, uint(metal_scatter_levels)); }

static inline auto scatter_layers(const metal_scatter_parameters scatter) -> uint { return metal::min(metal::max(scatter.layers, 1U), uint(metal_scatter_layers)); }

static inline auto scatter_phase(const metal_scatter_parameters scatter) -> float { return scatter.flying != 0U ? metal::fract(scatter.zoom) : 0.0F; }

static inline auto scatter_start(const metal_scatter_parameters scatter) -> int { return -int(scatter_phase(scatter) > 0.0F); }

static inline auto scatter_scale(const metal_scatter_parameters scatter, const int behind) -> float { return behind > 0 ? metal::powr(scatter.recession, -float(behind)) : 1.0F; }

static inline auto scatter_strata(const metal_scatter_parameters scatter) -> uint {
    const bool held = scatter.levels > 0U && scatter.spacing > 0.0F && varying_maximum(scatter.density) > 0.0F;
    return held ? (scatter_levels(scatter) - uint(scatter_start(scatter))) * scatter_layers(scatter) : 0U;
}

static inline auto scatter_margin(const metal_scatter_parameters scatter) -> float {
    return metal::abs(scatter.attraction) + scatter.wander + (scatter.lifetime > 0.0F ? scatter.launch + metal::length(float2(scatter.fall)) : 0.0F);
}

[[gnu::always_inline]] static inline auto scatter_lattice(const metal_scatter_parameters scatter, const int stratum) -> Scatter_lattice {
    const int start = scatter_start(scatter);
    const int strata = int(scatter_levels(scatter)) - start;
    const int layers = int(scatter_layers(scatter));
    const int behind = layers > 1 ? layers - 1 - (stratum - start) / strata : 0;
    const int level = layers > 1 ? start + (stratum - start) % strata : stratum;
    const float zoom = scatter.flying != 0U ? scatter.zoom : 0.0F;
    const float phase = scatter_phase(scatter);
    const float depth = float(level) + phase;
    const float scale = scatter_scale(scatter, behind);
    const float cell = scatter.spacing * metal::fast::exp2(depth) * scale;
    const int layer = as_type<int>(uint(level) - wrap_hash_cell<uint>(metal::floor(zoom)) + (uint(behind) << 16U));
    const float2 shift = scatter.separation < scatter.spacing ? unit_draws(int4(layer, 0, 0, 0), branch(seeded(scatter.seed), 0U)).xy : float2(0.0F);
    const Lattice<2> point = lattice_at(float2(scatter.travel), metal::fast::exp2(scatter.parallax * depth) * scale / cell).shifted(-shift);
    const float share = metal::select(1.0F - phase * float(level + 1 == strata + start), phase, level < 0);
    return Scatter_lattice{point.local * cell, point.cell, cell, depth, share, layer, scale, scale * scatter_margin(scatter), cell};
}

[[gnu::always_inline]] static inline auto scatter_attribute_bound(const Scatter_population drawn, const Scatter_lattice lattice) -> float2 {
    const metal_scatter_parameters scatter = drawn.scatter;
    const float2 tails = scatter_tails(scatter, lattice.depth);
    const auto largest = [&](const Distribution law, const float correlation) { return scatter_drawn(law, correlation >= 1.0F ? tails.x : correlation <= -1.0F ? 1.0F - tails.y : 0.0F); };
    const float2 limits = metal::max(float2(varying_maximum(scatter.size), varying_maximum(scatter.gain)), 0.0F) * metal::exp2(metal::abs(float2(scatter.variation)));
    return limits * float2(largest(drawn.size, scatter.ranks.x), largest(drawn.gain, scatter.ranks.y)) * float2(lattice.scale, 1.0F);
}

// --- [ATTITUDE]

static inline auto scatter_heading(const metal_scatter_parameters scatter, const float2 stream, const float draw) -> float {
    const bool aligned = scatter.alignment > 0.0F && metal::any(stream != 0.0F);
    const float spread = (2.0F * draw - 1.0F) * scatter.attitude.spread.x;
    return scatter.attitude.turn.x + (aligned ? metal::precise::atan2(stream.y, stream.x) + (1.0F - scatter.alignment) * spread : spread);
}

template <typename Read>
static inline auto scatter_stream(const metal_scatter_parameters scatter, const Read read, const float2 site) -> decltype(read(scatter.stream, site)) {
    return scatter.alignment > 0.0F && !metal::is_null_texture(scatter.stream) ? read(scatter.stream, site) : float2(0.0F);
}

template <typename Read, typename... Site>
static inline auto scatter_stream(const metal_scatter_parameters, const Read, const Site...) -> float2 {
    return float2(0.0F);
}

[[gnu::always_inline]] static inline auto scatter_attitude(const metal_scatter_parameters scatter, const Scattered element, const float2 stream) -> float4 {
    const float3 draw = unit_draws(element.key, 0U, 1U).xyz;
    const float3 pace = unit_draws(element.key, 0U, 2U).xyz;
    const float2 still = float3(scatter.attitude.turn).yz + (2.0F * draw.yz - 1.0F) * float3(scatter.attitude.spread).yz;
    const float3 half_turn = 0.5F * (float3(scatter_heading(scatter, stream, draw.x), still) + scatter.time * (2.0F * pace - 1.0F) * float3(scatter.attitude.rate));
    const float2 tilt = bearing(half_turn.y);
    return float4(tilt.y * bearing(half_turn.x - half_turn.z), tilt.x * bearing(half_turn.x + half_turn.z).yx);
}

struct Facing {
    float4 attitude;
    float3 axis;
    float2 lean;
    float squeeze;

    Facing(const float4 turn, const float thinness)
        : attitude(turn), axis(rotated(turn, float3(0.0F, 0.0F, 1.0F))), lean(safe_normalize(axis.xy, FLT_EPSILON)), squeeze(metal::max3(metal::abs(axis.z), thinness, FLT_EPSILON)) {}

    auto upright() const -> bool { return squeeze >= 1.0F; }

    auto local(const float2 offset) const -> float2 {
        const float3 lifted(offset, -metal::dot(offset, lean) * metal::length(axis.xy) / metal::copysign(squeeze, axis.z));
        return shading::inverse_rotated(attitude, lifted).xy;
    }

    template <typename Distance>
    auto steepness(const Distance distance, const float2 offset, const float pixel) const -> float {
        return upright() ? 1.0F : metal::max(metal::length(central_difference(distance, offset, 0.5F * pixel)) / pixel, 1.0F);
    }
};

// --- [ELEMENTS]

template <typename Read>
[[gnu::always_inline]] static inline auto scatter_pull(const metal_scatter_parameters scatter, const Read read, const float2 site) -> float2 {
    const auto drawn = [&] {
        const float2 slope = central_difference([&](const float2 at) { return read(scatter.attractor, at); }, site, scatter.spacing) / (2.0F * scatter.spacing);
        const float steep = metal::length(slope);
        const auto pulled = [&] {
            const float level = read(scatter.attractor, site);
            const float remaining = scatter.attraction > 0.0F ? 1.0F - level : level;
            return slope * (metal::copysign(metal::min(metal::abs(scatter.attraction), remaining / steep), scatter.attraction) / steep);
        };
        return steep > 0.0F ? pulled() : float2(0.0F);
    };
    return scatter.attraction != 0.0F && scatter.attractor.least != 1.0F && scatter.attractor.value != 0.0F ? drawn() : float2(0.0F);
}

template <typename Read>
[[gnu::always_inline]] static inline auto scatter_density(const metal_scatter_parameters scatter, const Read read, const float2 site) -> float {
    return read(scatter.density, site);
}

template <typename Read>
[[gnu::always_inline]] static inline auto scatter_values(const metal_scatter_parameters scatter, const Read read, const float2 site) -> float2 {
    return float2(read(scatter.size, site), read(scatter.gain, site));
}

template <typename Read>
[[gnu::always_inline]] static inline auto scatter_there(const thread metal_scatter_parameters& scatter, const thread Read& read, const float2 site) -> Scatter_there<Read> {
    return {scatter, read, site};
}

template <typename Read>
[[gnu::always_inline]] static inline auto scatter_drive(const metal_scatter_parameters scatter, const Read read, const float2 site) -> metal::float2x2 {
    return metal::float2x2(scatter_pull(scatter, read, site), scatter_stream(scatter, read, site));
}

[[gnu::noinline]] static inline auto wander_offset(const float time, const float rate, const uint key) -> float2 {
    const auto phase = lattice_at(time, rate);
    return metal::clamp(float2(gradient_noise(phase, key), gradient_noise(phase, ~key)), -M_SQRT1_2_F, M_SQRT1_2_F);
}

template <typename Read, typename Keep = Scatter_everywhere, typename Place = Scatter_even>
[[gnu::always_inline]] static inline auto scatter_element(
    const Scatter_population drawn, const Scatter_lattice lattice, const int2 cell, const float finest, const Read read, const Keep keep = {}, const Place place = {}) -> Scattered {
    const metal_scatter_parameters scatter = drawn.scatter;
    const int2 whole = int2(metal::rint(float2(drawn.period) * (scatter.spacing / lattice.cell)));
    const int3 key = int3(wrapped_cell<true>(as_type<int2>(as_type<uint2>(cell) - as_type<uint2>(lattice.shift)), whole), lattice.layer);
    const bool living = scatter.lifetime > 0.0F;
    const float phase = living ? drawn.cohort.phase + unit_draws(int4(key, -1), drawn.field).x : 0.0F;
    const float cycle = metal::floor(phase);
    const float age = phase - cycle;
    const uint4 words = hashed(int4(key, as_type<int>(drawn.cohort.index + uint(int(cycle)))), drawn.field);
    const float4 draws = unit_draws(words);
    const auto stored = [&] { return texel(scatter.sites, key.xy, metal_wrap_mode_code_periodic, metal_wrap_mode_code_periodic).xyz; };
    const auto hashed_site = [&] { return float3(drawn.jitter * (draws.xy - 0.5F), even_rank(draws.z, key, drawn.field, scatter.evenness)); };
    const float3 offset = metal::is_null_texture(scatter.sites) ? hashed_site() : stored();
    const float2 raw = metal::fma(float2(lattice.cell), float2(cell) + 0.5F + offset.xy, lattice.origin);
    const auto moved = [&] {
        const float2 placed = place(raw);
        const metal::float2x2 driven = scatter_drive(scatter, read, placed);
        const auto flown = [&] { return (scatter.launch * age) * bearing(scatter_heading(scatter, driven[1], unit_draws(words.x, 0U, 1U).x)) + age * age * float2(scatter.fall); };
        const float2 wandered = scatter.wander > 0.0F ? scatter.wander * wander_offset(scatter.time, scatter.wander_rate, words.x) : float2(0.0F);
        return placed + driven[0] + lattice.scale * ((living ? flown() : float2(0.0F)) + wandered);
    };
    const float open = offset.z < drawn.density ? place.share(raw) : 0.0F;
    const float2 site = open <= 0.0F ? raw : lattice.margin == 0.0F ? place(raw) : moved();
    const auto standing = [&](const float excess, const auto there) __attribute__((always_inline)) -> Scattered {
        const float2 tails = scatter_tails(scatter, lattice.depth);
        const float tail = metal::mix(tails.x, tails.y, draws.w);
        const uint4 second = pcg(words);
        const float4 draw = unit_draws(second);
        const float4 ranks(scatter.ranks);
        const float4 own = metal::any(metal::abs(ranks.xy) < 1.0F) || metal::any(float2(scatter.variation) != 0.0F) ? unit_draws(pcg(second)) : float4(0.5F);
        const float2 values = metal::max(there.values(), 0.0F) * metal::fast::exp2((2.0F * own.zw - 1.0F) * float2(scatter.variation));
        const float4 places = correlated(tail, float4(own.xy, 1.0F - draw.xy), ranks);
        const float2 scaled = values * float2(scatter_drawn(drawn.size, places.x) * lattice.scale, scatter_drawn(drawn.gain, places.y));
        const float size = metal::max(scaled.x, finest);
        const float kept = size > 0.0F ? scaled.x / size : 0.0F;
        const float onset = metal::saturate(scatter.onset);
        const float envelope = !living ? 1.0F : age < onset ? metal::sinpi(0.5F * age / onset) : metal::cospi(0.5F * (age - onset) / (1.0F - onset));
        const float held = scatter.fade > 0.0F ? metal::saturate(excess / scatter.fade) : 1.0F;
        return Scattered{float4(1.0F - places.zw, draw.zw), site, size, scaled.y * kept * kept, -0.5F * metal::log2(tail), held * envelope * lattice.share, age, words.x};
    };
    const auto entered = [&]() __attribute__((always_inline)) {
        const auto there = scatter_there(scatter, read, site);
        const float excess = there.density() * open - offset.z;
        return excess > 0.0F ? standing(excess, there) : Scattered{};
    };
    return open > 0.0F && keep(site) ? entered() : Scattered{};
}

template <typename Read>
[[gnu::always_inline]] static inline auto scatter_element(const Scatter_population drawn, const float2 point, const float rank, const float finest, const Read read) -> Scattered {
    const float levels = float(scatter_levels(drawn.scatter));
    const float level = metal::min(-0.5F * metal::log2(1.0F - rank * (1.0F - metal::exp2(-2.0F * levels))), levels - 1.0F);
    const Scatter_lattice lattice = scatter_lattice(drawn.scatter, int(level));
    return scatter_element(drawn, lattice, int2(metal::floor((point - lattice.origin) / lattice.cell)), finest, read);
}

// --- [EXPECTATIONS]

static inline auto scatter_presence(const metal_scatter_parameters scatter, const float density) -> float {
    const auto risen = [&](const float most) {
        const float rim = metal::min(most, scatter.fade);
        return most - rim * (1.0F - 0.5F * safe_div(rim, scatter.fade));
    };
    const float2 filled = metal::max(float2(density, density - 1.0F), 0.0F);
    return (risen(filled.x) - risen(filled.y)) * (scatter.lifetime > 0.0F ? M_2_PI_F : 1.0F);
}

template <typename Value>
static inline auto correlated_mean(const float tail, const float correlation, const Value value) -> decltype(value(0.0F)) {
    return metal::abs(correlation) >= 1.0F ? value(correlated(tail, tail, correlation)) : tail_mean(float2(0.0F, 1.0F), [&](const float own) { return value(correlated(tail, own, correlation)); });
}

[[gnu::always_inline]] static inline auto scatter_moments(const Scatter_population drawn, const Scatter_lattice lattice) -> float2 {
    const metal_scatter_parameters scatter = drawn.scatter;
    const float2 stops = M_LN2_F * float2(2.0F, 1.0F) * float2(scatter.variation);
    const float2 spread = safe_div(metal::sinh(stops), stops, float2(1.0F));
    const auto ranked = [&](const float tail) {
        const float area = correlated_mean(tail, scatter.ranks.x, [&](const float at) {
            const float size = scatter_drawn(drawn.size, at);
            return size * size;
        });
        return float2(area, area * correlated_mean(tail, scatter.ranks.y, [&](const float at) { return scatter_drawn(drawn.gain, at); }));
    };
    const float2 sums = metal::all(float2(scatter.ranks.x, scatter.ranks.y) == 0.0F) ? ranked(0.5F) : tail_mean(scatter_tails(scatter, lattice.depth), ranked);
    return spread * float2(sums.x * lattice.scale * lattice.scale, safe_div(sums.y, sums.x));
}

template <typename Tint>
[[gnu::always_inline]] static inline auto scatter_tint(const metal_scatter_parameters scatter, const Scatter_lattice lattice, const Tint tint) -> decltype(tint(0.0F)) {
    const auto ranked_mean = [&](const float tail) { return correlated_mean(tail, scatter.ranks.z, [&](const float at) { return tint(1.0F - at); }); };
    return scatter.ranks.z == 0.0F ? ranked_mean(0.5F) : tail_mean(scatter_tails(scatter, lattice.depth), ranked_mean);
}

static inline auto scatter_facing(const metal_scatter_parameters scatter) -> float {
    const float spread = metal::abs(scatter.attitude.spread.y) + metal::abs(scatter.time * scatter.attitude.rate.y);
    const auto swept = [](const float tilt) {
        const float turns = metal::rint(tilt * M_1_PI_F);
        return 2.0F * turns + metal::sin(tilt - M_PI_F * turns);
    };
    return spread > metal::sqrt(FLT_EPSILON) ? (swept(scatter.attitude.turn.y + spread) - swept(scatter.attitude.turn.y - spread)) / (2.0F * spread) : metal::abs(metal::cos(scatter.attitude.turn.y));
}

// --- [TRAVERSAL]

template <typename T, typename Read, typename Paint, typename Near = Scatter_everywhere, typename Place = Scatter_even>
[[gnu::always_inline]] static inline auto scatter_visited(const Scatter_population drawn,
    const Scatter_band plan,
    const uint index,
    const float2 at,
    const float finest,
    const Read read,
    const T held,
    const Paint paint,
    const Near near = {},
    const Place place = {}) -> T {
    const Scattered element = scatter_element(drawn, plan.lattice, plan.cell(index), finest, read, [&](const float2 site) __attribute__((always_inline)) { return near(plan, site); }, place);
    return element.share > 0.0F ? paint(held, element, at - element.site, plan.lattice) : held;
}

[[gnu::always_inline]] static inline auto scatter_window(
    const Scatter_lattice lattice, const float2 at, const float2 low, const float2 high, const float jitter, const float2 axis, const float width, const float reach) -> Scatter_band {
    const float2 point = (at - lattice.origin) / lattice.cell - 0.5F;
    const float margin = 0.5F * jitter + lattice.margin / lattice.cell;
    const int2 first = int2(metal::ceil(metal::nextafter(point + low / lattice.cell - margin, float2(-INFINITY))));
    const int2 last = int2(metal::floor(metal::nextafter(point + high / lattice.cell + margin, float2(INFINITY))));
    const auto swept = [&] {
        const bool major_x = metal::abs(axis.x) > metal::abs(axis.y);
        const float2 major = major_x ? axis : axis.yx;
        const float across = width / lattice.cell + margin * (metal::abs(axis.x) + metal::abs(axis.y));
        return Scatter_band::of(lattice, at, first, last, reach, major_x, major.y / major.x, across / metal::abs(major.x));
    };
    return metal::any(axis != 0.0F) ? swept() : Scatter_band::of(lattice, at, first, last, reach);
}

template <typename Reach>
[[gnu::always_inline]] static inline auto scatter_window(const Scatter_population drawn, const Scatter_lattice lattice, const float2 at, const Reach reach, const float finest) -> Scatter_band {
    const float2 most = scatter_attribute_bound(drawn, lattice);
    const float spread = reach(metal::max(most.x, finest), most.y, lattice);
    return scatter_window(lattice, at, float2(-spread), float2(spread), drawn.jitter, float2(0.0F), 0.0F, spread);
}

template <typename T, typename Read, typename Plan, typename Paint, typename Near = Scatter_everywhere>
[[gnu::always_inline]] static inline auto scatter_swept(
    const Scatter_population drawn, const float2 at, const float finest, const Read read, const T initial, const Plan planned, const Paint paint, const Near near = {}) -> T {
    const auto opened = [&](const uint stratum) __attribute__((always_inline)) { return planned(scatter_lattice(drawn.scatter, scatter_start(drawn.scatter) + int(stratum))); };
    return fold_groups(Steps<metal_scatter_visits>(), scatter_strata(drawn.scatter), initial, opened, [&](const Scatter_band plan, const uint index, const T held) __attribute__((always_inline)) {
        return scatter_visited(drawn, plan, index, at, finest, read, held, paint, near);
    });
}

template <typename T, typename Reach, typename Read, typename Paint>
[[gnu::always_inline]] static inline auto scatter_fold(const Scatter_population drawn, const float2 at, const Reach reach, const float finest, const Read read, const T initial, const Paint paint)
    -> T {
    return scatter_swept(drawn, at, finest, read, initial, [&](const Scatter_lattice lattice) { return scatter_window(drawn, lattice, at, reach, finest); }, paint);
}

// --- [CLUSTERS]

struct Cluster {
    float2 center;
    metal::float2x2 axes;
    float core;
    float bend;
    float edge;
    float members;
    float presence;
    float scale;
    uint key;

    static auto of(const metal_cluster_parameters shape, const Scattered parent, const float scale) -> Cluster {
        const metal::float2x2 turn = rotation(M_PI_F * parent.draw.w);
        const metal::float2x2 axes(turn[0] * parent.size, turn[1] * (parent.size * (1.0F - shape.flattening * parent.draw.z)));
        const Cluster whole{parent.site, axes, metal::max(shape.core, metal::sqrt(FLT_EPSILON)), shape.falloff - 1.0F, shape.edge, parent.gain, parent.share, scale, parent.key};
        return with<&Cluster::members>(whole, whole.members / whole.kept());
    }

    auto held(const metal_cluster_parameters shape, const uint knots, const uint index) const -> Cluster {
        const uint3 drawn = pcg(uint3(key, index - 1U, 0U));
        const auto knot = [&] {
            return with<&Cluster::center, &Cluster::axes, &Cluster::members, &Cluster::key>(
                *this, (*this)(Sample_point{unit_draws(drawn.xy)}.disc()), axes * shape.knot_radius, members * shape.knots / float(shape.knot_count), drawn.z);
        };
        return index > 0U ? knot() : with<&Cluster::members>(*this, members * (knots > 0U ? 1.0F - shape.knots : 1.0F));
    }

    auto slimmest() const -> float { return metal::length(axes[1]); }

    auto grown(const float radius) const -> float { return metal_cluster_grown(core, bend + 1.0F, radius); }

    auto enclosed(const float radius) const -> float { return metal::sqrt(metal::saturate(grown(radius) / grown(1.0F))); }

    auto stretch(const float radius) const -> float { return radius > core * metal::sqrt(FLT_EPSILON) ? enclosed(radius) / radius : 1.0F / (core * metal::sqrt(grown(1.0F))); }

    auto radius(const float inside) const -> float { return core * metal::sqrt(metal::max(inverse_box_cox(inside * inside * grown(1.0F), -bend) - 1.0F, 0.0F)); }

    auto thinning(const float radius) const -> float { return radius < 1.0F ? metal::smoothstep(0.0F, metal::max(edge, FLT_MIN), 1.0F - radius) : 0.0F; }

    auto density(const float2 at) const -> float {
        const float radius = metal::length(local(at));
        return thinning(radius) * metal::powr(1.0F + radius * radius / (core * core), -bend - 1.0F) / (M_PI_F * core * core * grown(1.0F) * metal::determinant(axes));
    }

    auto kept() const -> float {
        return edge > 0.0F ? tail_mean(float2(0.0F, 1.0F), [&](const float outer) { return thinning(radius(metal::sqrt(1.0F - outer))); }) : 1.0F;
    }

    auto share(const float2 even) const -> float { return core == 0.0F ? 1.0F : metal::length_squared(even) < 1.0F ? thinning(radius(metal::length(even))) : 0.0F; }

    auto local(const float2 at) const -> float2 {
        const float2 offset = at - center;
        return float2(metal::dot(offset, axes[0]) / metal::length_squared(axes[0]), metal::dot(offset, axes[1]) / metal::length_squared(axes[1]));
    }

    auto operator()(const float2 even) const -> float2 {
        const auto warped = [&] {
            const float inside = metal::length(even);
            return center + axes * (even * safe_div(radius(inside), inside));
        };
        return core == 0.0F ? even : warped();
    }

    [[gnu::always_inline]] auto lattice(const Scatter_population drawn, const uint level) const -> Scatter_lattice {
        const float strata = (1.0F - metal::exp2(-2.0F * float(drawn.scatter.levels))) / (1.0F - metal::exp2(-2.0F));
        const float cell = metal::sqrt(M_PI_F * drawn.density * strata / members) * metal::exp2(float(level));
        const float2 shift = unit_draws(key, level, 1U).xy;
        return Scatter_lattice{-shift * cell, int2(0), cell, float(level), presence, int(level), scale, scale * scatter_margin(drawn.scatter), cell * slimmest() / stretch(0.0F)};
    }

    auto window(const Scatter_lattice lattice, const float2 at, const float jitter, const float reach) const -> Scatter_band {
        const float2 place = local(at);
        const float radius = metal::length(place);
        const float near = (reach + lattice.margin) / slimmest();
        const float width = metal::min(near * stretch(metal::max(radius - near, 0.5F * near)), enclosed(radius) + enclosed(radius + near));
        const float2 even = place * stretch(radius);
        const Scatter_lattice still = with<&Scatter_lattice::margin, &Scatter_lattice::share>(lattice, 0.0F, radius > 1.0F + near ? 0.0F : lattice.share);
        return with<&Scatter_band::lattice>(scatter_window(still, even, metal::max(-width, -1.0F - even), metal::min(width, 1.0F - even), jitter, float2(0.0F), 0.0F, reach), lattice);
    }
};

// --- [POPULATIONS]

struct Population_view {
    float2 at;
    float area = 0.0F;
    float crowding = 0.0F;
    float finest = 0.0F;
    int stratum = -1;
};

struct Population_cursor {
    Scatter_band band;
    Scatter_band parents;
    Cluster place;
    Cluster whole;
    float unseen;
    uint stratum;
    uint last;
    uint parent;
    uint member;
    uint wanted;
    uint count;

    auto pending() const -> bool { return member < wanted || parent < parents.count || stratum < last; }
};

template <typename Mean>
struct Population_levels {
    static constexpr constant uint count = 2U * metal_scatter_levels + 1U;
    metal::array<float2, count> bounds;
    metal::array<Mean, count> means;
};

struct Population_still {
    auto operator()(const Scatter_lattice) const -> float2 { return float2(0.0F); }
};

struct Population_resolved {
    auto operator()(const Scatter_lattice) const -> bool { return false; }

    template <typename T, typename Mean>
    auto operator()(const T held, const float, const Scatter_lattice, const Mean) const -> T {
        return held;
    }
};

template <uint Most = metal_population_budget,
    typename T,
    typename Reach,
    typename Read,
    typename Read_cluster,
    typename Paint,
    typename Mean = Population_resolved,
    typename Average = Population_resolved,
    typename Sweep = Population_still>
[[gnu::always_inline]] static inline auto population_fold(const metal_population_parameters population,
    const Population_view view,
    const Reach reach,
    const Read read,
    const Read_cluster read_cluster,
    const T initial,
    const Paint paint,
    const Mean mean = {},
    const Average averaged = {},
    const Sweep sweep = {}) -> T {
    const metal_cluster_parameters shape = population.cluster;
    const Scatter_population field(population.elements);
    const Scatter_population centers(population.clusters);
    const uint levels = scatter_levels(field.scatter);
    const uint strata = scatter_strata(field.scatter);
    const uint knots = Steps<metal_cluster_knots>(shape.knots > 0.0F ? shape.knot_count : 0U).count;
    const float rim = knots > 0U ? 1.0F + shape.knot_radius : 1.0F;
    const float dense = scatter_presence(field.scatter, scatter_density(field.scatter, read, view.at));
    const uint groups = strata > 0U ? scatter_strata(centers.scatter) : 0U;
    const float phase = scatter_phase(field.scatter);
    const uint flying = uint(phase > 0.0F);
    const uint own = levels + flying;
    const auto kept = [&] {
        const float farthest = scatter_scale(field.scatter, int(scatter_layers(field.scatter)) - 1);
        const bool shared = metal::all(metal::abs(float4(field.scatter.ranks).xy) < 1.0F);
        Population_levels<decltype(mean(Scatter_lattice{}))> found{};
        each(Steps<decltype(found)::count>(own + (groups > 0U && phase > 0.0F ? levels : 0U)), [&](const uint index) {
            const Scatter_lattice level{.depth = index < own ? float(index) - float(flying) + phase : float(index - own)};
            const float cell = field.scatter.spacing * metal::fast::exp2(level.depth) * farthest;
            const bool clustered = groups > 0U && (phase == 0.0F || index >= own);
            const bool crowded = view.crowding > 0.0F && (clustered || dense / (cell * cell) * view.area > view.crowding);
            found.bounds[index] = shared && index > 0U ? found.bounds[0] : scatter_attribute_bound(field, level);
            found.means[index] = crowded ? mean(level) : decltype(mean(level))();
        });
        return found;
    }();
    const auto level_at = [&](const Scatter_lattice lattice, const bool gathered) {
        return gathered ? uint(lattice.depth) + (phase > 0.0F ? own : 0U) : uint(metal::rint(lattice.depth - phase + float(flying)));
    };
    const auto spread_at = [&](const Scatter_lattice lattice, const bool gathered) {
        const float2 most = kept.bounds[level_at(lattice, gathered)] * float2(lattice.scale, 1.0F);
        return reach(metal::max(most.x, view.finest), most.y, lattice);
    };
    const auto widened = [&](const uint level) {
        const Scatter_lattice open = scatter_lattice(field.scatter, int(level));
        const Scatter_lattice pitched = with<&Scatter_lattice::pitch>(open, open.pitch > 0.0F ? open.pitch : population.clusters.spacing);
        return spread_at(pitched, false) + metal::length(sweep(pitched));
    };
    const float margin = groups > 0U ? scatter_margin(field.scatter) + metal::max(widened(0U), widened(levels - 1U)) : 0.0F;
    const auto opened = [&](const Population_cursor held, const Scatter_lattice whole, const float count, const Cluster place, const auto window) __attribute__((always_inline)) {
        const float share = view.crowding > 0.0F ? metal::saturate(2.0F - count * view.area / view.crowding) : 1.0F;
        const Scatter_band band = window(with<&Scatter_lattice::share>(whole, whole.share * share));
        const float unseen = count * (1.0F - share) * whole.share;
        return with<&Population_cursor::band, &Population_cursor::place, &Population_cursor::unseen, &Population_cursor::count>(held, band, place, unseen, band.count + uint(unseen > 0.0F));
    };
    const auto spread = [&](const Population_cursor held) __attribute__((always_inline)) {
        const Scatter_lattice lattice = scatter_lattice(field.scatter, scatter_start(field.scatter) + int(held.stratum));
        const float reached = spread_at(lattice, false);
        const float2 swept = sweep(lattice);
        const auto window = [&](const Scatter_lattice lit) {
            return scatter_window(lit, view.at, metal::min(swept, 0.0F) - reached, metal::max(swept, 0.0F) + reached, field.jitter, safe_normalize(swept), reached, reached);
        };
        return opened(with<&Population_cursor::stratum>(held, held.stratum + 1U), lattice, dense / (lattice.cell * lattice.cell), Cluster{}, window);
    };
    const auto gathered = [&](const Population_cursor held) __attribute__((always_inline)) {
        const uint level = held.member % levels;
        const uint index = held.member / levels;
        const Cluster part = held.whole.held(shape, knots, index);
        const auto entered = [&]() __attribute__((always_inline)) {
            const Cluster inner = with<&Cluster::core>(part, metal::max(part.core * metal::exp2(-shape.segregation * float(level)), metal::sqrt(FLT_MIN)));
            const Scatter_lattice lattice = inner.lattice(field, level);
            const float count = inner.density(view.at) * M_PI_F * dense / (lattice.cell * lattice.cell);
            const float reached = spread_at(lattice, true) + metal::length(sweep(lattice));
            return opened(
                with<&Population_cursor::member>(held, held.member + 1U), lattice, count, inner, [&](const Scatter_lattice lit) { return inner.window(lit, view.at, field.jitter, reached); });
        };
        const bool near = part.members > 0.0F && part.slimmest() > 0.0F && metal::distance(view.at, part.center) < metal::length(part.axes[0]) + margin;
        return near ? entered() : with<&Population_cursor::member, &Population_cursor::count>(held, (index + 1U) * levels, 0U);
    };
    const auto centered = [&](const Population_cursor held) __attribute__((always_inline)) {
        const Scattered parent = scatter_element(centers, held.parents.lattice, held.parents.cell(held.parent), 0.0F, read_cluster);
        const bool near = parent.share > 0.0F && parent.gain > 0.0F && metal::distance(view.at, parent.site) < rim * parent.size + margin;
        const Cluster whole = near ? Cluster::of(shape, parent, held.parents.lattice.scale) : Cluster{};
        return with<&Population_cursor::whole, &Population_cursor::parent, &Population_cursor::member, &Population_cursor::wanted, &Population_cursor::count>(
            held, whole, held.parent + 1U, 0U, near ? levels * (1U + knots) : 0U, 0U);
    };
    const auto parented = [&](const Population_cursor held) __attribute__((always_inline)) {
        const Scatter_lattice lattice = scatter_lattice(centers.scatter, scatter_start(centers.scatter) + int(held.stratum - strata));
        const Scatter_band parents = scatter_window(centers, lattice, view.at, [&](const float radius, const float, const Scatter_lattice) { return rim * radius + margin; }, 0.0F);
        return with<&Population_cursor::parents, &Population_cursor::parent, &Population_cursor::stratum, &Population_cursor::count>(held, parents, 0U, held.stratum + 1U, 0U);
    };
    const auto next = [&](const Population_cursor held) __attribute__((always_inline)) {
        return held.member < held.wanted ? gathered(held) : held.parent < held.parents.count ? centered(held) : held.stratum < strata ? spread(held) : parented(held);
    };
    const auto step = [&](const Population_cursor held, const uint index, const T state) __attribute__((always_inline)) {
        const auto visited = [&]() __attribute__((always_inline)) {
            const Scatter_population drawn = held.place.core == 0.0F ? field : with<&Scatter_population::field>(field, held.place.key);
            return scatter_visited(drawn, held.band, index, view.at, view.finest, read, state, paint, Scatter_everywhere{}, held.place);
        };
        return index < held.band.count ? visited() : averaged(state, held.unseen, held.band.lattice, kept.means[level_at(held.band.lattice, held.place.core > 0.0F)]);
    };
    const bool every = view.stratum < 0;
    const uint first = every ? 0U : metal::min(uint(view.stratum), strata);
    const uint last = every || first == strata ? strata + groups : first + 1U;
    return fold_sources(Steps<Most>(), Population_cursor{{}, {}, {}, {}, 0.0F, first, last, 0U, 0U, 0U, 0U}, initial, next, step);
}

template <typename Read>
[[gnu::always_inline]] static inline auto population_crowded(const metal_population_parameters population, const Scattered element, const float clearance, const float contact, const Read read)
    -> bool {
    const auto apart = [&](const float size) { return clearance + contact * (size + element.size); };
    const auto beaten = [&](const bool held, const Scattered other, const float2 offset, const Scatter_lattice) {
        const bool stronger = other.size > element.size || (other.size == element.size && other.key > element.key);
        return held || (stronger && metal::length(offset) < apart(other.size));
    };
    return (clearance > 0.0F || contact > 0.0F)
           && population_fold(population, Population_view{element.site}, [&](const float size, const float, const Scatter_lattice) { return apart(size); }, read, read, false, beaten);
}

// --- [COVERAGE]

static inline auto scatter_disc(const Scattered element, const float2 offset, const float softness, const float pixel) -> float {
    return pixel > 0.0F ? soft_disc_coverage(element.size, offset, softness, float2(pixel)) : float(metal::length(offset) < element.size);
}

template <typename Read>
[[gnu::always_inline]] static inline auto scatter_covered(const metal_scatter_parameters scatter, const float softness, const float2 at, const float pixel, const Read read) -> float {
    const auto reach = [=](const float size, const float, const Scatter_lattice) { return size + M_SQRT1_2_F * pixel; };
    return scatter_fold(scatter, at, reach, 0.0F, read, 0.0F, [&](const float held, const Scattered element, const float2 offset, const Scatter_lattice) {
        return held + (1.0F - held) * metal::saturate(scatter_disc(element, offset, softness, pixel) * element.gain * element.share);
    });
}

// --- [FIELDS]

template <typename Read>
[[gnu::always_inline]] inline auto field_scatter::operator()(const Field_site at, const Read read) const -> Field_sample {
    struct Topmost {
        Scattered element;
        Dual<2> bare;
    };

    const Field_site laid = place(read.placed(read.timed(at, clock), place.basis));
    const float widest = elements.spacing * metal::exp2(float(metal::max(scatter_levels(elements), 1U) - 1U));
    const float2 laps = float2(laid.period.xy) / widest;
    const float2 cells = lanes_of<2, float>([&](const int axis) { return laps[axis] > 0.0F ? metal::max(pattern_repeat_count(laps[axis], metal::floor(laps[axis])), 1.0F) : 0.0F; });
    const float2 stretch = metal::select(float2(1.0F), cells / metal::max(laps, FLT_MIN), cells > 0.0F);
    const metal::float2x2 steps(laid.dx.xy * stretch, laid.dy.xy * stretch);
    const float2 here = laid.point.xy * stretch;
    const float pixel = metal::max(metal::length(steps[0]), metal::length(steps[1]));
    const metal_scatter_parameters moved =
        with<&metal_scatter_parameters::time, &metal_scatter_parameters::travel>(elements, elements.time + laid.time, packed_float2(float2(elements.travel) + laid.time * float2(drift) * stretch));
    const Scatter_population drawn = with<&Scatter_population::period>(Scatter_population(moved), int2(cells * (widest / elements.spacing)));
    const auto reach = [=](const float size, const float, const Scatter_lattice) { return size + M_SQRT1_2_F * pixel; };
    const auto rimmed = [&](const Scattered element, const float2 offset) {
        const auto apart = length(Dual<2>(offset.x, float2(steps[0].x, steps[1].x)), Dual<2>(offset.y, float2(steps[0].y, steps[1].y)));
        const float width = softness * element.size;
        const float covered = scatter_disc(element, offset, softness, pixel);
        const Dual<2> rim = (1.0F - smoothstep(element.size - width - 0.5F * pixel, element.size + 0.5F * pixel, apart)) * metal::saturate(safe_div(element.size, pixel, 1.0F));
        return with<&Dual<2>::value, &Dual<2>::variance>(rim, covered, covered * (1.0F - covered) * metal::saturate(1.0F - safe_div(width, pixel)));
    };
    const Topmost found =
        scatter_fold(drawn, here, reach, 0.0F, Scatter_plain{}, Topmost{Scattered{}, Dual<2>(1.0F)}, [&](const Topmost held, const Scattered element, const float2 offset, const Scatter_lattice) {
            const Dual<2> rim = rimmed(element, offset);
            const Dual<2> open = held.bare * (1.0F - rim * metal::saturate(element.gain * element.share));
            return rim.value > 0.0F ? Topmost{element, open} : held;
        });
    const auto covered = [&] {
        const Dual<2> whole = beyond_slope(1.0F - found.bare);
        return Field_sample(whole, Dual<2>(found.element.gain * found.element.share), Dual<2>(found.element.draw.z), Dual<2>(found.element.age));
    };
    const auto within = [&] {
        const Facing facing(scatter_attitude(moved, found.element, float2(0.0F)), 0.0F);
        const float share = safe_div(1.0F, found.element.size);
        const float2 middle = share * facing.local(here - found.element.site);
        const metal::float2x2 axes(share * facing.local(steps[0]), share * facing.local(steps[1]));
        return Field_sample(Dual<2>(middle.x, float2(axes[0].x, axes[1].x)), Dual<2>(middle.y, float2(axes[0].y, axes[1].y)), Dual<2>(found.element.draw.z), Dual<2>(found.element.size));
    };
    const auto answered = [&]() -> Field_sample {
        switch (reading) {
        case field_scatter_reading_covered:
            return covered();
        case field_scatter_reading_within:
            return within();
        }
    };
    return elements.spacing > 0.0F ? answered() : Field_sample();
}

#endif
