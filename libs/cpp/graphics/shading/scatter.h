#pragma once

#include "hash.h"
#include "primitives.h"
#include "varying.h"
#ifdef __METAL_VERSION__
#include "color.h"
#endif

// --- [MODELS] --------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACEMENT]

static inline auto even_rank(const float random, const float2 cell, const float evenness) -> float {
    const float balance = metal::saturate(evenness);
    const float narrow = metal::min(balance, 1.0F - balance);
    const float wide = 1.0F - narrow;
    const float mixed = metal::mix(random, ign_dither(cell), balance);
    const float tail = metal::min(mixed, 1.0F - mixed);
    const float area = tail < narrow ? tail * tail / (2.0F * narrow * wide) : (tail - 0.5F * narrow) / wide;
    return mixed <= 0.5F ? area : 1.0F - area;
}

static inline auto scatter_lattice(const metal_scatter_parameters scatter, const int level) -> Scatter_lattice {
    const float zoom = scatter.flying != 0U ? scatter.zoom : 0.0F;
    const float phase = metal::fract(zoom);
    const float depth = float(level) + phase;
    const float cell = scatter.spacing * metal::fast::exp2(depth);
    const int layer = level - int(metal::floor(zoom));
    const float2 shift = unit_draws(int4(layer, 0, 0, 0), branch(seeded(scatter.seed), 0U)).xy;
    const float2 start = float2(scatter.travel) * (metal::fast::exp2(scatter.parallax * depth) / cell) - shift;
    const float2 whole = metal::floor(start);
    const float share = level < 0 ? phase : level + 1 == int(scatter.levels) ? 1.0F - phase : 1.0F;
    return Scatter_lattice{(start - whole) * cell, int2(whole), cell, depth, scatter.flying != 0U ? M_LN2_F : 0.0F, share, layer};
}

template <typename Keep, typename Density, typename Attributes>
[[gnu::always_inline]] static inline auto scatter_element_evaluated(
    const metal_scatter_parameters scatter, const Scatter_lattice lattice, const int2 cell, const float finest, const Keep keep, const Density density_at, const Attributes attributes_at)
    -> Scattered {
    const uint field = branch(seeded(scatter.seed), 1U);
    const int3 key = int3(as_type<int2>(as_type<uint2>(cell) - as_type<uint2>(lattice.shift)), lattice.layer);
    const bool living = scatter.lifetime > 0.0F;
    const float turn = living ? scatter.time / scatter.lifetime + unit_draws(int4(key, -1), field).x : 0.0F;
    const float age = metal::fract(turn);
    const uint4 words = hashed(int4(key, int(metal::floor(turn))), field);
    const float4 placed = unit_draws(words);
    const float2 site = lattice.origin + lattice.cell * (float2(cell) + 0.5F + (1.0F - scatter.evenness) * (placed.xy - 0.5F));
    const float rank = even_rank(placed.z, float2(key.xy), scatter.evenness);
    const float limit = scatter.density.value * metal::max(1.0F, scatter.density.least);
    const float excess = rank < limit && keep(site) ? density_at(site) - rank : 0.0F;
    const auto standing = [&]() __attribute__((always_inline)) -> Scattered {
        const float magnitude = lattice.depth - 0.5F * metal::fast::log2(1.0F - 0.75F * placed.w);
        const float2 values = attributes_at(site);
        const float2 drawn = metal::max(values, 0.0F) * metal::fast::exp2(float2(scatter.growth, scatter.rise) * magnitude);
        const float size = metal::max(drawn.x, finest);
        const float kept = size > 0.0F ? drawn.x / size : 0.0F;
        const float gain = drawn.y * kept * kept;
        const float onset = metal::saturate(scatter.onset);
        const float life = !living ? 1.0F : age < onset ? metal::sinpi(0.5F * age / onset) : onset < 1.0F ? metal::cospi(0.5F * (age - onset) / (1.0F - onset)) : 1.0F;
        const float held = scatter.fade > 0.0F ? metal::saturate(excess / scatter.fade) : 1.0F;
        return Scattered{unit_draws(pcg(words)), site, size, gain, magnitude, held * life * lattice.share, age, words.x};
    };
    return excess > 0.0F ? standing() : Scattered{};
}

template <typename Read, typename Keep>
[[gnu::always_inline]] static inline auto scatter_element_when(
    const metal_scatter_parameters scatter, const Scatter_lattice lattice, const int2 cell, const float finest, const Read read, const Keep keep) -> Scattered {
    const auto density_at = [&](const float2 site) __attribute__((always_inline)) { return read(scatter.density, site); };
    const auto attributes_at = [&](const float2 site) __attribute__((always_inline)) { return float2(read(scatter.size, site), read(scatter.gain, site)); };
    return scatter_element_evaluated(scatter, lattice, cell, finest, keep, density_at, attributes_at);
}

template <typename Read>
[[gnu::always_inline]] static inline auto scatter_element(const metal_scatter_parameters scatter, const Scatter_lattice lattice, const int2 cell, const float finest, const Read read) -> Scattered {
    return scatter_element_when(scatter, lattice, cell, finest, read, [](const float2) __attribute__((always_inline)) { return true; });
}

template <typename T, typename Reach, typename Read, typename Paint>
[[gnu::always_inline]] static inline auto scatter_cells(
    const metal_scatter_parameters scatter, const Scatter_lattice lattice, const float2 at, const Reach reach, const float finest, const Read read, const T initial, const Paint paint) -> T {
    const float jitter = 1.0F - scatter.evenness;
    const float2 slopes = float2(scatter.growth, scatter.rise);
    const float2 limits = metal::max(float2(scatter.size.value, scatter.gain.value), 0.0F) * metal::max(float2(scatter.size.least, scatter.gain.least), 1.0F);
    const float2 most = limits * metal::fast::exp2(slopes * lattice.depth + metal::max(slopes, 0.0F));
    const float spread = reach(metal::max(most.x, finest), most.y, lattice) / lattice.cell + 0.5F * jitter;
    const float2 point = (at - lattice.origin) / lattice.cell - 0.5F;
    const int2 first = int2(metal::ceil(point - spread));
    const int2 last = int2(metal::floor(point + spread));
    const auto swept = [&](const auto& again, const T sum, const int2 cell) __attribute__((always_inline)) -> T {
        const Scattered element = scatter_element(scatter, lattice, cell, finest, read);
        const T next = element.share > 0.0F ? paint(sum, element, at - element.site, lattice) : sum;
        if (metal::all(cell == last)) {
            return next;
        }
        [[clang::musttail]] return again(again, next, metal::select(cell + int2(1, 0), int2(first.x, cell.y + 1), bool2(cell.x == last.x)));
    };
    return metal::all(first <= last) ? swept(swept, initial, first) : initial;
}

template <typename T, typename Reach, typename Read, typename Paint>
[[gnu::always_inline]] static inline auto scatter_fold(
    const metal_scatter_parameters scatter, const float2 at, const Reach reach, const float finest, const Read read, const T initial, const Paint paint) -> T {
    const auto leveled = [&](const auto& self, const T held, const int level) __attribute__((always_inline)) -> T {
        const T painted = scatter_cells(scatter, scatter_lattice(scatter, level), at, reach, finest, read, held, paint);
        if (level + 1 == int(scatter.levels)) {
            return painted;
        }
        [[clang::musttail]] return self(self, painted, level + 1);
    };
    const int start = scatter.flying != 0U && metal::fract(scatter.zoom) > 0.0F ? -1 : 0;
    return scatter.levels == 0U || scatter.spacing <= 0.0F || scatter.density.value <= 0.0F ? initial : leveled(leveled, initial, start);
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
