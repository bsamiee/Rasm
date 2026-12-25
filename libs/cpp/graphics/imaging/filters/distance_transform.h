#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/sampling.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Flood_seeds {
    float threshold MEANING("A texel is a site where a chosen channel lies above this");
    uint32_t first MEANING("Channels that make the first set of sites, bit 0 for red");
    uint32_t second MEANING("Channels that make the second set of sites, 0 for none");
    uint32_t complement MEANING("1 to make the second set of the texels that fail its test");
} Flood_seeds;

typedef struct Jump_flood {
    int32_t step MEANING("Texels to each neighbor asked: half the longest distance rounded up to a power of 2, then half as many down to 1, and 1 once more");
} Jump_flood;

static_assert(sizeof(Flood_seeds) == 16U && alignof(Flood_seeds) == 4U);
static_assert(sizeof(Jump_flood) == 4U && alignof(Jump_flood) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float flood_label_scale = float(USHRT_MAX);

static inline auto flood_label(const int4 sites) -> float4 { return float4(sites + 1) / flood_label_scale; }

static inline auto flood_sites(const float4 label) -> int4 { return int4(metal::rint(label * flood_label_scale)) - 1; }

static inline auto flooded(const metal::texture2d<float, metal::access::read> labels, const uint2 position, const int step) -> int4 {
    constexpr metal::sampler border(metal::coord::pixel, metal::address::clamp_to_zero);
    const int2 own = int2(position);
    const auto distances = [&](const int4 sites) {
        const int4 delta = sites - own.xyxy;
        return metal::select(int2(INT_MAX), delta.xz * delta.xz + delta.yw * delta.yw, sites.xz >= 0);
    };
    struct Nearest {
        int4 sites;
        int2 squared;
    };
    const int4 held = flood_sites(labels.read(position));
    return fold(Steps<8U>(), Nearest{held, distances(held)}, [&](const uint tap, const Nearest nearest) {
        const int cell = int(tap + tap / 4U);
        const int4 sites = flood_sites(labels.read(border, own + step * int2(cell % 3 - 1, cell / 3 - 1)));
        const int2 squared = distances(sites);
        const bool2 earlier = sites.yw < nearest.sites.yw || (sites.yw == nearest.sites.yw && sites.xz < nearest.sites.xz);
        const bool2 closer = squared < nearest.squared || (squared == nearest.squared && squared < INT_MAX && earlier);
        return Nearest{metal::select(nearest.sites, sites, closer.xxyy), metal::min(squared, nearest.squared)};
    }).sites;
}
#endif
