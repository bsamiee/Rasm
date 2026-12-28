#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/pixel_format.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum {
    pyramid_tile_levels = 6U,
    pyramid_tile_threads = 1U << (pyramid_tile_levels - 2U),
    pyramid_tile_reach = 2U * pyramid_tile_threads - 1U,
    pyramid_level_slots = 2U * pyramid_tile_levels + 1U,
    pyramid_texel_bytes = 16U
};

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Pyramid_reduction : uint32_t {
    pyramid_reduction_mean,
    pyramid_reduction_least,
    pyramid_reduction_greatest,
    pyramid_reduction_range
} Pyramid_reduction;

typedef enum __attribute__((enum_extensibility(closed))) Pyramid_reading : uint32_t {
    pyramid_reading_picture,
    pyramid_reading_stops MEANING("Base-2 logarithm of light, premultiplied by its coverage"),
    pyramid_reading_range MEANING("Least and greatest in red and green, as a level of an earlier range holds them")
} Pyramid_reading;

typedef struct Imaging_pyramid {
    Pyramid_reduction reduction MEANING("What a texel keeps of those below it: their mean by area, the least, the greatest, or the least and greatest of red in red and green");
    Pyramid_reading reading MEANING("What is taken from the picture");
    float restraint MEANING("Share of its own light by which a texel weighs less in a mean, 0 for the plain mean, 1 to weigh light L by 1 / (1 + L)");
} Imaging_pyramid;

typedef struct Pyramid_scratch {
    uint32_t finished MEANING("Tiles done, 0 before each run");
    uint32_t reserved[3];
} Pyramid_scratch;

static_assert(sizeof(Imaging_pyramid) == 12U && alignof(Imaging_pyramid) == 4U);
static_assert(sizeof(Pyramid_scratch) == pyramid_texel_bytes && alignof(Pyramid_scratch) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
static inline uint32_t pyramid_level_side(const uint32_t side, const uint32_t level) {
    const uint32_t halved = side >> level;
    return halved == 0U ? 1U : halved;
}

static inline uint32_t pyramid_scratch_bytes(const uint32_t width, const uint32_t height) {
    return (1U + pyramid_level_side(width, pyramid_tile_levels) * pyramid_level_side(height, pyramid_tile_levels)) * pyramid_texel_bytes;
}

static inline uint32_t pyramid_tile_bytes(void) { return (pyramid_tile_reach * pyramid_tile_reach + pyramid_tile_threads * pyramid_tile_threads + 1U) * pyramid_texel_bytes; }
#else
namespace pyramids {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint tile_levels = pyramid_tile_levels;
constexpr constant uint tile_threads = pyramid_tile_threads;
constexpr constant uint tile_reach = pyramid_tile_reach;
constexpr constant uint upper_side = pixel_maximum_texture_side >> (2U * tile_levels);

// --- [TYPES] ---------------------------------------------------------------------------

struct Tile_memory {
    float4 even[tile_reach * tile_reach];
    float4 odd[tile_threads * tile_threads];
    uint finished;
};

static inline auto level_extent(const uint2 base, const uint level) -> uint2 { return metal::max(base >> level, 1U); }

struct Reduction {
    Imaging_pyramid settings;

    static auto of(const Pyramid_reduction reduction) -> Reduction { return {{.reduction = reduction, .reading = pyramid_reading_picture, .restraint = 0.0F}}; }

    auto extreme() const -> bool { return settings.reduction != pyramid_reduction_mean; }

    auto empty() const -> float4 { return float4(extreme() ? -INFINITY : 0.0F); }

    auto restrained() const -> bool { return settings.reduction == pyramid_reduction_mean && settings.reading == pyramid_reading_picture && settings.restraint > 0.0F; }

    auto merged(const float4 held, const float4 child, const float share) const -> float4 { return extreme() ? metal::fmax(held, child) : metal::fma(child, float4(share), held); }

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

    auto read(const float4 texel) const -> float4 {
        const auto weighed = [&] { return present(texel) ? texel / metal::fma(settings.restraint, metal::max(rec709_luma(texel.rgb), 0.0F), 1.0F) : float4(0.0F); };
        const auto logarithmic = [&] {
            const float level = metal::log2(straight_luma(texel));
            const float4 taken = (extreme() ? 1.0F : metal::saturate(texel.a)) * float4(level, 0.0F, 0.0F, 1.0F);
            return texel.a > 0.0F && metal::isfinite(level) ? ends(taken, taken) : empty();
        };
        switch (settings.reading) {
        case pyramid_reading_picture:
            return restrained() ? weighed() : ends(texel, texel);
        case pyramid_reading_stops:
            return logarithmic();
        case pyramid_reading_range:
            return ends(float4(texel.r), float4(texel.g));
        }
    }

    auto resolved(const float4 held) const -> float4 {
        const auto released = [&] { return held / metal::max(metal::fma(-settings.restraint, metal::max(rec709_luma(held.rgb), 0.0F), 1.0F), FLT_EPSILON); };
        switch (settings.reduction) {
        case pyramid_reduction_mean:
            return restrained() ? released() : held;
        case pyramid_reduction_greatest:
            return held;
        case pyramid_reduction_least:
            return -held;
        case pyramid_reduction_range:
            return float4(-held.r, held.g, 0.0F, 1.0F);
        }
    }

    template <typename Cell>
    auto row(const uint2 at, const uint width, const Cell cell) const -> metal::float3x4 {
        return metal::float3x4(cell(at), width > 1U ? cell(at + uint2(1U, 0U)) : empty(), width > 2U ? cell(at + uint2(2U, 0U)) : empty());
    }

    template <typename Row>
    auto operator()(const uint2 cell, const uint2 finer, const Row row) const -> float4 {
        const uint2 coarser = level_extent(finer, 1U);
        const uint2 odd = metal::select(finer & 1U, uint2(0U), finer == 1U);
        const uint2 count = metal::min(finer, 2U + odd);
        const float2 whole = float2(finer);
        const metal::float3x2 shares(float2(coarser - odd * cell) / whole, float2(coarser) / whole, float2(odd * (cell + 1U)) / whole);
        return fold(Steps<3U>(count.y), empty(), [&](const uint down, const float4 held) {
            const metal::float3x4 across = row(2U * cell + uint2(0U, down), count.x);
            const auto joined = [&](const float4 sum, const uint column) { return merged(sum, across[int(column)], shares[int(column)].x * shares[int(down)].y); };
            return joined(joined(joined(held, 0U), 1U), 2U);
        });
    }
};

struct Tile {
    const thread metal::array<metal::texture2d<float, metal::access::write>, pyramid_level_slots>& levels;
    threadgroup Tile_memory& memory;
    uint2 position;
    Reduction reduction;

    auto slot(const uint level, const uint2 at) const -> threadgroup float4& { return (level & 1U) == 1U ? memory.odd[at.y * tile_threads + at.x] : memory.even[at.y * tile_reach + at.x]; }

    auto stored(const uint level, const uint2 cell, const bool owned, const float4 value) const -> float4 {
        owned && !metal::is_null_texture(levels[level]) ? levels[level].write(reduction.resolved(value), cell) : void();
        return value;
    }

    template <typename Row>
    auto operator()(const uint2 base, const uint2 tile, const uint first, const Row source) const -> void {
        const bool2 last = tile + 1U == level_extent(base, tile_levels);
        const auto start = [&](const uint level) { return tile << (tile_levels - level); };
        const auto end = [&](const uint level) { return (tile + 1U) << (tile_levels - level); };
        const auto owned = [&](const uint level, const uint2 cell) { return metal::all(cell < end(level) || last); };
        const auto owns_child = [](const uint2 parent, const uint2 extent, const uint2 child) { return metal::all(child < 2U * parent + 2U || parent + 1U == extent); };
        const auto needed = [&](const uint level, const uint2 cell) {
            const uint2 beyond = (base & ((1U << tile_levels) - 1U)) >> level;
            return metal::all(cell < metal::min(end(level) + beyond, level_extent(base, level)));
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
            const auto kept = [&] { slot(2U, at) = stored(first + 2U, cell, owned(2U, cell), reduction(cell, halves, across)); };
            needed(2U, cell) ? kept() : void();
        });
        each(Steps<tile_levels - 2U>(), [&](const uint step) {
            const uint level = step + 3U;
            const uint2 cell = start(level) + position;
            const auto finer = [&](const uint2 child) { return float4(slot(level - 1U, child - start(level - 1U))); };
            const auto across = [&](const uint2 origin, const uint width) { return reduction.row(origin, width, finer); };
            const auto kept = [&] { slot(level, position) = stored(first + level, cell, owned(level, cell), reduction(cell, level_extent(base, level - 1U), across)); };
            metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
            needed(level, cell) ? kept() : void();
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Map = Sample_identity>
static inline auto texels(const Tile tile, const metal::texture2d<float, metal::access::read> image, const Map map = {}) {
    return [=](const uint2 at, const uint width, const auto writes) {
        const auto kept = [&](const uint column, const float4 texel) {
            const uint2 pixel = at + uint2(column, 0U);
            return column < width ? tile.stored(0U, pixel, writes(pixel), tile.reduction.read(map(texel))) : tile.reduction.empty();
        };
        const auto [left, right] = clamped_pair<2, 1>(image, int2(at));
        return metal::float3x4(kept(0U, left), kept(1U, right), kept(2U, width > 2U ? image.read(at + uint2(2U, 0U)) : float4(0.0F)));
    };
}

template <typename Row>
static inline auto pyramid(const Tile tile, const Row source, const uint2 base, const uint2 group, coherent(device) device Pyramid_scratch* const scratch) -> void {
    const uint2 tiles = level_extent(base, tile_levels);
    const uint count = tiles.x * tiles.y;
    tile(base, group, 0U, source);
    coherent(device) device float4* const wholes = reinterpret_cast<coherent(device) device float4*>(scratch + 1);
    coherent(device) device metal::atomic_uint* const finished = reinterpret_cast<coherent(device) device metal::atomic_uint*>(&scratch->finished);
    const auto handed = [&] {
        wholes[group.y * tiles.x + group.x] = tile.slot(tile_levels, uint2(0U));
        tile.memory.finished = metal::atomic_fetch_add_explicit(finished, 1U, metal::memory_order_acq_rel, metal::mem_flags::mem_device) + 1U;
    };
    const auto raised = [&] {
        metal::all(tile.position == 0U) ? handed() : void();
        metal::threadgroup_barrier(metal::mem_flags::mem_device | metal::mem_flags::mem_threadgroup);
        const uint2 upper = level_extent(tiles, tile_levels);
        const auto cell = [&](const uint2 at) { return float4(wholes[at.y * tiles.x + at.x]); };
        const auto row = [&](const uint2 at, const uint width, const auto) { return tile.reduction.row(at, width, cell); };
        each(Steps<upper_side * upper_side>(tile.memory.finished == count ? upper.x * upper.y : 0U), [&](const uint index) { tile(tiles, uint2(index % upper.x, index / upper.x), tile_levels, row); });
    };
    const bool more = fold(Steps<tile_levels>(), false, [&](const uint index, const bool found) { return found || !metal::is_null_texture(tile.levels[tile_levels + 1U + index]); });
    more ? raised() : void();
}

}
#endif
