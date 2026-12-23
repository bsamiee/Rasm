#pragma once

#include "hash.h"
#include "primitives.h"
#include "varying.h"
#ifdef __METAL_VERSION__
#include "color.h"
#include "gradient_noise.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_scatter_parameters {
    metal_varying_parameters density;
    metal_varying_parameters size;
    metal_varying_parameters gain;
    metal_seed_parameters seed;
    float spacing;
    float evenness;
    float growth;
    float rise;
    float lifetime;
    float onset;
    float time;
    float zoom;
    float parallax;
    float fade;
    uint32_t levels;
    uint32_t flying;
    packed_float2 travel;
} metal_scatter_parameters;

typedef struct metal_scatter_coverage_parameters {
    metal_scatter_parameters scatter;
    float softness;
    uint32_t reserved;
} metal_scatter_coverage_parameters;

static_assert(sizeof(metal_scatter_parameters) == 120U && alignof(metal_scatter_parameters) == 8U);
static_assert(sizeof(metal_scatter_coverage_parameters) == 128U && alignof(metal_scatter_coverage_parameters) == 8U);

#ifdef __METAL_VERSION__
struct Scatter_lattice {
    float2 origin;
    int2 shift;
    float cell;
    float depth;
    float approach;
    float share;
    int layer;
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

struct Scatter_population {
    uint field;
    uint cohort;
    float phase;
    float jitter;
    float density;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACEMENT]

static inline auto even_rank(const float random, const float2 cell, const float evenness) -> float {
    const float balance = metal::saturate(evenness);
    const float mixed = metal::mix(random, ign_dither(cell), balance);
    return uniform_cdf(mixed, float2(1.0F - balance, balance));
}

static inline auto scatter_jitter(const metal_scatter_parameters scatter, const float requested = -1.0F) -> float { return requested < 0.0F ? 1.0F - metal::saturate(scatter.evenness) : requested; }

[[gnu::always_inline]] static inline auto scatter_lattice(const metal_scatter_parameters scatter, const int level) -> Scatter_lattice {
    const float zoom = scatter.flying != 0U ? scatter.zoom : 0.0F;
    const float phase = metal::fract(zoom);
    const float depth = float(level) + phase;
    const float cell = scatter.spacing * metal::fast::exp2(depth);
    const int layer = as_type<int>(uint(level) - wrap_hash_cell<uint>(metal::floor(zoom)));
    const float2 shift = unit_draws(int4(layer, 0, 0, 0), branch(seeded(scatter.seed), 0U)).xy;
    const Noise_point travel = Noise_point(float2(scatter.travel)) * (metal::fast::exp2(scatter.parallax * depth) / cell);
    const Lattice_point point = lattice_translated(lattice_split(travel), float4(-shift, 0.0F, 0.0F));
    const float share = level < 0 ? phase : level + 1 == int(scatter.levels) ? 1.0F - phase : 1.0F;
    return Scatter_lattice{point.local.xy * cell, point.cell.xy, cell, depth, scatter.flying != 0U ? M_LN2_F : 0.0F, share, layer};
}

[[gnu::always_inline]] static inline auto scatter_attribute_bound(const metal_scatter_parameters scatter, const Scatter_lattice& lattice, const float2 variation = float2(0.0F)) -> float2 {
    const float2 slopes(scatter.growth, scatter.rise);
    const float2 limits = metal::max(float2(varying_maximum(scatter.size), varying_maximum(scatter.gain)), 0.0F);
    return limits * metal::fast::exp2(slopes * lattice.depth + metal::max(slopes, 0.0F) + metal::abs(variation));
}

static inline auto scatter_start(const metal_scatter_parameters scatter) -> int { return scatter.flying != 0U && metal::fract(scatter.zoom) > 0.0F ? -1 : 0; }

static inline auto scatter_end(const metal_scatter_parameters scatter) -> int {
    return scatter.levels > 0U && scatter.spacing > 0.0F && varying_maximum(scatter.density) > 0.0F ? int(scatter.levels) - 1 : scatter_start(scatter) - 1;
}

[[gnu::always_inline]] static inline auto scatter_population(const metal_scatter_parameters scatter, const float jitter = -1.0F) -> Scatter_population {
#pragma METAL fp math_mode(safe)
    const uint field = branch(seeded(scatter.seed), 1U);
    const float travel = scatter_jitter(scatter, jitter);
    const float density = varying_maximum(scatter.density);
    const auto timed = [&] {
        constexpr int bits = metal::numeric_limits<uint>::digits / 2;
        const float epoch = metal::ldexp(scatter.lifetime, bits);
        const float time = coordinate_remainder(metal::abs(scatter.time), metal::ldexp(epoch, bits));
        const float partial = coordinate_remainder(time, epoch);
        const float remainder = coordinate_remainder(partial, scatter.lifetime);
        const uint upper = uint(metal::rint((time - partial) / epoch));
        const uint lower = uint(metal::rint((partial - remainder) / scatter.lifetime));
        const uint turn = (upper << bits) + lower;
        return Scatter_population{field, scatter.time < 0.0F ? 0U - turn : turn, metal::copysign(remainder / scatter.lifetime, scatter.time), travel, density};
    };
    return scatter.lifetime > 0.0F && metal::isfinite(scatter.time) ? timed() : Scatter_population{field, 0U, 0.0F, travel, density};
}

template <typename Keep, typename Density, typename Attributes>
[[gnu::always_inline]] static inline auto scatter_element_evaluated(const metal_scatter_parameters scatter,
    const Scatter_lattice lattice,
    const int2 cell,
    const float finest,
    const Keep keep,
    const Density density_at,
    const Attributes attributes_at,
    const Scatter_population population,
    const float2 variation) -> Scattered {
    const int3 key = int3(as_type<int2>(as_type<uint2>(cell) - as_type<uint2>(lattice.shift)), lattice.layer);
    const bool living = scatter.lifetime > 0.0F;
    const float phase = living ? population.phase + unit_draws(int4(key, -1), population.field).x : 0.0F;
    const float cycle = metal::floor(phase);
    const float age = phase - cycle;
    const uint4 words = hashed(int4(key, as_type<int>(population.cohort + uint(int(cycle)))), population.field);
    const float4 placed = unit_draws(words);
    const float2 site = metal::fma(float2(lattice.cell), metal::fma(float2(population.jitter), placed.xy - 0.5F, float2(cell) + 0.5F), lattice.origin);
    const int2 screen = int2((as_type<uint2>(key.xy) + 0x8000U) & 0xFFFFU) - 0x8000;
    const float rank = even_rank(placed.z, float2(screen), scatter.evenness);
    const float excess = rank < population.density && keep(site) ? density_at(site) - rank : 0.0F;
    const auto standing = [&]() __attribute__((always_inline)) -> Scattered {
        const float magnitude = lattice.depth - 0.5F * metal::fast::log2(1.0F - 0.75F * placed.w);
        const float2 values = attributes_at(site);
        const float4 draw = unit_draws(pcg(words));
        const float2 offset = (2.0F * draw.zw - 1.0F) * variation;
        const float2 drawn = metal::max(values, 0.0F) * metal::fast::exp2(float2(scatter.growth, scatter.rise) * magnitude + offset);
        const float size = metal::max(drawn.x, finest);
        const float kept = size > 0.0F ? drawn.x / size : 0.0F;
        const float gain = drawn.y * kept * kept;
        const float onset = metal::saturate(scatter.onset);
        const float envelope = !living ? 1.0F : age < onset ? metal::sinpi(0.5F * age / onset) : metal::cospi(0.5F * (age - onset) / (1.0F - onset));
        const float held = scatter.fade > 0.0F ? metal::saturate(excess / scatter.fade) : 1.0F;
        return Scattered{draw, site, size, gain, magnitude, held * envelope * lattice.share, age, words.x};
    };
    return excess > 0.0F ? standing() : Scattered{};
}

template <typename Read, typename Keep>
[[gnu::always_inline]] static inline auto scatter_element_when(const metal_scatter_parameters scatter,
    const Scatter_lattice lattice,
    const int2 cell,
    const float finest,
    const Read read,
    const Keep keep,
    const Scatter_population population,
    const float2 variation = float2(0.0F)) -> Scattered {
    const auto density_at = [&](const float2 site) __attribute__((always_inline)) { return read(scatter.density, site); };
    const auto attributes_at = [&](const float2 site) __attribute__((always_inline)) { return float2(read(scatter.size, site), read(scatter.gain, site)); };
    return scatter_element_evaluated(scatter, lattice, cell, finest, keep, density_at, attributes_at, population, variation);
}

template <typename Read>
[[gnu::always_inline]] static inline auto scatter_element(const metal_scatter_parameters scatter, const Scatter_lattice lattice, const int2 cell, const float finest, const Read read) -> Scattered {
    return scatter_element_when(scatter, lattice, cell, finest, read, [](const float2) __attribute__((always_inline)) { return true; }, scatter_population(scatter));
}

// --- [TRAVERSAL]

struct Scatter_identity {
    template <typename T>
    auto operator()(const T value) const -> T {
        return value;
    }
};

template <typename T, typename Read, typename Plan, typename Near, typename Paint, typename Done = Scatter_identity>
[[gnu::always_inline]] static inline auto scatter_swept(const metal_scatter_parameters scatter,
    const float2 at,
    const float finest,
    const Read read,
    const T initial,
    const Plan planned,
    const Near near,
    const Paint paint,
    const int start,
    const int end,
    const float jitter = -1.0F,
    const float2 variation = float2(0.0F),
    const Done done = {}) {
    const Scatter_population population = scatter_population(scatter, jitter);
    const auto range = [](const int2 bounds, const T sum, const auto step) __attribute__((always_inline)) {
        const uint count = bounds.x <= bounds.y ? uint(bounds.y) - uint(bounds.x) + 1U : 0U;
        return fold(0U, count, 1U, sum, [&](const uint index, const T held) { return step(as_type<int>(uint(bounds.x) + index), held); });
    };
    const auto visit = [&](const Scatter_band plan, const T sum, const int2 cell) __attribute__((always_inline)) -> T {
        const Scattered element =
            scatter_element_when(scatter, plan.lattice, cell, finest, read, [&](const float2 site) __attribute__((always_inline)) { return near(plan, site); }, population, variation);
        return element.share > 0.0F ? paint(sum, element, at - element.site, plan.lattice) : sum;
    };
    const T sum = range(int2(start, end), initial, [&](const int level, const T held) {
        const Scatter_band plan = planned(level);
        const auto column = [&](const int m, const T row) {
            return range(plan.rows(m), row, [&](const int n, const T current) { return visit(plan, current, plan.major_x ? int2(m, n) : int2(n, m)); });
        };
        return plan.lattice.share > 0.0F && plan.cells.z <= plan.cells.w ? range(plan.cells.xy, held, column) : held;
    });
    return done(sum);
}

[[gnu::always_inline]] static inline auto scatter_window(
    const Scatter_lattice lattice, const float2 at, const float4 bounds, const float jitter, const float2 axis, const float width, const float reach) -> Scatter_band {
    const float2 point = (at - lattice.origin) / lattice.cell - 0.5F;
    const float margin = 0.5F * jitter;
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
[[gnu::always_inline]] static inline auto scatter_window(const metal_scatter_parameters scatter, const Scatter_lattice lattice, const float2 at, const Reach reach, const float finest)
    -> Scatter_band {
    const float2 most = scatter_attribute_bound(scatter, lattice);
    const float spread = reach(metal::max(most.x, finest), most.y, lattice);
    return scatter_window(lattice, at, float4(-spread, -spread, spread, spread), scatter_jitter(scatter), float2(0.0F), 0.0F, spread);
}

template <typename T, typename Reach, typename Read, typename Paint>
[[gnu::always_inline]] static inline auto scatter_cells(
    const metal_scatter_parameters scatter, const Scatter_lattice lattice, const float2 at, const Reach reach, const float finest, const Read read, const T initial, const Paint paint) -> T {
    const auto planned = [&](const int) { return scatter_window(scatter, lattice, at, reach, finest); };
    return scatter_swept(scatter, at, finest, read, initial, planned, [](const Scatter_band, const float2) { return true; }, paint, 0, 0);
}

template <typename T, typename Reach, typename Read, typename Paint, typename... Done>
[[gnu::always_inline]] static inline auto scatter_fold(
    const metal_scatter_parameters scatter, const float2 at, const Reach reach, const float finest, const Read read, const T initial, const Paint paint, const Done... done) {
    const auto planned = [&](const int level) { return scatter_window(scatter, scatter_lattice(scatter, level), at, reach, finest); };
    return scatter_swept(
        scatter, at, finest, read, initial, planned, [](const Scatter_band, const float2) { return true; }, paint, scatter_start(scatter), scatter_end(scatter), -1.0F, float2(0.0F), done...);
}

// --- [COVERAGE]

static inline auto scatter_disc(const Scattered element, const float2 offset, const float softness, const float pixel) -> float {
    const float width = metal::clamp(pixel, softness * element.size, element.size);
    const float distance = metal::fast::length(offset);
    return width > 0.0F ? 1.0F - metal::smoothstep(element.size - width, element.size, distance) : float(distance < element.size);
}

template <typename Read>
[[gnu::always_inline]] static inline auto scatter_covered(const metal_scatter_parameters scatter, const float softness, const float2 at, const float pixel, const Read read) -> float {
    const auto reach = [](const float size, const float, const Scatter_lattice) { return size; };
    return scatter_fold(scatter, at, reach, pixel, read, 0.0F, [&](const float held, const Scattered element, const float2 offset, const Scatter_lattice) {
        return held + (1.0F - held) * metal::saturate(scatter_disc(element, offset, softness, pixel) * element.gain * element.share);
    });
}
#endif
