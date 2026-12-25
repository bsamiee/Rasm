#pragma once

#include "hash.h"
#include "parameter.h"
#include "primitives.h"
#include "random/draws.h"
#include "varying.h"
#ifdef __METAL_VERSION__
#include "aperture.h"
#include "gradient_noise.h"
#include "random/sequences.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum { metal_scatter_levels = 32, metal_scatter_layers = 16, metal_scatter_strata = (metal_scatter_levels + 1) * metal_scatter_layers, metal_scatter_cells = 64, metal_cluster_knots = 16 };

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

typedef struct metal_scatter_coverage_parameters {
    metal_scatter_parameters scatter;
    float softness;
    uint32_t reserved;
} metal_scatter_coverage_parameters;

static_assert(sizeof(metal_attitude_parameters) == 36U && alignof(metal_attitude_parameters) == 4U);
static_assert(sizeof(metal_scatter_parameters) == 304U && alignof(metal_scatter_parameters) == 8U);
static_assert(sizeof(metal_cluster_parameters) == 32U && alignof(metal_cluster_parameters) == 4U);
static_assert(sizeof(metal_population_parameters) == 640U && alignof(metal_population_parameters) == 8U);
static_assert(sizeof(metal_scatter_coverage_parameters) == 312U && alignof(metal_scatter_coverage_parameters) == 8U);

#ifdef __METAL_VERSION__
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
    float4 axes;
    int4 cells;
    Scatter_lattice lattice;
    float slope;
    float across;
    float reach;
    bool major_x;
    bool oriented;

    auto rows(const int column) const -> int2 {
        const auto clipped = [&] {
            const float2 target = (axes.zw - axes.xy) / lattice.cell - 0.5F;
            const float middle = metal::fma(float(column) - target.x, slope, target.y);
            return int2(metal::max(cells.z, int(metal::ceil(metal::nextafter(middle - across, -INFINITY)))), metal::min(cells.w, int(metal::floor(metal::nextafter(middle + across, INFINITY)))));
        };
        return oriented ? clipped() : cells.zw;
    }

    template <typename T, typename Step>
    [[gnu::always_inline]] auto walked(const T initial, const Step step) const -> T {
        const auto length = [](const int2 span) { return span.x <= span.y ? uint(span.y) - uint(span.x) + 1U : 0U; };
        const auto column = [&](const uint along, const T row) __attribute__((always_inline)) {
            const int major = cells.x + int(along);
            const int2 span = rows(major);
            return fold(Steps<metal_scatter_cells>(length(span)), row, [&](const uint index, const T held) __attribute__((always_inline)) {
                const int2 cell(major, span.x + int(index));
                return step(held, major_x ? cell : cell.yx);
            });
        };
        return fold(Steps<metal_scatter_cells>(lattice.share > 0.0F && cells.z <= cells.w ? length(cells.xy) : 0U), initial, column);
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

    Scatter_population(const metal_scatter_parameters given)
        : scatter(given), size(given.size_spread), gain(given.gain_spread), density(varying_maximum(given.density)),
          jitter(metal::is_null_texture(given.sites) ? 1.0F - metal::saturate(safe_div(given.separation, given.spacing)) : 2.0F), field(branch(seeded(given.seed), 1U)), cohort(timed(given.time, given.lifetime)) {}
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
        return bilinear(stream, uv * float2(texture_extent(stream)), metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp).xy;
    }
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
        return uniform_cdf(metal::mix(random, strata, evenness), float2(1.0F - evenness, evenness));
    };
    return evenness > 0.0F ? ordered() : random;
}

static inline auto scatter_tails(const metal_scatter_parameters scatter, const float depth) -> float2 {
    const float rarest = metal::exp2(-2.0F * float(metal::max(scatter.levels, 1U)));
    return metal::saturate((metal::exp2(-2.0F * (depth + float2(1.0F, 0.0F))) - rarest) / (1.0F - rarest));
}

// --- [LATTICES]

static inline auto scatter_levels(const metal_scatter_parameters scatter) -> uint { return metal::min(scatter.levels, uint(metal_scatter_levels)); }

static inline auto scatter_layers(const metal_scatter_parameters scatter) -> uint { return metal::clamp(scatter.layers, 1U, uint(metal_scatter_layers)); }

static inline auto scatter_start(const metal_scatter_parameters scatter) -> int { return scatter.flying != 0U && metal::fract(scatter.zoom) > 0.0F ? -1 : 0; }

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
    const float phase = metal::fract(zoom);
    const float depth = float(level) + phase;
    const float scale = behind > 0 ? metal::powr(scatter.recession, -float(behind)) : 1.0F;
    const float cell = scatter.spacing * metal::fast::exp2(depth) * scale;
    const int layer = as_type<int>(uint(level) - wrap_hash_cell<uint>(metal::floor(zoom)) + (uint(behind) << 16U));
    const float2 shift = scatter.separation < scatter.spacing ? unit_draws(int4(layer, 0, 0, 0), branch(seeded(scatter.seed), 0U)).xy : float2(0.0F);
    const Lattice<2> point = lattice_at(float2(scatter.travel), metal::fast::exp2(scatter.parallax * depth) * scale / cell).shifted(-shift);
    const float share = level < 0 ? phase : level + 1 == strata + start ? 1.0F - phase : 1.0F;
    return Scatter_lattice{point.local * cell, point.cell, cell, depth, share, layer, scale, scale * scatter_margin(scatter), cell};
}

[[gnu::always_inline]] static inline auto scatter_attribute_bound(const Scatter_population drawn, const Scatter_lattice lattice) -> float2 {
    const metal_scatter_parameters scatter = drawn.scatter;
    const float2 tails = scatter_tails(scatter, lattice.depth);
    const auto largest = [&](const Distribution law, const float correlation) {
        return law(correlation >= 1.0F ? tails.x : correlation <= -1.0F ? 1.0F - tails.y : 0.0F);
    };
    const float2 limits = metal::max(float2(varying_maximum(scatter.size), varying_maximum(scatter.gain)), 0.0F) * metal::exp2(metal::abs(float2(scatter.variation)));
    return limits * float2(largest(drawn.size, scatter.ranks.x), largest(drawn.gain, scatter.ranks.y)) * float2(lattice.scale, 1.0F);
}

static inline auto scatter_scaled(const metal_scatter_parameters scatter, const float scale) -> metal_scatter_parameters {
    const metal_varying_parameters size{scatter.size.coverage, scatter.size.value * scale, scatter.size.least};
    const auto lengths = with<&metal_scatter_parameters::size, &metal_scatter_parameters::spacing, &metal_scatter_parameters::separation, &metal_scatter_parameters::attraction, &metal_scatter_parameters::launch>(
        scatter, size, scatter.spacing * scale, scatter.separation * scale, scatter.attraction * scale, scatter.launch * scale);
    return with<&metal_scatter_parameters::wander, &metal_scatter_parameters::travel, &metal_scatter_parameters::fall>(
        lengths, scatter.wander * scale, packed_float2(scale * float2(scatter.travel)), packed_float2(scale * float2(scatter.fall)));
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

static inline auto scatter_attitude(const metal_scatter_parameters scatter, const Scattered element, const float2 stream) -> float4 {
    const float3 draw = unit_draws(pcg(uint3(element.key, 0U, 1U)));
    const float3 pace = unit_draws(pcg(uint3(element.key, 0U, 2U)));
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
        return rotated(float4(-attitude.xyz, attitude.w), lifted).xy;
    }

    template <typename Distance>
    auto steepness(const Distance distance, const float2 offset, const float pixel) const -> float {
        return upright() ? 1.0F : metal::max(metal::length(central_difference(distance, offset, 0.5F * pixel)) / pixel, 1.0F);
    }
};

// --- [ELEMENTS]

template <typename Read>
static inline auto scatter_pull(const metal_scatter_parameters scatter, const Read read, const float2 site) -> float2 {
    const auto drawn = [&] {
        const float level = read(scatter.attractor, site);
        const float2 slope = central_difference([&](const float2 at) { return read(scatter.attractor, at); }, site, scatter.spacing) / (2.0F * scatter.spacing);
        const float steep = metal::length(slope);
        const float remaining = scatter.attraction > 0.0F ? 1.0F - level : level;
        return steep > 0.0F ? slope * (metal::copysign(metal::min(metal::abs(scatter.attraction), remaining / steep), scatter.attraction) / steep) : float2(0.0F);
    };
    return scatter.attraction != 0.0F ? drawn() : float2(0.0F);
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
    const int3 key = int3(as_type<int2>(as_type<uint2>(cell) - as_type<uint2>(lattice.shift)), lattice.layer);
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
        const auto flown = [&] { return (scatter.launch * age) * bearing(scatter_heading(scatter, driven[1], unit_draws(pcg(uint3(words.x, 0U, 1U))).x)) + age * age * float2(scatter.fall); };
        const float2 wandered = scatter.wander > 0.0F ? scatter.wander * wander_offset(scatter.time, scatter.wander_rate, words.x) : float2(0.0F);
        return placed + driven[0] + lattice.scale * ((living ? flown() : float2(0.0F)) + wandered);
    };
    const float open = offset.z < drawn.density ? place.share(raw) : 0.0F;
    const float2 site = open <= 0.0F ? raw : lattice.margin == 0.0F ? place(raw) : moved();
    const float excess = open > 0.0F && keep(site) ? scatter_density(scatter, read, site) * open - offset.z : 0.0F;
    const auto standing = [&]() __attribute__((always_inline)) -> Scattered {
        const float2 tails = scatter_tails(scatter, lattice.depth);
        const float tail = metal::mix(tails.x, tails.y, draws.w);
        const uint4 second = pcg(words);
        const float4 draw = unit_draws(second);
        const float4 ranks(scatter.ranks);
        const float4 own = metal::any(metal::abs(ranks.xy) < 1.0F) || metal::any(float2(scatter.variation) != 0.0F) ? unit_draws(pcg(second)) : float4(0.5F);
        const float2 values = metal::max(scatter_values(scatter, read, site), 0.0F) * metal::fast::exp2((2.0F * own.zw - 1.0F) * float2(scatter.variation));
        const float2 scaled = values * float2(drawn.size(correlated(tail, own.x, ranks.x)) * lattice.scale, drawn.gain(correlated(tail, own.y, ranks.y)));
        const float size = metal::max(scaled.x, finest);
        const float kept = size > 0.0F ? scaled.x / size : 0.0F;
        const float onset = metal::saturate(scatter.onset);
        const float envelope = !living ? 1.0F : age < onset ? metal::sinpi(0.5F * age / onset) : metal::cospi(0.5F * (age - onset) / (1.0F - onset));
        const float held = scatter.fade > 0.0F ? metal::saturate(excess / scatter.fade) : 1.0F;
        const float2 tied(1.0F - correlated(tail, 1.0F - draw.x, ranks.z), 1.0F - correlated(tail, 1.0F - draw.y, ranks.w));
        return Scattered{float4(tied, draw.zw), site, size, scaled.y * kept * kept, -0.5F * metal::log2(tail), held * envelope * lattice.share, age, words.x};
    };
    return excess > 0.0F ? standing() : Scattered{};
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

static inline auto scatter_moments(const Scatter_population drawn, const Scatter_lattice lattice) -> float2 {
    const metal_scatter_parameters scatter = drawn.scatter;
    const float2 stops = M_LN2_F * float2(2.0F, 1.0F) * float2(scatter.variation);
    const float2 spread = safe_div(metal::sinh(stops), stops, float2(1.0F));
    const float2 sums = tail_mean(scatter_tails(scatter, lattice.depth), [&](const float tail) {
        const float area = correlated_mean(tail, scatter.ranks.x, [&](const float at) {
            const float size = drawn.size(at);
            return size * size;
        });
        return float2(area, area * correlated_mean(tail, scatter.ranks.y, [&](const float at) { return drawn.gain(at); }));
    });
    return spread * float2(sums.x * lattice.scale * lattice.scale, safe_div(sums.y, sums.x));
}

template <typename Tint>
static inline auto scatter_tint(const metal_scatter_parameters scatter, const Scatter_lattice lattice, const Tint tint) -> decltype(tint(0.0F)) {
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
[[gnu::always_inline]] static inline auto scatter_band_fold(
    const Scatter_population drawn, const Scatter_band plan, const float2 at, const float finest, const Read read, const T initial, const Paint paint, const Near near = {}, const Place place = {}) -> T {
    return plan.walked(initial, [&](const T sum, const int2 cell) __attribute__((always_inline)) -> T {
        const Scattered element = scatter_element(drawn, plan.lattice, cell, finest, read, [&](const float2 site) __attribute__((always_inline)) { return near(plan, site); }, place);
        return element.share > 0.0F ? paint(sum, element, at - element.site, plan.lattice) : sum;
    });
}

[[gnu::always_inline]] static inline auto scatter_window(
    const Scatter_lattice lattice, const float2 at, const float4 bounds, const float jitter, const float2 axis, const float width, const float reach) -> Scatter_band {
    const float2 point = (at - lattice.origin) / lattice.cell - 0.5F;
    const float margin = 0.5F * jitter + lattice.margin / lattice.cell;
    const int2 first = int2(metal::ceil(metal::nextafter(point + bounds.xy / lattice.cell - margin, float2(-INFINITY))));
    const int2 last = int2(metal::floor(metal::nextafter(point + bounds.zw / lattice.cell + margin, float2(INFINITY))));
    const bool oriented = metal::any(axis != 0.0F);
    const bool major_x = metal::abs(axis.x) > metal::abs(axis.y);
    const float2 major = major_x ? axis : axis.yx;
    const float4 axes = float4(lattice.origin, at);
    const int4 cells(first.x, last.x, first.y, last.y);
    const float across = width / lattice.cell + margin * (metal::abs(axis.x) + metal::abs(axis.y));
    return {major_x ? axes : axes.yxwz, major_x ? cells : cells.zwxy, lattice, oriented ? major.y / major.x : 0.0F, oriented ? across / metal::abs(major.x) : 0.0F, reach, major_x, oriented};
}

template <typename Reach>
[[gnu::always_inline]] static inline auto scatter_window(const Scatter_population drawn, const Scatter_lattice lattice, const float2 at, const Reach reach, const float finest) -> Scatter_band {
    const float2 most = scatter_attribute_bound(drawn, lattice);
    const float spread = reach(metal::max(most.x, finest), most.y, lattice);
    return scatter_window(lattice, at, float4(-spread, -spread, spread, spread), drawn.jitter, float2(0.0F), 0.0F, spread);
}

template <typename T, typename Read, typename Plan, typename Paint, typename Near = Scatter_everywhere>
[[gnu::always_inline]] static inline auto scatter_swept(
    const Scatter_population drawn, const float2 at, const float finest, const Read read, const T initial, const Plan planned, const Paint paint, const Near near = {}) -> T {
    return fold(Steps<metal_scatter_strata>(scatter_strata(drawn.scatter)), initial, [&](const uint stratum, const T held) __attribute__((always_inline)) {
        return scatter_band_fold(drawn, planned(scatter_lattice(drawn.scatter, scatter_start(drawn.scatter) + int(stratum))), at, finest, read, held, paint, near);
    });
}

template <typename T, typename Reach, typename Read, typename Paint>
[[gnu::always_inline]] static inline auto scatter_fold(const Scatter_population drawn, const float2 at, const Reach reach, const float finest, const Read read, const T initial, const Paint paint) -> T {
    return scatter_swept(drawn, at, finest, read, initial, [&](const Scatter_lattice lattice) { return scatter_window(drawn, lattice, at, reach, finest); }, paint);
}

// --- [CLUSTERS]

struct Cluster {
    metal_cluster_parameters shape;
    float2 center;
    metal::float2x2 axes;
    float core;
    float members;
    float presence;
    float scale;
    uint key;

    static auto of(const metal_cluster_parameters shape, const Scattered parent, const float scale) -> Cluster {
        const metal::float2x2 turn = rotation(M_PI_F * parent.draw.w);
        const metal::float2x2 axes(turn[0] * parent.size, turn[1] * (parent.size * (1.0F - shape.flattening * parent.draw.z)));
        const Cluster whole{shape, parent.site, axes, metal::max(shape.core, metal::sqrt(FLT_EPSILON)), parent.gain, parent.share, scale, parent.key};
        return with<&Cluster::members>(whole, whole.members / whole.kept());
    }

    auto knot(const uint index) const -> Cluster {
        const uint3 drawn = pcg(uint3(key, index, 0U));
        return with<&Cluster::center, &Cluster::axes, &Cluster::members, &Cluster::key>(
            *this, (*this)(Sample_point{unit_draws(drawn.xy)}.disc()), axes * shape.knot_radius, members * shape.knots / float(shape.knot_count), drawn.z);
    }

    auto slimmest() const -> float { return metal::length(axes[1]); }

    auto grown(const float radius) const -> float { return power_integral(1.0F + radius * radius / (core * core), shape.falloff - 1.0F); }

    auto enclosed(const float radius) const -> float { return metal::sqrt(metal::saturate(grown(radius) / grown(1.0F))); }

    auto stretch(const float radius) const -> float { return radius > core * metal::sqrt(FLT_EPSILON) ? enclosed(radius) / radius : 1.0F / (core * metal::sqrt(grown(1.0F))); }

    auto radius(const float inside) const -> float { return core * metal::sqrt(metal::max(power_extent(inside * inside * grown(1.0F), shape.falloff - 1.0F) - 1.0F, 0.0F)); }

    auto thinning(const float radius) const -> float { return radius < 1.0F ? metal::smoothstep(0.0F, metal::max(shape.edge, FLT_MIN), 1.0F - radius) : 0.0F; }

    auto density(const float2 at) const -> float {
        const float radius = metal::length(local(at));
        return thinning(radius) * metal::powr(1.0F + radius * radius / (core * core), -shape.falloff) / (M_PI_F * core * core * grown(1.0F) * metal::determinant(axes));
    }

    auto kept() const -> float { return shape.edge > 0.0F ? tail_mean(float2(0.0F, 1.0F), [&](const float outer) { return thinning(radius(metal::sqrt(1.0F - outer))); }) : 1.0F; }

    auto share(const float2 even) const -> float { return metal::length_squared(even) < 1.0F ? thinning(radius(metal::length(even))) : 0.0F; }

    auto local(const float2 at) const -> float2 {
        const float2 offset = at - center;
        return float2(metal::dot(offset, axes[0]) / metal::length_squared(axes[0]), metal::dot(offset, axes[1]) / metal::length_squared(axes[1]));
    }

    auto operator()(const float2 even) const -> float2 {
        const float inside = metal::length(even);
        return center + axes * (even * safe_div(radius(inside), inside));
    }

    auto lattice(const Scatter_population drawn, const uint level) const -> Scatter_lattice {
        const float strata = (1.0F - metal::exp2(-2.0F * float(drawn.scatter.levels))) / (1.0F - metal::exp2(-2.0F));
        const float cell = metal::sqrt(M_PI_F * drawn.density * strata / members) * metal::exp2(float(level));
        const float2 shift = unit_draws(pcg(uint3(key, level, 1U))).xy;
        return Scatter_lattice{-shift * cell, int2(0), cell, float(level), presence, int(level), scale, scale * scatter_margin(drawn.scatter), cell * slimmest() / stretch(0.0F)};
    }

    auto window(const Scatter_lattice lattice, const float2 at, const float jitter, const float reach) const -> Scatter_band {
        const float2 place = local(at);
        const float radius = metal::length(place);
        const float near = (reach + lattice.margin) / slimmest();
        const float width = metal::min(near * stretch(metal::max(radius - near, 0.0F)), enclosed(radius) + enclosed(radius + near)) + 0.5F * jitter * lattice.cell;
        const float2 even = place * stretch(radius);
        const int4 cells(int2(metal::floor((metal::max(even - width, -1.0F) - lattice.origin) / lattice.cell)), int2(metal::floor((metal::min(even + width, 1.0F) - lattice.origin) / lattice.cell)));
        return {float4(lattice.origin, at), radius > 1.0F + near ? int4(0, -1, 0, -1) : cells.xzyw, lattice, 0.0F, 0.0F, reach, true, false};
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

struct Population_still {
    auto operator()(const Scatter_lattice) const -> float2 { return float2(0.0F); }
};

struct Population_resolved {
    template <typename T>
    auto operator()(const T held, const float, const Scatter_lattice) const -> T {
        return held;
    }
};

template <typename T, typename Reach, typename Read, typename Paint, typename Average = Population_resolved, typename Sweep = Population_still>
[[gnu::always_inline]] static inline auto population_fold(const metal_population_parameters population,
    const Population_view view,
    const Reach reach,
    const Read read,
    const T initial,
    const Paint paint,
    const Average averaged = {},
    const Sweep sweep = {}) -> T {
    const metal_cluster_parameters shape = population.cluster;
    const Scatter_population field(population.elements);
    const float dense = scatter_presence(field.scatter, scatter_density(field.scatter, read, view.at));
    const auto spread_at = [&](const Scatter_lattice lattice) {
        const float2 most = scatter_attribute_bound(field, lattice);
        return reach(metal::max(most.x, view.finest), most.y, lattice);
    };
    const auto seen = [&](const T held, const Scatter_lattice whole, const float count, const Scatter_population drawn, const auto window, const auto... place) __attribute__((always_inline)) -> T {
        const float share = view.crowding > 0.0F ? metal::saturate(2.0F - count * view.area / view.crowding) : 1.0F;
        const T near = scatter_band_fold(drawn, window(with<&Scatter_lattice::share>(whole, whole.share * share)), view.at, view.finest, read, held, paint, Scatter_everywhere{}, place...);
        return share < 1.0F ? averaged(near, count * (1.0F - share) * whole.share, whole) : near;
    };
    const uint strata = scatter_strata(field.scatter);
    const bool every = view.stratum < 0;
    const auto spread = [&](const uint index, const T held) __attribute__((always_inline)) {
        const Scatter_lattice lattice = scatter_lattice(field.scatter, scatter_start(field.scatter) + (every ? int(index) : view.stratum));
        const float reached = spread_at(lattice);
        const float2 swept = sweep(lattice);
        const float4 bounds(metal::min(swept, 0.0F) - reached, metal::max(swept, 0.0F) + reached);
        return seen(held, lattice, dense / (lattice.cell * lattice.cell), field, [&](const Scatter_lattice lit) { return scatter_window(lit, view.at, bounds, field.jitter, safe_normalize(swept), reached, reached); });
    };
    const auto gathered = [&](const T held, const Cluster whole) __attribute__((always_inline)) {
        return fold(Steps<metal_scatter_levels>(whole.members > 0.0F ? field.scatter.levels : 0U), held, [&](const uint level, const T sum) __attribute__((always_inline)) {
            const Cluster inner = with<&Cluster::core>(whole, whole.core * metal::exp2(-shape.segregation * float(level)));
            const Scatter_lattice lattice = inner.lattice(field, level);
            const float count = inner.density(view.at) * M_PI_F * dense / (lattice.cell * lattice.cell);
            const float reached = spread_at(lattice) + metal::length(sweep(lattice));
            return seen(sum, lattice, count, with<&Scatter_population::field>(field, inner.key), [&](const Scatter_lattice lit) { return inner.window(lit, view.at, field.jitter, reached); }, inner);
        });
    };
    const auto clustered = [&](const T held) {
        const auto pitched = [&](const int level) {
            const Scatter_lattice open = scatter_lattice(field.scatter, level);
            return with<&Scatter_lattice::pitch>(open, open.pitch > 0.0F ? open.pitch : population.clusters.spacing);
        };
        const Scatter_lattice finest = pitched(0);
        const Scatter_lattice widest = pitched(int(scatter_levels(field.scatter)) - 1);
        const float margin = scatter_margin(field.scatter) + metal::length(sweep(widest)) + metal::max(spread_at(finest), spread_at(widest));
        const uint knots = Steps<metal_cluster_knots>(shape.knots > 0.0F ? shape.knot_count : 0U).count;
        const float rim = knots > 0U ? 1.0F + shape.knot_radius : 1.0F;
        const auto members = [&](const T sum, const Scattered parent, const float2 offset, const Scatter_lattice lattice) {
            const Cluster whole = Cluster::of(shape, parent, lattice.scale);
            const Cluster loose = with<&Cluster::members>(whole, whole.members * (knots > 0U ? 1.0F - shape.knots : 1.0F));
            const auto within = [&](const uint index, const T state) __attribute__((always_inline)) { return gathered(state, index == 0U ? loose : whole.knot(index - 1U)); };
            return fold(Steps<metal_cluster_knots + 1>(metal::length(offset) < rim * parent.size + margin ? 1U + knots : 0U), sum, within);
        };
        return scatter_fold(population.clusters, view.at, [&](const float radius, const float, const Scatter_lattice) { return rim * radius + margin; }, 0.0F, read, held, members);
    };
    const T open = fold(Steps<metal_scatter_strata>(every ? strata : uint(uint(view.stratum) < strata)), initial, spread);
    return (every || uint(view.stratum) == strata) && field.scatter.levels > 0U && varying_maximum(population.clusters.density) > 0.0F ? clustered(open) : open;
}

template <typename Read>
[[gnu::always_inline]] static inline auto population_crowded(const metal_population_parameters population, const Scattered element, const float clearance, const float contact, const Read read) -> bool {
    const auto apart = [&](const float size) { return clearance + contact * (size + element.size); };
    const auto beaten = [&](const bool held, const Scattered other, const float2 offset, const Scatter_lattice) {
        const bool stronger = other.size > element.size || (other.size == element.size && other.key > element.key);
        return held || (stronger && metal::length(offset) < apart(other.size));
    };
    return (clearance > 0.0F || contact > 0.0F) && population_fold(population, Population_view{element.site}, [&](const float size, const float, const Scatter_lattice) { return apart(size); }, read, false, beaten);
}

// --- [COVERAGE]

static inline auto soft_disc_share(const float softness) -> float {
    constexpr float smoothstep_square = 0.3F;
    return 1.0F - softness * (1.0F - smoothstep_square * softness);
}

static inline auto soft_disc_coverage(const float radius, const float2 offset, const float softness, const float2 footprint) -> float {
    const float width = softness * radius;
    const float resolved = metal::saturate(width / metal::max(footprint.x, footprint.y) - 1.0F);
    const float distance = metal::length(offset);
    const auto hard = [&] {
        const float mean = radius * metal::sqrt(soft_disc_share(softness));
        const float2 across = 0.5F * footprint;
        const float diagonal = metal::length(across);
        return distance >= mean + diagonal ? 0.0F : distance <= mean - diagonal ? 1.0F : iris_disc_mass(mean, float4(offset - across, offset + across)) / (footprint.x * footprint.y);
    };
    const float soft = resolved > 0.0F ? 1.0F - metal::smoothstep(radius - width, radius, distance) : 0.0F;
    return resolved < 1.0F ? metal::mix(hard(), soft, resolved) : soft;
}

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
#endif
