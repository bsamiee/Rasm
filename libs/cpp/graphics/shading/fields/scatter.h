#pragma once

#include "field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/sequences.h"
#include "noise.h"
#include "repeats.h"
#include "shapes.h"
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

typedef struct SUBJECT(pattern) metal_attitude_parameters {
    packed_float3 turn PARAMETER(parameter_unit_radian, -__FLT_MAX__, __FLT_MAX__, "Heading in the plane, tilt out of it and spin about the element's own axis") USUAL(-3.1415927F, 3.1415927F)
        LANES("heading", "tilt", "spin");
    packed_float3 spread PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Farthest an element departs from each angle to either side") LANES("heading", "tilt", "spin");
    packed_float3 rate PARAMETER(parameter_unit_radian_per_second, 0.0F, __FLT_MAX__, "Fastest tumble about each axis") LANES("heading", "tilt", "spin");
} metal_attitude_parameters;

typedef struct SUBJECT(pattern) metal_scatter_parameters {
    float density PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of cells that hold an element. Few elements over fine cells fall at random, a full lattice is even. Where a field gives it, the radius or the light, it takes these for the most");
    float size PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Radius a draw of 1 takes");
    float gain PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Light or weight a draw of 1 takes") USUAL(0.0F, 4.0F);
    float attractor PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Follows the field from 0 to 1 that pulls elements up its slope, 0 for none");
    metal_distribution_parameters size_spread MEANING("Law of radii");
    metal_distribution_parameters gain_spread MEANING("Law of light or weight");
    metal_table_texture sites MEANING("Periodic tile of relaxed offsets and ranks in place of hashed ones");
    metal_table_texture stream MEANING("Directions elements align to, over the frame");
    metal_attitude_parameters attitude;
    packed_float4 ranks PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Correlation of size, gain, tint and phase with rank. Wider cells hold the rarer ranks") LANES("size", "gain", "tint", "phase");
    metal_seed_parameters seed;
    packed_float2 variation PARAMETER(parameter_unit_stop, 0.0F, __FLT_MAX__, "Farthest an element departs in radius and in gain, whatever its rank") USUAL(0.0F, 4.0F) LANES("size", "gain");
    packed_float2 travel PARAMETER(parameter_unit_drawing, -__FLT_MAX__, __FLT_MAX__, "Distance the field has moved");
    packed_float2 fall PARAMETER(parameter_unit_drawing, -__FLT_MAX__, __FLT_MAX__, "Distance a constant acceleration carries an element over its life");
    float spacing PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Distance between cells of the finest level");
    float separation PARAMETER(
        parameter_unit_drawing, 0.0F, __FLT_MAX__, "Least distance between two elements of a level. At the spacing they stand still in the middle of their cells, counted from the origin");
    float evenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of chance taken out of which cells hold an element");
    float attraction PARAMETER(parameter_unit_drawing, -__FLT_MAX__, __FLT_MAX__, "Farthest an element moves toward the attractor, or away from it when negative");
    float alignment PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the stream's direction an element's heading takes");
    float launch PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Distance an element flies along its heading over its life");
    float wander PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Farthest an element drifts about its place");
    float wander_rate PARAMETER(parameter_unit_hertz, 0.0F, __FLT_MAX__, "Turns that drift takes a second");
    float lifetime PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time before another element takes the place, 0 for never");
    float onset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its life an element takes to appear, the rest spent fading");
    float time PARAMETER(parameter_unit_second, -__FLT_MAX__, __FLT_MAX__, "Moment evaluated");
    float fade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Range of density over which an element appears");
    float zoom PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Levels the view has flown past");
    float parallax PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Doublings of travel from one level to the next");
    float recession PARAMETER(parameter_unit_one, 1.0F, __FLT_MAX__, "Distance of each layer over the one before it");
    uint32_t levels PARAMETER(parameter_unit_one, 0, metal_scatter_levels, "Levels of cells, each twice as wide as the level before it and holding a quarter of its elements");
    uint32_t layers PARAMETER(parameter_unit_one, 0, metal_scatter_layers, "Copies of the field in depth, each farther, smaller and slower");
    uint32_t flying MEANING("Levels wrap as the view flies past them");
} metal_scatter_parameters;

typedef struct SUBJECT(pattern) metal_cluster_parameters {
    float core PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius of the dense center as a share of the cluster's");
    float falloff PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Exponent of density beyond the core. 0 is even, 1 a globular halo, 2 a Plummer sphere") USUAL(0.0F, 4.0F);
    float flattening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest shortening of one axis");
    float segregation PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Halvings of the core from one level to the next, so bright members sink");
    float knots PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of members held in smaller clusters inside");
    float knot_radius PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius of those as a share of the cluster's");
    float edge PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Outer share of the radius over which members thin to none");
    uint32_t knot_count PARAMETER(parameter_unit_one, 0, metal_cluster_knots, "Smaller clusters inside each cluster");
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

typedef enum __attribute__((enum_extensibility(closed))) field_scatter_reading : uint32_t {
    field_scatter_reading_covered MEANING("Share of the pixel elements cover, each as far as its gain, then the gain, draw and age of the one on top"),
    field_scatter_reading_within MEANING("Place inside the element on top along its own axes, in shares of its radius from its middle, then its draw and its radius, all 0 where none stands")
} field_scatter_reading;

typedef struct SUBJECT(pattern) field_scatter {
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
static_assert(sizeof(metal_scatter_parameters) == 256U && alignof(metal_scatter_parameters) == 8U);
static_assert(sizeof(metal_cluster_parameters) == 32U && alignof(metal_cluster_parameters) == 4U);
static_assert(sizeof(metal_population_parameters) == 544U && alignof(metal_population_parameters) == 8U);
static_assert(sizeof(field_scatter) == 304U && alignof(field_scatter) == 8U && __builtin_offsetof(field_scatter, clock) == 284U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VISITS]

static inline float metal_cluster_grown(const float core, const float falloff, const float radius) {
    const float extent = __builtin_logf(1.0F + radius * radius / (core * core));
    const float turn = (falloff - 1.0F) * extent;
    return __builtin_fabsf(turn) < __builtin_sqrtf(__FLT_EPSILON__) ? extent : (1.0F - __builtin_expf(-turn)) / (falloff - 1.0F);
}

#ifndef __METAL_VERSION__
#pragma clang unsafe_buffer_usage begin

static inline float metal_scatter_end(const float number, const metal_distribution_parameters law, const float stops, const float side) {
    const float draw = law.law == metal_distribution_code_fixed ? 1.0F : side > 0.0F ? law.most : law.least;
    return number * draw * __builtin_exp2f(side * __builtin_fabsf(stops));
}

static inline float metal_scatter_stray(const metal_scatter_parameters scatter) {
    return __builtin_fabsf(scatter.attraction) + scatter.wander + (scatter.lifetime > 0.0F ? scatter.launch + __builtin_hypotf(scatter.fall.x, scatter.fall.y) : 0.0F);
}

static inline float metal_scatter_places(const metal_scatter_parameters scatter, const float cells) {
    const float jitter = scatter.sites.handle != 0U ? 2.0F : scatter.separation < scatter.spacing ? 1.0F - scatter.separation / scatter.spacing : 0.0F;
    const float side = __builtin_floorf(2.0F * cells + jitter) + 1.0F;
    return side * side;
}

MEANING("Places a point of the field asks for elements, counted before anything is drawn") static inline metal_population_visits metal_population_visited(
    const metal_population_parameters population, const metal_population_reach reach) {
    const metal_scatter_parameters elements = population.elements;
    const metal_scatter_parameters clusters = population.clusters;
    const metal_cluster_parameters shape = population.cluster;
    const float finest = __builtin_sqrtf(__FLT_EPSILON__);
    const float faded = elements.density > elements.fade ? elements.density - 0.5F * elements.fade : 0.5F * elements.density * elements.density / elements.fade;
    const float present = faded * (elements.lifetime > 0.0F ? 0.636619772F : 1.0F);
    const float stray = metal_scatter_stray(elements);
    const float largest = metal_scatter_end(clusters.size, clusters.size_spread, clusters.variation.x, 1.0F);
    const float smallest = metal_scatter_end(clusters.size, clusters.size_spread, clusters.variation.x, -1.0F);
    const float most = metal_scatter_end(clusters.gain, clusters.gain_spread, clusters.variation.y, 1.0F);
    const float fewest = metal_scatter_end(clusters.gain, clusters.gain_spread, clusters.variation.y, -1.0F);
    const uint32_t knots = shape.knots > 0.0F ? shape.knot_count : 0U;
    const uint32_t flown = elements.flying != 0U ? 1U : 0U;
    const uint32_t steps = elements.levels + flown;
    metal_population_visits visits = {0.0F, 0.0F, 0.0F};
    for (uint32_t stratum = 0U; elements.levels > 0U && stratum < steps * elements.layers; stratum++) {
        const uint32_t step = stratum % steps;
        const int32_t level = STATIC_CAST(int32_t, step > flown ? step - flown : 0U);
        const float scale = __builtin_powf(elements.recession, -STATIC_CAST(float, stratum / steps));
        const float cell = elements.spacing * scale * __builtin_exp2f(STATIC_CAST(float, step) - STATIC_CAST(float, flown));
        const float shown = scale * (stray + (reach.levels[level])) + reach.margin;
        visits.elements += 2.0F + (present < reach.crowd * cell * cell ? metal_scatter_places(elements, shown / cell) : 0.0F);
    }
    float margin = 0.0F;
    for (int32_t level = 0; level < STATIC_CAST(int32_t, elements.levels); level++) {
        margin = __builtin_fmaxf(margin, stray + (reach.levels[level]) + reach.margin);
    }
    for (uint32_t stratum = 0U; elements.levels > 0U && stratum < clusters.levels * clusters.layers; stratum++) {
        const float scale = __builtin_powf(clusters.recession, -STATIC_CAST(float, stratum / clusters.levels));
        const float shown = scale * (metal_scatter_stray(clusters) + (knots > 0U ? 1.0F + shape.knot_radius : 1.0F) * largest) + margin;
        const float places = metal_scatter_places(clusters, shown / (clusters.spacing * scale * __builtin_exp2f(STATIC_CAST(float, stratum % clusters.levels))));
        visits.clusters += 1.0F + places;
        for (uint32_t part = 0U; part < (knots > 0U ? 2U : 1U) * elements.levels; part++) {
            const bool knotted = part >= elements.levels;
            const int32_t level = STATIC_CAST(int32_t, part % elements.levels);
            const float share = knotted ? shape.knots / STATIC_CAST(float, knots) : knots > 0U ? 1.0F - shape.knots : 1.0F;
            const float extent = scale * (knotted ? shape.knot_radius : 1.0F);
            const float core = shape.core > finest ? shape.core : finest;
            const float kept = 0.5F * (metal_cluster_grown(core, shape.falloff, 1.0F - 0.5F * shape.edge) + metal_cluster_grown(core, shape.falloff, 1.0F - shape.edge))
                               / metal_cluster_grown(core, shape.falloff, 1.0F);
            const float strata = elements.density * (4.0F - __builtin_exp2f(2.0F - 2.0F * STATIC_CAST(float, elements.levels))) / 3.0F;
            const float crowd = 3.1415927F * strata * __builtin_exp2f(2.0F * STATIC_CAST(float, level)) / share;
            const float center = __builtin_fmaxf(core * __builtin_exp2f(-shape.segregation * STATIC_CAST(float, level)), __builtin_sqrtf(__FLT_MIN__));
            const float whole = metal_cluster_grown(center, shape.falloff, 1.0F);
            const float wide = center * extent * largest;
            const float crowds = present * fewest / (reach.crowd * crowd * whole * wide * wide);
            const float averaged = crowds > 1.0F ? center * __builtin_sqrtf(__builtin_powf(crowds, 1.0F / shape.falloff) - 1.0F) : 0.0F;
            const float open = averaged < 1.0F - shape.edge ? averaged : 1.0F - shape.edge;
            const float near = (scale * (stray + (reach.levels[level])) + reach.margin) / (extent * (1.0F - shape.flattening) * smallest);
            const float inner = open > 1.5F * near ? open - near : 0.5F * near;
            const float inside = metal_cluster_grown(center, shape.falloff, inner) / whole;
            const float width = near * __builtin_sqrtf(inside < 1.0F ? inside : 1.0F) / inner;
            const float cells = __builtin_sqrtf(most / (kept * crowd));
            visits.members += places * (knotted ? STATIC_CAST(float, knots) : 1.0F) * (2.0F + metal_scatter_places(elements, (width < 1.0F ? width : 1.0F) * cells));
        }
    }
    return visits;
}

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

struct Scatter_element {
    float4 draw;
    float2 site;
    float size;
    float gain;
    float magnitude;
    float share;
    float age;
    uint key;

    auto disc(const float2 offset, const float softness, const float pixel) const -> float {
        return pixel > 0.0F ? soft_disc_coverage(size, offset, softness, float2(pixel)) : float(metal::length(offset) < size);
    }
};

struct Scatter_numbers {
    float density;
    float size;
    float gain;
    float attractor;
};

struct Scatter_plain {
    auto operator()(const metal_scatter_parameters& scatter, const float2) const -> Scatter_numbers { return {scatter.density, scatter.size, scatter.gain, scatter.attractor}; }

    auto operator()(const metal_table_texture, const float2) const -> float2 { return float2(0.0F); }
};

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

// --- [SCATTER]

struct Scatter {
private:
    friend struct Population;

    struct Cohort {
        uint index = 0U;
        float phase = 0.0F;
    };

    struct Even {
        auto operator()(const float2 place) const -> float2 { return place; }

        auto share(const float2) const -> float { return 1.0F; }
    };

    struct Band {
        Scatter_lattice lattice;
        Cell_window<2> window;
        float2 target;
        float slope;
        float across;
        bool major_x;
        uint width;
        uint count;

        auto cell(const uint index) const -> int2 {
            const int2 step = cell_at(index, uint2(width, metal_scatter_cells));
            const int column = window.low.x + step.y;
            const float low = metal::ceil(metal::nextafter(metal::fma(float(column) - target.x, slope, target.y) - across, -INFINITY));
            const int2 found(column, metal::max(window.low.y, int(metal::max(low, float(window.low.y)))) + step.x);
            return major_x ? found : found.yx;
        }
    };

public:
    metal_scatter_parameters settings;
    Distribution size;
    Distribution gain;
    float jitter;
    uint field;
    Cohort cohort;
    int2 period MEANING("Cells of the finest level after which its places repeat, 0 for never") = int2(0);

    [[gnu::always_inline]] Scatter(const metal_scatter_parameters given)
        : settings(given),
          size(given.size_spread),
          gain(given.gain_spread),
          jitter(metal::is_null_texture(given.sites) ? 1.0F - metal::saturate(safe_div(given.separation, given.spacing)) : 2.0F),
          field(branch(seeded(given.seed), 1U)),
          cohort(timed(given.time, given.lifetime)) {}

    static auto even_rank(const float random, const int3 cell, const uint stream, const float evenness) -> float {
        const auto ordered = [&] {
            const float strata = even_strata(as_type<uint2>(cell.xy), branch(stream, as_type<uint>(cell.z)));
            return trapezoid_cdf(metal::mix(random, strata, evenness), float2(1.0F - evenness, evenness));
        };
        return evenness > 0.0F ? ordered() : random;
    }

    // --- [LATTICES]

    auto levels() const -> uint { return metal::min(settings.levels, uint(metal_scatter_levels)); }

    [[gnu::always_inline]] auto lattice(const int stratum) const -> Scatter_lattice {
        const int strata = int(levels()) - start();
        const int behind = layers() > 1 ? layers() - 1 - (stratum - start()) / strata : 0;
        const int level = layers() > 1 ? start() + (stratum - start()) % strata : stratum;
        const float zoom = settings.flying != 0U ? settings.zoom : 0.0F;
        const float depth = float(level) + phase();
        const float scale = recession(behind);
        const float cell = settings.spacing * metal::fast::exp2(depth) * scale;
        const int layer = as_type<int>(uint(level) - wrap_hash_cell<uint>(metal::floor(zoom)) + (uint(behind) << 16U));
        const float2 shift = settings.separation < settings.spacing ? unit_draws(int4(layer, 0, 0, 0), branch(seeded(settings.seed), 0U)).xy : float2(0.0F);
        const Lattice<2> point = lattice_at(float2(settings.travel), metal::fast::exp2(settings.parallax * depth) * scale / cell).shifted(-shift);
        const float share = metal::select(1.0F - phase() * float(level + 1 == int(levels())), phase(), level < 0);
        return {point.local * cell, point.cell, cell, depth, share, layer, scale, scale * margin(), cell};
    }

    // --- [ELEMENTS]

    template <typename Read, typename Place = Even>
    [[gnu::always_inline]] auto element(const Scatter_lattice level, const int2 cell, const float finest, const Read read, const Place place = {}) const -> Scatter_element {
        const int2 whole = int2(metal::rint(float2(period) * (settings.spacing / level.cell)));
        const int3 key = int3(wrapped_cell<true>(as_type<int2>(as_type<uint2>(cell) - as_type<uint2>(level.shift)), whole), level.layer);
        const bool living = settings.lifetime > 0.0F;
        const float turn = living ? cohort.phase + unit_draws(int4(key, -1), field).x : 0.0F;
        const float cycle = metal::floor(turn);
        const float age = turn - cycle;
        const uint4 words = hashed(int4(key, as_type<int>(cohort.index + uint(int(cycle)))), field);
        const float4 draws = unit_draws(words);
        const auto stored = [&] { return texel(settings.sites, key.xy, metal_wrap_mode_code_periodic, metal_wrap_mode_code_periodic).xyz; };
        const auto hashed_site = [&] { return float3(jitter * (draws.xy - 0.5F), even_rank(draws.z, key, field, settings.evenness)); };
        const float3 offset = metal::is_null_texture(settings.sites) ? hashed_site() : stored();
        const float2 raw = metal::fma(float2(level.cell), float2(cell) + 0.5F + offset.xy, level.origin);
        const auto moved = [&] {
            const float2 placed = place(raw);
            const auto flown = [&] { return (settings.launch * age) * bearing(heading(stream(read, placed), unit_draws(words.x, 0U, 1U).x)) + age * age * float2(settings.fall); };
            const float2 wandered = settings.wander > 0.0F ? settings.wander * wandering(settings.time, settings.wander_rate, words.x) : float2(0.0F);
            return placed + pulled(read, placed) + level.scale * ((living ? flown() : float2(0.0F)) + wandered);
        };
        const float open = offset.z < settings.density ? place.share(raw) : 0.0F;
        const float2 site = open <= 0.0F ? raw : level.margin == 0.0F ? place(raw) : moved();
        const auto standing = [&](const float excess, const Scatter_numbers there) __attribute__((always_inline)) -> Scatter_element {
            const float2 ends = tails(level.depth);
            const float tail = metal::mix(ends.x, ends.y, draws.w);
            const uint4 second = pcg(words);
            const float4 draw = unit_draws(second);
            const float4 ranks(settings.ranks);
            const float4 own = metal::any(metal::abs(ranks.xy) < 1.0F) || metal::any(float2(settings.variation) != 0.0F) ? unit_draws(pcg(second)) : float4(0.5F);
            const float2 values = metal::max(float2(there.size, there.gain), 0.0F) * metal::fast::exp2((2.0F * own.zw - 1.0F) * float2(settings.variation));
            const float4 places = correlated(tail, float4(own.xy, 1.0F - draw.xy), ranks);
            const float2 scaled = values * float2(size(places.x) * level.scale, gain(places.y));
            const float radius = metal::max(scaled.x, finest);
            const float kept = radius > 0.0F ? scaled.x / radius : 0.0F;
            const float onset = metal::saturate(settings.onset);
            const float envelope = !living ? 1.0F : age < onset ? metal::sinpi(0.5F * age / onset) : metal::cospi(0.5F * (age - onset) / (1.0F - onset));
            const float held = settings.fade > 0.0F ? metal::saturate(excess / settings.fade) : 1.0F;
            return {float4(1.0F - places.zw, draw.zw), site, radius, scaled.y * kept * kept, -0.5F * metal::log2(tail), held * envelope * level.share, age, words.x};
        };
        const auto entered = [&]() __attribute__((always_inline)) {
            const Scatter_numbers there = read(settings, site);
            const float excess = there.density * open - offset.z;
            return excess > 0.0F ? standing(excess, there) : Scatter_element{};
        };
        return open > 0.0F ? entered() : Scatter_element{};
    }

    template <typename Read>
    [[gnu::always_inline]] auto element(const float2 point, const float rank, const float finest, const Read read) const -> Scatter_element {
        const float most = float(levels());
        const float level = metal::min(-0.5F * metal::log2(1.0F - rank * (1.0F - metal::exp2(-2.0F * most))), most - 1.0F);
        const Scatter_lattice held = lattice(int(level));
        return element(held, int2(metal::floor((point - held.origin) / held.cell)), finest, read);
    }

    template <typename Read>
    [[gnu::always_inline]] auto attitude(const Scatter_element element, const Read read) const -> float4 {
        const metal_attitude_parameters held = settings.attitude;
        const float3 draw = unit_draws(element.key, 0U, 1U).xyz;
        const float3 pace = unit_draws(element.key, 0U, 2U).xyz;
        const float2 still = float3(held.turn).yz + (2.0F * draw.yz - 1.0F) * float3(held.spread).yz;
        const float3 half_turn = 0.5F * (float3(heading(stream(read, element.site), draw.x), still) + settings.time * (2.0F * pace - 1.0F) * float3(held.rate));
        const float2 tilt = bearing(half_turn.y);
        return float4(tilt.y * bearing(half_turn.x - half_turn.z), tilt.x * bearing(half_turn.x + half_turn.z).yx);
    }

    // --- [EXPECTATIONS]

    [[gnu::always_inline]] auto moments(const Scatter_lattice level) const -> float2 {
        const float2 stops = M_LN2_F * float2(2.0F, 1.0F) * float2(settings.variation);
        const float2 spread = safe_div(metal::sinh(stops), stops, float2(1.0F));
        const auto ranked = [&](const float tail) {
            const float area = correlated_mean(tail, settings.ranks.x, [&](const float at) {
                const float radius = size(at);
                return radius * radius;
            });
            return float2(area, area * correlated_mean(tail, settings.ranks.y, [&](const float at) { return gain(at); }));
        };
        const float2 sums = metal::all(float2(settings.ranks.x, settings.ranks.y) == 0.0F) ? ranked(0.5F) : tail_mean(tails(level.depth), ranked);
        return spread * float2(sums.x * level.scale * level.scale, safe_div(sums.y, sums.x));
    }

    template <typename Tint>
    [[gnu::always_inline]] auto tint(const Scatter_lattice level, const Tint color) const -> decltype(color(0.0F)) {
        const auto ranked = [&](const float tail) { return correlated_mean(tail, settings.ranks.z, [&](const float at) { return color(1.0F - at); }); };
        return settings.ranks.z == 0.0F ? ranked(0.5F) : tail_mean(tails(level.depth), ranked);
    }

    auto facing() const -> float {
        const float turned = settings.attitude.turn.y;
        const float spread = metal::abs(settings.attitude.spread.y) + metal::abs(settings.time * settings.attitude.rate.y);
        const auto swept = [](const float tilt) {
            const float turns = metal::rint(tilt * M_1_PI_F);
            return 2.0F * turns + metal::sin(tilt - M_PI_F * turns);
        };
        return spread > metal::sqrt(FLT_EPSILON) ? (swept(turned + spread) - swept(turned - spread)) / (2.0F * spread) : metal::abs(metal::cos(turned));
    }

    // --- [TRAVERSAL]

    template <typename T, typename Reach, typename Read, typename Paint>
    [[gnu::always_inline]] auto fold(const float2 at, const Reach reach, const float finest, const Read read, const T initial, const Paint paint) const -> T {
        const auto opened = [&](const uint stratum) __attribute__((always_inline)) { return window(lattice(start() + int(stratum)), at, reach, finest); };
        return fold_groups(Steps<metal_scatter_visits>(), strata(), initial, opened, [&](const Band plan, const uint index, const T held) __attribute__((always_inline)) {
            return visited(plan, index, at, finest, read, held, paint);
        });
    }

private:
    static auto timed(const float time, const float lifetime) -> Cohort {
#pragma METAL fp math_mode(safe)
        constexpr int bits = metal::numeric_limits<uint>::digits / 2;
        const auto turned = [&] {
            const float epoch = metal::ldexp(lifetime, bits);
            const float whole = coordinate_remainder(metal::abs(time), metal::ldexp(epoch, bits));
            const float partial = coordinate_remainder(whole, epoch);
            const float remainder = coordinate_remainder(partial, lifetime);
            const uint turn = (uint(metal::rint((whole - partial) / epoch)) << bits) + uint(metal::rint((partial - remainder) / lifetime));
            return Cohort{time < 0.0F ? 0U - turn : turn, metal::copysign(remainder / lifetime, time)};
        };
        return lifetime > 0.0F && metal::isfinite(time) ? turned() : Cohort{};
    }

    [[gnu::noinline]] static auto even_strata(const uint2 cell, const uint stream) -> float { return sample_sequence(cell, 0U, stream)(0U).square.x; }

    [[gnu::noinline]] static auto wandering(const float time, const float rate, const uint key) -> float2 {
        const auto phase = lattice_at(time, rate);
        return metal::clamp(float2(perlin_noise(phase, key), perlin_noise(phase, ~key)), -M_SQRT1_2_F, M_SQRT1_2_F);
    }

    template <typename Value>
    static auto correlated_mean(const float tail, const float correlation, const Value value) -> decltype(value(0.0F)) {
        return metal::abs(correlation) >= 1.0F ? value(correlated(tail, tail, correlation)) : tail_mean(float2(0.0F, 1.0F), [&](const float own) { return value(correlated(tail, own, correlation)); });
    }

    auto layers() const -> int { return int(metal::min(metal::max(settings.layers, 1U), uint(metal_scatter_layers))); }

    auto phase() const -> float { return settings.flying != 0U ? metal::fract(settings.zoom) : 0.0F; }

    auto start() const -> int { return -int(phase() > 0.0F); }

    auto strata() const -> uint {
        const bool held = settings.levels > 0U && settings.spacing > 0.0F && settings.density > 0.0F;
        return held ? uint((int(levels()) - start()) * layers()) : 0U;
    }

    auto recession(const int behind) const -> float { return behind > 0 ? metal::powr(settings.recession, -float(behind)) : 1.0F; }

    auto margin() const -> float { return metal::abs(settings.attraction) + settings.wander + (settings.lifetime > 0.0F ? settings.launch + metal::length(float2(settings.fall)) : 0.0F); }

    auto tails(const float depth) const -> float2 {
        const float rarest = metal::exp2(-2.0F * float(metal::max(settings.levels, 1U)));
        return metal::saturate((metal::exp2(-2.0F * (depth + float2(1.0F, 0.0F))) - rarest) / (1.0F - rarest));
    }

    [[gnu::always_inline]] auto most(const Scatter_lattice level) const -> float2 {
        const float2 ends = tails(level.depth);
        const auto largest = [&](const Distribution law, const float correlation) { return law(correlation >= 1.0F ? ends.x : correlation <= -1.0F ? 1.0F - ends.y : 0.0F); };
        const float2 limits = metal::max(float2(settings.size, settings.gain), 0.0F) * metal::exp2(metal::abs(float2(settings.variation)));
        return limits * float2(largest(size, settings.ranks.x), largest(gain, settings.ranks.y)) * float2(level.scale, 1.0F);
    }

    auto present(const float dense) const -> float {
        const auto risen = [&](const float filled) {
            const float rim = metal::min(filled, settings.fade);
            return filled - rim * (1.0F - 0.5F * safe_div(rim, settings.fade));
        };
        const float2 filled = metal::max(float2(dense, dense - 1.0F), 0.0F);
        return (risen(filled.x) - risen(filled.y)) * (settings.lifetime > 0.0F ? M_2_PI_F : 1.0F);
    }

    template <typename Read>
    auto stream(const Read read, const float2 site) const -> float2 {
        return settings.alignment > 0.0F && !metal::is_null_texture(settings.stream) ? read(settings.stream, site) : float2(0.0F);
    }

    auto heading(const float2 along, const float draw) const -> float {
        const bool aligned = settings.alignment > 0.0F && metal::any(along != 0.0F);
        const float spread = (2.0F * draw - 1.0F) * settings.attitude.spread.x;
        return settings.attitude.turn.x + (aligned ? metal::precise::atan2(along.y, along.x) + (1.0F - settings.alignment) * spread : spread);
    }

    template <typename Read>
    [[gnu::always_inline]] auto pulled(const Read read, const float2 site) const -> float2 {
        const auto drawn = [&] {
            const float2 slope = central_difference([&](const float2 at) { return read(settings, at).attractor; }, site, settings.spacing) / (2.0F * settings.spacing);
            const float steep = metal::length(slope);
            const auto toward = [&] {
                const float level = read(settings, site).attractor;
                const float remaining = settings.attraction > 0.0F ? 1.0F - level : level;
                return slope * (metal::copysign(metal::min(metal::abs(settings.attraction), remaining / steep), settings.attraction) / steep);
            };
            return steep > 0.0F ? toward() : float2(0.0F);
        };
        return settings.attraction != 0.0F && settings.attractor != 0.0F ? drawn() : float2(0.0F);
    }

    [[gnu::always_inline]] static auto window(
        const Scatter_lattice level, const float2 at, const float2 low, const float2 high, const float jitter, const float2 axis = float2(0.0F), const float width = 0.0F) -> Band {
        const float2 point = (at - level.origin) / level.cell - 0.5F;
        const float margin = 0.5F * jitter + level.margin / level.cell;
        const int2 first = int2(metal::ceil(metal::nextafter(point + low / level.cell - margin, float2(-INFINITY))));
        const int2 last = int2(metal::floor(metal::nextafter(point + high / level.cell + margin, float2(INFINITY))));
        const bool swept = metal::any(axis != 0.0F);
        const bool major_x = !swept || metal::abs(axis.x) > metal::abs(axis.y);
        const float2 major = major_x ? axis : axis.yx;
        const float across = swept ? (width / level.cell + margin * (metal::abs(axis.x) + metal::abs(axis.y))) / metal::abs(major.x) : INFINITY;
        const auto cells = Cell_window<2>::between(major_x ? first : first.yx, major_x ? last : last.yx, metal_scatter_cells);
        const uint wide = metal::min(cells.extent.y, Steps<metal_scatter_cells>(2.0F * across + 2.0F).count);
        return {level, cells, major_x ? point : point.yx, swept ? major.y / major.x : 0.0F, across, major_x, wide, level.share > 0.0F ? cells.extent.x * wide : 0U};
    }

    template <typename Reach>
    [[gnu::always_inline]] auto window(const Scatter_lattice level, const float2 at, const Reach reach, const float finest) const -> Band {
        const float2 limits = most(level);
        const float spread = reach(metal::max(limits.x, finest), limits.y, level);
        return window(level, at, float2(-spread), float2(spread), jitter);
    }

    template <typename T, typename Read, typename Paint, typename Place = Even>
    [[gnu::always_inline]] auto visited(const Band plan, const uint index, const float2 at, const float finest, const Read read, const T held, const Paint paint, const Place place = {}) const -> T {
        const Scatter_element found = element(plan.lattice, plan.cell(index), finest, read, place);
        return found.share > 0.0F ? paint(held, found, at - found.site, plan.lattice) : held;
    }
};

// --- [POPULATIONS]

struct Population_view {
    float2 at;
    float area = 0.0F;
    float crowding = 0.0F;
    float finest = 0.0F;
    int stratum MEANING("Level and layer walked alone, the clusters one past the last. Below 0 for all") = -1;
};

struct Population {
private:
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

        static auto of(const metal_cluster_parameters shape, const Scatter_element parent, const float scale) -> Cluster {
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

        [[gnu::always_inline]] auto lattice(const Scatter drawn, const uint level) const -> Scatter_lattice {
            const float strata = (1.0F - metal::exp2(-2.0F * float(drawn.settings.levels))) / (1.0F - metal::exp2(-2.0F));
            const float cell = metal::sqrt(M_PI_F * drawn.settings.density * strata / members) * metal::exp2(float(level));
            const float2 shift = unit_draws(key, level, 1U).xy;
            return Scatter_lattice{-shift * cell, int2(0), cell, float(level), presence, int(level), scale, scale * drawn.margin(), cell * slimmest() / stretch(0.0F)};
        }

        auto window(const Scatter_lattice lattice, const float2 at, const float jitter, const float reach) const -> Scatter::Band {
            const float2 place = local(at);
            const float radius = metal::length(place);
            const float near = (reach + lattice.margin) / slimmest();
            const float width = metal::min(near * stretch(metal::max(radius - near, 0.5F * near)), enclosed(radius) + enclosed(radius + near));
            const float2 even = place * stretch(radius);
            const Scatter_lattice still = with<&Scatter_lattice::margin, &Scatter_lattice::share>(lattice, 0.0F, radius > 1.0F + near ? 0.0F : lattice.share);
            return with<&Scatter::Band::lattice>(Scatter::window(still, even, metal::max(-width, -1.0F - even), metal::min(width, 1.0F - even), jitter), lattice);
        }
    };

    struct Cursor {
        Scatter::Band band;
        Scatter::Band parents;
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
    struct Levels {
        static constexpr constant uint count = 2U * metal_scatter_levels + 1U;
        metal::array<float2, count> bounds;
        metal::array<Mean, count> means;
    };

    struct Still {
        auto operator()(const Scatter_lattice) const -> float2 { return float2(0.0F); }
    };

    struct Resolved {
        auto operator()(const Scatter_lattice) const -> bool { return false; }

        template <typename T, typename Mean>
        auto operator()(const T held, const float, const Scatter_lattice, const Mean) const -> T {
            return held;
        }
    };

public:
    metal_population_parameters settings;

    template <uint Most = metal_population_budget,
        typename T,
        typename Reach,
        typename Read,
        typename Read_cluster,
        typename Paint,
        typename Mean = Resolved,
        typename Average = Resolved,
        typename Sweep = Still>
    [[gnu::always_inline]] auto fold(const Population_view view,
        const Reach reach,
        const Read read,
        const Read_cluster read_cluster,
        const T initial,
        const Paint paint,
        const Mean mean = {},
        const Average averaged = {},
        const Sweep sweep = {}) const -> T {
        const metal_cluster_parameters shape = settings.cluster;
        const Scatter field(settings.elements);
        const Scatter centers(settings.clusters);
        const uint levels = field.levels();
        const uint strata = field.strata();
        const uint knots = Steps<metal_cluster_knots>(shape.knots > 0.0F ? shape.knot_count : 0U).count;
        const float rim = knots > 0U ? 1.0F + shape.knot_radius : 1.0F;
        const float dense = field.present(read(field.settings, view.at).density);
        const uint groups = strata > 0U ? centers.strata() : 0U;
        const float phase = field.phase();
        const uint flying = uint(phase > 0.0F);
        const uint own = levels + flying;
        const auto kept = [&] {
            const float farthest = field.recession(field.layers() - 1);
            const bool shared = metal::all(metal::abs(float4(field.settings.ranks).xy) < 1.0F);
            Levels<decltype(mean(Scatter_lattice{}))> found{};
            each(Steps<decltype(found)::count>(own + (groups > 0U && phase > 0.0F ? levels : 0U)), [&](const uint index) {
                const Scatter_lattice level{.depth = index < own ? float(index) - float(flying) + phase : float(index - own)};
                const float cell = field.settings.spacing * metal::fast::exp2(level.depth) * farthest;
                const bool clustered = groups > 0U && (phase == 0.0F || index >= own);
                const bool crowded = view.crowding > 0.0F && (clustered || dense / (cell * cell) * view.area > view.crowding);
                found.bounds[index] = shared && index > 0U ? found.bounds[0] : field.most(level);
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
            const Scatter_lattice open = field.lattice(int(level));
            const Scatter_lattice pitched = with<&Scatter_lattice::pitch>(open, open.pitch > 0.0F ? open.pitch : settings.clusters.spacing);
            return spread_at(pitched, false) + metal::length(sweep(pitched));
        };
        const float margin = groups > 0U ? field.margin() + metal::max(widened(0U), widened(levels - 1U)) : 0.0F;
        const auto opened = [&](const Cursor held, const Scatter_lattice whole, const float count, const Cluster place, const auto window) __attribute__((always_inline)) {
            const float share = view.crowding > 0.0F ? metal::saturate(2.0F - count * view.area / view.crowding) : 1.0F;
            const Scatter::Band band = window(with<&Scatter_lattice::share>(whole, whole.share * share));
            const float unseen = count * (1.0F - share) * whole.share;
            return with<&Cursor::band, &Cursor::place, &Cursor::unseen, &Cursor::count>(held, band, place, unseen, band.count + uint(unseen > 0.0F));
        };
        const auto spread = [&](const Cursor held) __attribute__((always_inline)) {
            const Scatter_lattice lattice = field.lattice(field.start() + int(held.stratum));
            const float reached = spread_at(lattice, false);
            const float2 swept = sweep(lattice);
            const auto window = [&](const Scatter_lattice lit) {
                return Scatter::window(lit, view.at, metal::min(swept, 0.0F) - reached, metal::max(swept, 0.0F) + reached, field.jitter, safe_normalize(swept), reached);
            };
            return opened(with<&Cursor::stratum>(held, held.stratum + 1U), lattice, dense / (lattice.cell * lattice.cell), Cluster{}, window);
        };
        const auto gathered = [&](const Cursor held) __attribute__((always_inline)) {
            const uint level = held.member % levels;
            const uint index = held.member / levels;
            const Cluster part = held.whole.held(shape, knots, index);
            const auto entered = [&]() __attribute__((always_inline)) {
                const Cluster inner = with<&Cluster::core>(part, metal::max(part.core * metal::exp2(-shape.segregation * float(level)), metal::sqrt(FLT_MIN)));
                const Scatter_lattice lattice = inner.lattice(field, level);
                const float count = inner.density(view.at) * M_PI_F * dense / (lattice.cell * lattice.cell);
                const float reached = spread_at(lattice, true) + metal::length(sweep(lattice));
                return opened(with<&Cursor::member>(held, held.member + 1U), lattice, count, inner, [&](const Scatter_lattice lit) { return inner.window(lit, view.at, field.jitter, reached); });
            };
            const bool near = part.members > 0.0F && part.slimmest() > 0.0F && metal::distance(view.at, part.center) < metal::length(part.axes[0]) + margin;
            return near ? entered() : with<&Cursor::member, &Cursor::count>(held, (index + 1U) * levels, 0U);
        };
        const auto centered = [&](const Cursor held) __attribute__((always_inline)) {
            const Scatter_element parent = centers.element(held.parents.lattice, held.parents.cell(held.parent), 0.0F, read_cluster);
            const bool near = parent.share > 0.0F && parent.gain > 0.0F && metal::distance(view.at, parent.site) < rim * parent.size + margin;
            const Cluster whole = near ? Cluster::of(shape, parent, held.parents.lattice.scale) : Cluster{};
            return with<&Cursor::whole, &Cursor::parent, &Cursor::member, &Cursor::wanted, &Cursor::count>(held, whole, held.parent + 1U, 0U, near ? levels * (1U + knots) : 0U, 0U);
        };
        const auto parented = [&](const Cursor held) __attribute__((always_inline)) {
            const Scatter_lattice lattice = centers.lattice(centers.start() + int(held.stratum - strata));
            const Scatter::Band parents = centers.window(lattice, view.at, [&](const float radius, const float, const Scatter_lattice) { return rim * radius + margin; }, 0.0F);
            return with<&Cursor::parents, &Cursor::parent, &Cursor::stratum, &Cursor::count>(held, parents, 0U, held.stratum + 1U, 0U);
        };
        const auto next = [&](const Cursor held) __attribute__((always_inline)) {
            return held.member < held.wanted ? gathered(held) : held.parent < held.parents.count ? centered(held) : held.stratum < strata ? spread(held) : parented(held);
        };
        const auto step = [&](const Cursor held, const uint index, const T state) __attribute__((always_inline)) {
            const auto visited = [&]() __attribute__((always_inline)) {
                const Scatter drawn = held.place.core == 0.0F ? field : with<&Scatter::field>(field, held.place.key);
                return drawn.visited(held.band, index, view.at, view.finest, read, state, paint, held.place);
            };
            return index < held.band.count ? visited() : averaged(state, held.unseen, held.band.lattice, kept.means[level_at(held.band.lattice, held.place.core > 0.0F)]);
        };
        const bool every = view.stratum < 0;
        const uint first = every ? 0U : uint(view.stratum);
        const uint last = every || first == strata ? strata + groups : first < strata ? first + 1U : first;
        return fold_sources(Steps<Most>(), Cursor{{}, {}, {}, {}, 0.0F, first, last, 0U, 0U, 0U, 0U}, initial, next, step);
    }

    template <typename Read, typename Read_cluster>
    [[gnu::always_inline]] auto crowds(const Scatter_element element, const float clearance, const float contact, const Read read, const Read_cluster read_cluster) const -> bool {
        const auto apart = [&](const float size) { return clearance + contact * (size + element.size); };
        const auto beaten = [&](const bool held, const Scatter_element other, const float2 offset, const Scatter_lattice) {
            const bool stronger = other.size > element.size || (other.size == element.size && other.key > element.key);
            return held || (stronger && metal::length(offset) < apart(other.size));
        };
        return (clearance > 0.0F || contact > 0.0F)
               && fold(Population_view{element.site}, [&](const float size, const float, const Scatter_lattice) { return apart(size); }, read, read_cluster, false, beaten);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Read>
[[gnu::always_inline]] inline auto field_scatter::operator()(const Field_site at, const Read read) const -> Field_sample {
    struct Topmost {
        Scatter_element element;
        Dual<2> bare;
    };

    const Field_site laid = place(read.placed(read.timed(at, clock), place.basis));
    const float widest = elements.spacing * metal::exp2(float(metal::max(metal::min(elements.levels, uint(metal_scatter_levels)), 1U) - 1U));
    const float2 laps = laid.period().xy / widest;
    const float2 cells = lanes_of<2, float>([&](const int axis) { return laps[axis] > 0.0F ? metal::max(pattern_repeat_count(laps[axis], metal::floor(laps[axis])), 1.0F) : 0.0F; });
    const float2 stretch = metal::select(float2(1.0F), cells / metal::max(laps, FLT_MIN), cells > 0.0F);
    const metal::float2x2 steps(laid.dx.xy * stretch, laid.dy.xy * stretch);
    const float2 here = laid.point.xy * stretch;
    const float pixel = metal::max(metal::length(steps[0]), metal::length(steps[1]));
    const metal_scatter_parameters moved =
        with<&metal_scatter_parameters::time, &metal_scatter_parameters::travel>(elements, elements.time + laid.time, packed_float2(float2(elements.travel) + laid.time * float2(drift) * stretch));
    const Scatter drawn = with<&Scatter::period>(Scatter(moved), int2(cells * (widest / elements.spacing)));
    const auto reach = [=](const float size, const float, const Scatter_lattice) { return size + M_SQRT1_2_F * pixel; };
    const auto rimmed = [&](const Scatter_element element, const float2 offset) {
        const auto apart = length(Dual<2>(offset.x, float2(steps[0].x, steps[1].x)), Dual<2>(offset.y, float2(steps[0].y, steps[1].y)));
        const float width = softness * element.size;
        const float covered = element.disc(offset, softness, pixel);
        const Dual<2> rim = (1.0F - smoothstep(element.size - width - 0.5F * pixel, element.size + 0.5F * pixel, apart)) * metal::saturate(safe_div(element.size, pixel, 1.0F));
        return with<&Dual<2>::value, &Dual<2>::variance>(rim, covered, covered * (1.0F - covered) * metal::saturate(1.0F - safe_div(width, pixel)));
    };
    const Topmost found =
        drawn.fold(here, reach, 0.0F, Scatter_plain{}, Topmost{Scatter_element{}, Dual<2>(1.0F)}, [&](const Topmost held, const Scatter_element element, const float2 offset, const Scatter_lattice) {
            const Dual<2> rim = rimmed(element, offset);
            const Dual<2> open = held.bare * (1.0F - rim * metal::saturate(element.gain * element.share));
            return rim.value > 0.0F ? Topmost{element, open} : held;
        });
    const auto covered = [&] {
        const Dual<2> whole = beyond_slope(1.0F - found.bare);
        return Field_sample(whole, Dual<2>(found.element.gain * found.element.share), Dual<2>(found.element.draw.z), Dual<2>(found.element.age));
    };
    const auto within = [&] {
        const Facing facing(drawn.attitude(found.element, Scatter_plain{}), 0.0F);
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
