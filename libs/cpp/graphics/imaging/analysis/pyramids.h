#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/pixel_format.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/textures.h"
#endif

enum {
    pyramid_tile_levels = 6U,
    pyramid_tile_threads = 1U << (pyramid_tile_levels - 2U),
    pyramid_tile_reach = 2U * pyramid_tile_threads - 1U,
    pyramid_level_slots = 2U * pyramid_tile_levels + 1U
};

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Pyramid_scratch {
    uint32_t finished MEANING("Tiles done, 0 before each run");
    uint32_t reserved[3];
} Pyramid_scratch;

static_assert(sizeof(Pyramid_scratch) == 16U && alignof(Pyramid_scratch) == 4U);

#ifdef __METAL_VERSION__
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

template <auto& Read, auto& Resolve, bool Peak>
struct Reduction {
    static auto empty() -> float4 { return float4(Peak ? -INFINITY : 0.0F); }

    static auto merged(const float4 held, const float4 child, const float share) -> float4 { return Peak ? metal::fmax(held, child) : metal::fma(child, float4(share), held); }

    static auto read(const float4 texel) -> float4 { return Read(texel); }

    static auto resolved(const float4 held) -> float4 { return Resolve(held); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CHANNELS]

inline auto unchanged(const float4 texel) -> float4 { return texel; }

inline auto negated(const float4 texel) -> float4 { return -texel; }

inline auto opposed(const float4 texel) -> float4 { return float4(-texel.r, texel.r, 0.0F, 1.0F); }

inline auto spanned(const float4 held) -> float4 { return float4(-held.r, held.g, 0.0F, 1.0F); }

inline auto lit_level(const float4 texel) -> float4 {
    const float level = straight_luma(texel);
    return texel.a > 0.0F && level > 0.0F && metal::isfinite(level) ? float4(metal::log2(level), 0.0F, 0.0F, 1.0F) : float4(0.0F);
}

inline auto mean_level(const float4 held) -> float4 { return held.a > 0.0F ? float4(float3(held.r / held.a), held.a) : float4(0.0F); }

// --- [LEVELS]

static inline auto level_extent(const uint2 base, const uint level) -> uint2 { return metal::max(base >> level, 1U); }

template <typename Kind, typename Cell>
static inline auto row_of(const Cell cell) {
    return [=](const uint2 at, const uint width) { return metal::float3x4(cell(at), width > 1U ? cell(at + uint2(1U, 0U)) : Kind::empty(), width > 2U ? cell(at + uint2(2U, 0U)) : Kind::empty()); };
}

template <typename Kind, typename Row>
static inline auto reduced(const uint2 cell, const uint2 finer, const Row row) -> float4 {
    const uint2 coarser = level_extent(finer, 1U);
    const uint2 odd = metal::select(finer & 1U, uint2(0U), finer == 1U);
    const uint2 count = metal::min(finer, 2U + odd);
    const float2 whole = float2(finer);
    const metal::float3x2 shares(float2(coarser - odd * cell) / whole, float2(coarser) / whole, float2(odd * (cell + 1U)) / whole);
    return fold(Steps<3U>(count.y), Kind::empty(), [&](const uint down, const float4 held) {
        const metal::float3x4 across = row(2U * cell + uint2(0U, down), count.x);
        const auto merged = [&](const float4 sum, const uint column) { return Kind::merged(sum, across[int(column)], shares[int(column)].x * shares[int(down)].y); };
        return merged(merged(merged(held, 0U), 1U), 2U);
    });
}

template <typename Kind>
struct Tile {
    const thread metal::array<metal::texture2d<float, metal::access::write>, pyramid_level_slots>& levels;
    threadgroup Tile_memory& memory;
    uint2 position;

    auto slot(const uint level, const uint2 at) const -> threadgroup float4& { return (level & 1U) == 1U ? memory.odd[at.y * tile_threads + at.x] : memory.even[at.y * tile_reach + at.x]; }

    auto stored(const uint level, const uint2 cell, const bool owned, const float4 value) const -> float4 {
        owned && !metal::is_null_texture(levels[level]) ? levels[level].write(Kind::resolved(value), cell) : void();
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
                return stored(first + 1U, child, written, reduced<Kind>(child, base, row));
            };
            const auto kept = [&] { slot(2U, at) = stored(first + 2U, cell, owned(2U, cell), reduced<Kind>(cell, halves, row_of<Kind>(halved))); };
            needed(2U, cell) ? kept() : void();
        });
        each(Steps<tile_levels - 2U>(), [&](const uint step) {
            const uint level = step + 3U;
            const uint2 cell = start(level) + position;
            const auto finer = [&](const uint2 child) { return float4(slot(level - 1U, child - start(level - 1U))); };
            const auto kept = [&] { slot(level, position) = stored(first + level, cell, owned(level, cell), reduced<Kind>(cell, level_extent(base, level - 1U), row_of<Kind>(finer))); };
            metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
            needed(level, cell) ? kept() : void();
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    }
};

template <typename Kind, typename Texture, typename Map = Sample_identity>
static inline auto texels(const Tile<Kind> tile, const Texture image, const Map map = {}) {
    return [=](const uint2 at, const uint width, const auto writes) {
        const auto kept = [&](const uint column, const float4 texel) {
            const uint2 pixel = at + uint2(column, 0U);
            return column < width ? tile.stored(0U, pixel, writes(pixel), Kind::read(map(texel))) : Kind::empty();
        };
        const auto [left, right] = image.template block_read<2, 1>(edge_texels, int2(at));
        return metal::float3x4(kept(0U, float4(left)), kept(1U, float4(right)), kept(2U, width > 2U ? float4(image.read(at + uint2(2U, 0U))) : float4(0.0F)));
    };
}

template <typename Kind, typename Row>
static inline auto pyramid(const Tile<Kind> tile, const Row source, const uint2 base, const uint2 group, coherent(device) device Pyramid_scratch* const scratch) -> void {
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
        const auto row = [&](const uint2 at, const uint width, const auto) { return row_of<Kind>(cell)(at, width); };
        each(Steps<upper_side * upper_side>(tile.memory.finished == count ? upper.x * upper.y : 0U), [&](const uint index) { tile(tiles, uint2(index % upper.x, index / upper.x), tile_levels, row); });
    };
    const bool more = fold(Steps<tile_levels>(), false, [&](const uint index, const bool found) { return found || !metal::is_null_texture(tile.levels[tile_levels + 1U + index]); });
    more ? raised() : void();
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Kind, typename Source = metal::texture2d<float, metal::access::read>>
[[kernel, required_threads_per_threadgroup(pyramids::tile_threads, pyramids::tile_threads, 1)]] void image_levels(
    metal::array<metal::texture2d<float, metal::access::write>, pyramid_level_slots> levels [[texture(0)]],
    Source source [[texture(pyramid_level_slots)]],
    coherent(device) device Pyramid_scratch* scratch [[buffer(0)]],
    threadgroup pyramids::Tile_memory& memory [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint2 position [[thread_position_in_threadgroup]]) {
    const pyramids::Tile<Kind> tile{levels, memory, position};
    pyramids::pyramid(tile, pyramids::texels(tile, source), texture_extent(source), group, scratch);
}
#endif
