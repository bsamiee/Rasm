#pragma once

#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/pixel_format.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { pyramid_tile_levels = 6U, pyramid_tile_threads = 1U << (pyramid_tile_levels - 2U), pyramid_tile_reach = 2U * pyramid_tile_threads - 1U, pyramid_level_slots = 16U, pyramid_texel_bytes = 16U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Pyramid_reduction : uint32_t {
    pyramid_reduction_mean,
    pyramid_reduction_least,
    pyramid_reduction_greatest,
    pyramid_reduction_range
} Pyramid_reduction;

typedef enum __attribute__((enum_extensibility(closed))) Pyramid_reading : uint32_t {
    pyramid_reading_picture MEANING("The four lanes as they are. A mean counts infinite light as the greatest a half holds and what is no number as 0"),
    pyramid_reading_stops MEANING("Base-2 logarithm of light in red, premultiplied by its coverage in alpha. Where nothing is lit, coverage is 0"),
    pyramid_reading_range MEANING("Least and greatest in red and green, as a level of an earlier range holds them")
} Pyramid_reading;

typedef struct Imaging_pyramid {
    Pyramid_reduction reduction MEANING("What a texel keeps of those below it: their mean by area, the least, the greatest, or the least and greatest of red in red and green");
    Pyramid_reading reading MEANING("What is taken from the picture");
    float restraint MEANING("Share of its own light by which a texel weighs less in a mean, 0 for the plain mean, 1 to weigh light L by 1 / (1 + L)");
    float ceiling MEANING("Greatest value the format of the levels holds, 65504 for halves, 0 for no limit. A brighter mean is written as that value and counts in full for the levels above it");
    metal_grid_origin origin MEANING("First pixel of the region to reduce");
    metal_grid_origin extent MEANING("Pixels of that region, 0 for all up to the border. Levels hold this extent, halved as often, and nothing beyond it counts");
} Imaging_pyramid;

typedef struct Pyramid_scratch {
    uint32_t finished MEANING("Tiles done, 0 before each run");
    uint32_t reserved[3];
} Pyramid_scratch;

static_assert(sizeof(Imaging_pyramid) == 32U && alignof(Imaging_pyramid) == 4U);
static_assert(__builtin_offsetof(Imaging_pyramid, origin) == 16U && __builtin_offsetof(Imaging_pyramid, extent) == 24U);
static_assert(sizeof(Pyramid_scratch) == pyramid_texel_bytes && alignof(Pyramid_scratch) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
static inline uint32_t pyramid_level_side(const uint32_t side, const uint32_t level) {
    const uint32_t halved = side >> level;
    return halved == 0U ? 1U : halved;
}

static inline uint32_t pyramid_scratch_bytes(const uint32_t width, const uint32_t height) {
    const uint32_t tiles = pyramid_level_side(width, pyramid_tile_levels) * pyramid_level_side(height, pyramid_tile_levels);
    const uint32_t upper = pyramid_level_side(width, 2U * pyramid_tile_levels) * pyramid_level_side(height, 2U * pyramid_tile_levels);
    return (1U + tiles + upper) * pyramid_texel_bytes;
}

static inline uint32_t pyramid_tile_bytes(void) { return (pyramid_tile_reach * pyramid_tile_reach + pyramid_tile_threads * pyramid_tile_threads + 1U) * pyramid_texel_bytes; }
#else
namespace pyramids {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint tile_levels = pyramid_tile_levels;
constexpr constant uint tile_threads = pyramid_tile_threads;
constexpr constant uint tile_reach = pyramid_tile_reach;
constexpr constant uint upper_rounds = (pyramid_level_slots - 2U) / tile_levels;
constexpr constant uint upper_side = pixel_maximum_texture_side >> (2U * tile_levels);

static_assert(pixel_maximum_texture_side >> (pyramid_level_slots - 1U) == 1U, "The last level of the largest texture is one texel");

// --- [TYPES] ---------------------------------------------------------------------------

struct Tile_memory {
    float4 even[tile_reach * tile_reach];
    float4 odd[tile_threads * tile_threads];
    uint finished;
};

struct Weighed {
    float4 sum;
    float weight;
};

static inline auto level_extent(const uint2 base, const uint level) -> uint2 { return metal::max(base >> level, 1U); }

struct Reduction {
    Imaging_pyramid settings;

    static auto of(const Pyramid_reduction reduction) -> Reduction { return {{reduction, pyramid_reading_picture, 0.0F, 0.0F, {0U, 0U}, {0U, 0U}}}; }

    auto extreme() const -> bool { return settings.reduction != pyramid_reduction_mean; }

    auto restrained() const -> bool { return settings.reduction == pyramid_reduction_mean && settings.reading == pyramid_reading_picture && settings.restraint > 0.0F; }

    auto shade(const float3 rgb) const -> float { return settings.restraint * metal::max(luminance(rgb), 0.0F); }

    auto empty() const -> Weighed { return {float4(extreme() ? -INFINITY : 0.0F), 0.0F}; }

    auto merged(const Weighed held, const Weighed child, const float share) const -> Weighed {
        return extreme() ? Weighed{metal::fmax(held.sum, child.sum), 0.0F} : Weighed{metal::fma(child.sum, float4(share), held.sum), metal::fma(child.weight, share, held.weight)};
    }

    // --- [STORAGE]

    auto encoded(const Weighed held) const -> float4 { return restrained() && held.weight < 0.5F ? float4(held.sum.rba, -held.weight) : held.sum; }

    auto decoded(const float4 stored) const -> Weighed {
        const auto bright = [&] {
            const float2 known = stored.xy * luminance_weights().rb;
            const float green = ((1.0F + stored.w) / settings.restraint - known.x - known.y) / luminance_weights().g;
            return Weighed{float4(stored.x, green, stored.y, stored.z), -stored.w};
        };
        return restrained() && stored.w < 0.0F ? bright() : Weighed{stored, restrained() ? 1.0F - shade(stored.rgb) : 1.0F};
    }

    // --- [TEXELS]

    auto ends(const float4 least, const float4 greatest) const -> float4 {
        switch (settings.reduction) {
        case pyramid_reduction_mean:
        case pyramid_reduction_greatest:
            return greatest;
        case pyramid_reduction_least:
            return -least;
        case pyramid_reduction_range:
            return float4(-least.r, greatest.r, 0.0F, 1.0F);
        }
    }

    auto read(const float4 texel) const -> Weighed {
        const auto counted = [&] {
            const float4 bounded = metal::select(texel, metal::copysign(float4(float(HALF_MAX)), texel), metal::isinf(texel));
            return metal::select(bounded, float4(0.0F), metal::isnan(texel));
        };
        const auto averaged = [&] {
            const float4 color = counted();
            const float weight = restrained() ? 1.0F / (1.0F + shade(color.rgb)) : 1.0F;
            return Weighed{weight * color, weight};
        };
        const auto logarithmic = [&] {
            const float4 color = counted();
            const float level = metal::log2(luminance(color));
            const float4 taken = (extreme() ? 1.0F : metal::saturate(color.a)) * float4(level, 0.0F, 0.0F, 1.0F);
            return color.a > 0.0F && metal::isfinite(level) ? Weighed{ends(taken, taken), 1.0F} : empty();
        };
        switch (settings.reading) {
        case pyramid_reading_picture:
            return extreme() ? Weighed{ends(texel, texel), 0.0F} : averaged();
        case pyramid_reading_stops:
            return logarithmic();
        case pyramid_reading_range:
            return {extreme() ? ends(float4(texel.r), float4(texel.g)) : float4(texel.rg, 0.0F, 1.0F), 1.0F};
        }
    }

    auto resolved(const Weighed held) const -> float4 {
        const auto covered = [&](const float4 taken) { return settings.reading == pyramid_reading_picture ? taken : float4(taken.rg, 0.0F, float(held.sum.r > -INFINITY)); };
        const auto averaged = [&] {
            const float4 mean = restrained() ? held.sum / metal::max(held.weight, FLT_MIN) : held.sum;
            return settings.ceiling > 0.0F ? metal::clamp(mean, -settings.ceiling, settings.ceiling) : mean;
        };
        switch (settings.reduction) {
        case pyramid_reduction_mean:
            return averaged();
        case pyramid_reduction_greatest:
            return covered(held.sum);
        case pyramid_reduction_least:
            return covered(-held.sum);
        case pyramid_reduction_range:
            return covered(float4(-held.sum.r, held.sum.g, 0.0F, 1.0F));
        }
    }

    // --- [AREAS]

    template <typename Cell>
    auto row(const uint2 at, const uint width, const Cell cell) const -> metal::array<Weighed, 3> {
        return collected<3U>([&](const uint column) { return column < width ? cell(at + uint2(column, 0U)) : empty(); });
    }

    template <typename Row>
    auto operator()(const uint2 cell, const uint2 finer, const Row row) const -> Weighed {
        const uint2 coarser = level_extent(finer, 1U);
        const uint2 odd = metal::select(finer & 1U, uint2(0U), finer == 1U);
        const uint2 count = metal::min(finer, 2U + odd);
        const float2 whole = float2(finer);
        const metal::float3x2 shares(float2(coarser - odd * cell) / whole, float2(coarser) / whole, float2(odd * (cell + 1U)) / whole);
        return fold(Steps<3U>(count.y), empty(), [&](const uint down, const Weighed held) {
            const metal::array<Weighed, 3> across = row(2U * cell + uint2(0U, down), count.x);
            return unrolled<0, 3>(held, [&](const int column, const Weighed sum) { return merged(sum, across[uint(column)], shares[column].x * shares[int(down)].y); });
        });
    }
};

struct Tile {
    const thread metal::array<metal::texture2d<float, metal::access::write>, pyramid_level_slots>& levels;
    threadgroup Tile_memory& memory;
    uint2 position;
    Reduction reduction;

    auto slot(const uint level, const uint2 at) const -> threadgroup float4& { return (level & 1U) == 1U ? memory.odd[at.y * tile_threads + at.x] : memory.even[at.y * tile_reach + at.x]; }

    auto wanted(const uint level) const -> bool { return level < pyramid_level_slots && !metal::is_null_texture(levels[level]); }

    auto deepest() const -> uint {
        return fold(Steps<pyramid_level_slots>(), 0U, [&](const uint level, const uint held) { return wanted(level) ? level : held; });
    }

    auto stored(const uint level, const uint2 cell, const bool owned, const Weighed value) const -> Weighed {
        const bool written = owned && wanted(level);
        written ? levels[level].write(reduction.resolved(value), cell) : void();
        return value;
    }

    template <typename Row>
    auto operator()(const uint2 base, const uint2 tile, const uint first, const uint depth, const Row source) const -> void {
        const bool2 last = tile + 1U == level_extent(base, tile_levels);
        const auto start = [&](const uint level) { return tile << (tile_levels - level); };
        const auto end = [&](const uint level) { return (tile + 1U) << (tile_levels - level); };
        const auto owned = [&](const uint level, const uint2 cell) { return metal::all(cell < end(level) || last); };
        const auto owns_child = [](const uint2 parent, const uint2 extent, const uint2 child) { return metal::all(child < 2U * parent + 2U || parent + 1U == extent); };
        const auto needed = [&](const uint level, const uint2 cell) {
            const uint2 beyond = (base & ((1U << depth) - 1U)) >> level;
            const uint2 extent = level_extent(base, level);
            return metal::all(cell < metal::select(metal::min(end(level) + beyond, extent), extent, last));
        };
        const uint2 halves = level_extent(base, 1U);
        const uint2 quarters = level_extent(base, 2U);
        each(Steps<4U>(), [&](const uint copy) {
            const uint2 at = position + tile_threads * uint2(copy & 1U, copy >> 1U);
            const uint2 cell = start(2U) + at;
            const auto halved = [&](const uint2 child) {
                const bool written = owned(1U, child) && owns_child(cell, quarters, child);
                const auto writes = [&](const uint2 pixel) { return written && owns_child(child, halves, pixel); };
                const auto row = [&](const uint2 origin, const uint width) { return source(origin, width, writes); };
                return stored(first + 1U, child, written, reduction(child, base, row));
            };
            const auto across = [&](const uint2 origin, const uint width) { return reduction.row(origin, width, halved); };
            const auto kept = [&] { slot(2U, at) = reduction.encoded(stored(first + 2U, cell, owned(2U, cell), reduction(cell, halves, across))); };
            needed(2U, cell) ? kept() : void();
        });
        each(Steps<tile_levels - 2U>(metal::subsat(depth, 2U)), [&](const uint step) {
            const uint level = step + 3U;
            const uint2 cell = start(level) + position;
            const auto finer = [&](const uint2 child) { return reduction.decoded(slot(level - 1U, child - start(level - 1U))); };
            const auto across = [&](const uint2 origin, const uint width) { return reduction.row(origin, width, finer); };
            const auto kept = [&] { slot(level, position) = reduction.encoded(stored(first + level, cell, owned(level, cell), reduction(cell, level_extent(base, level - 1U), across))); };
            metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
            needed(level, cell) ? kept() : void();
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Map = Sample_identity>
static inline auto texels(const Tile tile, const metal::texture2d<float, metal::access::read> image, const Map map = {}, const uint2 origin = uint2(0U)) {
    return [=](const uint2 at, const uint width, const auto writes) {
        const int2 place = int2(origin + at);
        const auto [left, right] = clamped_pair<2, 1>(image, place);
        const metal::float3x4 read(left, right, width > 2U ? clamped(image, place, int2(2, 0)) : float4(0.0F));
        return collected<3U>([&](const uint column) {
            const uint2 pixel = at + uint2(column, 0U);
            return column < width ? tile.stored(0U, pixel, writes(pixel), tile.reduction.read(map(read[int(column)]))) : tile.reduction.empty();
        });
    };
}

template <typename Row>
static inline auto pyramid(const Tile tile, const Row source, const uint2 base, const uint2 group, coherent(device) device Pyramid_scratch* const scratch) -> void {
    const uint2 tiles = level_extent(base, tile_levels);
    const uint2 placed = grid_group(group, uint2(tile_threads));
    const uint deepest = tile.deepest();
    const uint rounds = metal::subsat(deepest, 1U) / tile_levels;
    coherent(device) device float4* const cells = reinterpret_cast<coherent(device) device float4*>(scratch + 1);
    coherent(device) device metal::atomic_uint* const finished = reinterpret_cast<coherent(device) device metal::atomic_uint*>(&scratch->finished);
    const bool leads = metal::all(tile.position == 0U);
    const auto kept = [&](const uint at) { cells[at] = tile.slot(tile_levels, uint2(0U)); };
    const auto handed = [&] {
        kept(placed.y * tiles.x + placed.x);
        tile.memory.finished = metal::atomic_fetch_add_explicit(finished, 1U, metal::memory_order_acq_rel, metal::mem_flags::mem_device) + 1U;
    };
    const auto raised = [&](const uint round, const uint offset) {
        const uint first = (round + 1U) * tile_levels;
        const uint2 extent = level_extent(base, first);
        const uint2 upper = level_extent(base, first + tile_levels);
        const uint next = offset + extent.x * extent.y;
        const auto cell = [&](const uint2 at) { return tile.reduction.decoded(float4(cells[offset + at.y * extent.x + at.x])); };
        const auto row = [&](const uint2 at, const uint width, const auto) { return tile.reduction.row(at, width, cell); };
        each(Steps<upper_side * upper_side>(upper.x * upper.y), [&](const uint index) {
            tile(extent, uint2(index % upper.x, index / upper.x), first, metal::min(deepest - first, tile_levels), row);
            (leads && round + 1U < rounds) ? kept(next + index) : void();
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_device);
        return next;
    };
    const auto joined = [&] {
        leads ? handed() : void();
        metal::threadgroup_barrier(metal::mem_flags::mem_device | metal::mem_flags::mem_threadgroup);
        return fold(Steps<upper_rounds>(tile.memory.finished == tiles.x * tiles.y ? rounds : 0U), 0U, raised);
    };
    tile(base, placed, 0U, metal::min(deepest, tile_levels), source);
    static_cast<void>(rounds > 0U ? joined() : 0U);
}

}
#endif
