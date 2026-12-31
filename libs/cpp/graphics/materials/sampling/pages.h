#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/relief/domain.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/location.h"
#else
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum {
    material_page_side = 128,
    material_page_border = 8,
    material_page_slot = material_page_side + 2 * material_page_border,
    material_page_levels = 20,
    material_page_keys = 1U << 13U,
    material_page_probes = 32,
    material_points_together = 256
};

enum { material_points_buffer = 9, material_pages_buffer = 10, material_listed_buffer = 11, material_slots_buffer = 12, material_points_constant = 4 };

enum : uint32_t { material_object_absent = 0xFFFFFFFFU };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_point {
    packed_float3 at MEANING("Place on the domain in meters, from its first corner");
    packed_float3 dx MEANING("Step to the right in meters on the body");
    packed_float3 dy MEANING("Step down in meters on the body");
    float outward MEANING("Sign of the normal pointing out of the body");
    uint32_t target MEANING("Texel the result goes to, across in the low 16 bits");
    uint32_t entry MEANING("Entry of its object among those of the call");
    uint32_t object;
    uint32_t instance;
    uint32_t face;
    float coverage;
} material_point;

typedef struct material_sampled_object {
    uint32_t slot MEANING("Number of the surface in slots");
    uint32_t object MEANING("Numbers its pieces are drawn by, as in material_instance, so the surface looks the same in a bake");
    uint32_t instance;
    uint32_t face;
} material_sampled_object;

typedef struct material_sampling_batch {
    uint32_t first MEANING("First point, texel or result of the batch");
    uint32_t count MEANING("Points the batch joins");
    uint32_t objects;
    float spacing;
} material_sampling_batch;

typedef struct material_page {
    packed_float2 texel MEANING("Width and height of its texels in meters");
    int32_t x MEANING("First texel of its slot, in the texels of the level and with the border");
    int32_t y;
    uint32_t level;
    uint32_t object;
    uint32_t corner MEANING("Texel of the prepared maps that slot starts at, across in the low 16 bits");
    uint32_t reserved;
} material_page;

typedef struct material_listed {
    shading_kernel_origin first MEANING("First page listed, across and down");
    shading_kernel_origin pages MEANING("Pages listed across and down");
    uint32_t entry MEANING("Place of the first among the slots, which count from 1 and hold 0 for a page nobody prepared");
    uint32_t reserved;
} material_listed;

typedef struct material_level {
    packed_float2 texel MEANING("Width and height of a texel in meters");
    shading_kernel_origin pages MEANING("Pages of the whole domain across and down");
    uint32_t before MEANING("Pages of every finer level together");
    uint32_t reserved;
} material_level;

typedef struct material_pages {
    packed_quaternion turn MEANING("Rotation from the domain into the material");
    packed_float3 origin MEANING("Point of the material in meters under the first corner of the domain");
    float texel MEANING("Side of a texel of the finest level in meters");
    packed_float2 size MEANING("Width and height of the domain in meters");
    shading_texture_wrap across;
    shading_texture_wrap down;
    uint32_t levels;
    uint32_t columns MEANING("Slots side by side in a prepared map");
    uint32_t count MEANING("Pages of one object at every level together");
    float bias MEANING("Levels the relief is read coarser than the points it is seen at");
    packed_float2 closing MEANING("Meters past the left and the top edge over which a repeating tile may be cut, 0 for none");
    material_level level[material_page_levels];
} material_pages;

static_assert(sizeof(material_point) == 64U && sizeof(material_sampled_object) == 16U && sizeof(material_sampling_batch) == 16U);
static_assert(sizeof(material_page) == 32U && sizeof(material_listed) == 24U && sizeof(material_level) == 24U);
static_assert(sizeof(material_pages) == 552U && __builtin_offsetof(material_pages, level) == 72U);

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constant bool material_points_stated [[function_constant(material_points_constant)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Page_place {
    float2 at;
    float2 texel;
    bool held;
};

static inline auto repeated(constant material_pages& table, const float2 at) -> float2 {
    const float2 size(table.size);
    return table.texel <= 0.0F ? at : metal::select(at, at - size * metal::floor(at / size), bool2(table.across == shading_texture_wrap_periodic, table.down == shading_texture_wrap_periodic));
}

struct Prepared_pages {
    constant material_pages& table;
    const device material_listed* listed;
    const device uint* slots;
    uint object;

    // --- [PLACES]

    auto wrapped(const float2 at) const -> float2 { return metal::clamp(repeated(table, at), 0.0F, float2(table.size)); }

    auto page_of(const uint level, const float2 point) const -> float2 {
        const auto pages = table.level[level].pages;
        return metal::clamp(metal::floor(point / float(material_page_side)), 0.0F, float2(pages.x, pages.y) - 1.0F);
    }

    auto place(const uint level, const float2 at) const -> Page_place {
        const material_listed held = listed[object * table.levels + level];
        const float2 texel(table.level[level].texel);
        const float2 point = at / texel;
        const float2 page = page_of(level, point);
        const int2 within = int2(page) - int2(int(held.first.x), int(held.first.y));
        const bool inside = metal::all(within >= 0) && metal::all(within < int2(int(held.pages.x), int(held.pages.y)));
        const uint slot = inside ? slots[held.entry + uint(within.y) * held.pages.x + uint(within.x)] : 0U;
        const uint number = metal::max(slot, 1U) - 1U;
        const float2 corner = float2(number % table.columns, number / table.columns) * float(material_page_slot) + float(material_page_border);
        return {point - page * float(material_page_side) + corner, texel, slot != 0U};
    }

    auto prepared(const uint level, const float2 at) const -> Page_place {
        return fold(
            Steps<material_page_levels>(metal::subsat(table.levels, level)),
            Page_place{float2(0.0F), float2(1.0F), false},
            [&](const uint step, const Page_place) { return place(level + step, at); },
            [](const Page_place found) { return !found.held; });
    }

    // --- [LEVELS]

    auto level_of(const metal::float2x2 steps) const -> float { return 0.5F * metal::log2(metal::abs(metal::determinant(steps)) / (table.texel * table.texel)) + table.bias; }

    auto level_of(const float radius) const -> float {
        const float reach = radius / table.texel;
        return cubic_bspline_level(0.25F * reach * reach);
    }

    auto held_level(const float level) const -> float { return metal::clamp(level, 0.0F, float(table.levels - 1U)); }

    // --- [READS]

    auto height(const metal::texture2d<float, metal::access::sample> heights, const float2 at, const float level) const -> float {
        return heights.sample(edge_linear, prepared(uint(metal::rint(held_level(level))), wrapped(at)).at).r;
    }

    template <typename Texture>
    [[gnu::always_inline]] auto duals(const Texture map, const float2 at, const float level) const -> metal::array<Dual<2>, 4> {
        return by_reference([&]() __attribute__((always_inline)) -> metal::array<Dual<2>, 4> {
            const float2 point = wrapped(at);
            const float wanted = held_level(level);
            const uint below = uint(wanted);
            const float share = wanted - float(below);
            const auto read = [&](const uint from) __attribute__((always_inline)) {
                const Page_place found = prepared(from, point);
                const auto lanes = image_duals(map, imaging_relief_domain{packed_float2(1.0F), shading_texture_wrap_clamp, shading_texture_wrap_clamp}, found.at);
                const metal::float2x2 density(float2(1.0F / found.texel.x, 0.0F), float2(0.0F, 1.0F / found.texel.y));
                return collected<4>([&](const uint lane) __attribute__((always_inline)) { return lanes[lane].pulled_back(density); });
            };
            const auto fine = read(below);
            const auto between = [&]() __attribute__((always_inline)) {
                const auto coarse = read(below + 1U);
                return collected<4>([&](const uint lane) { return mix(fine[lane], coarse[lane], share); });
            };
            return share > 0.0F ? between() : fine;
        });
    }

    template <typename Texture>
    [[gnu::always_inline]] auto seen(const Texture map, const Surface_location over) const -> metal::array<Dual<2>, 4> {
        const auto steps = over.plane_jacobian();
        const auto lanes = duals(map, over.point.xy, level_of(steps));
        return collected<4>([&](const uint lane) __attribute__((always_inline)) { return lanes[lane].pulled_back(steps); });
    }

    auto relief(const metal::texture2d<float, metal::access::sample> heights, const Surface_location& over, const float radius) const -> Dual<2> {
        return duals(heights, over.point.xy, metal::max(level_of(over.plane_jacobian()), level_of(radius)))[0];
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto material_has_points() -> bool { return is_function_constant_defined(material_points_stated) && material_points_stated; }

static inline auto packed_texel(const uint2 at) -> uint { return at.x | (at.y << 16U); }

static inline auto unpacked_texel(const uint packed) -> uint2 { return uint2(packed & 0xFFFFU, packed >> 16U); }

static inline auto footprint_along(const metal::float2x2 steps, const float finest) -> metal::float2x2 {
    constexpr float narrowest = 1.0F / 64.0F;
    const auto axes = metal::transpose(steps);
    const float vertical = metal::length(axes[1]);
    const float widest = metal::max(metal::length(axes[0]), vertical);
    const float least = widest > 0.0F ? narrowest * widest : finest;
    const float height = metal::max(vertical, least);
    return metal::float2x2(float2(metal::max(metal::abs(metal::determinant(steps)) / height, least), 0.0F), float2(metal::dot(axes[0], axes[1]) / height, height));
}

static inline auto listed_point(const Surface_location& at, const uint target, const uint entry, const material_sampled_object own, const float coverage) -> material_point {
    return {packed_float3(at.point), packed_float3(at.dx), packed_float3(at.dy), at.outward, target, entry, own.object, own.instance, own.face, coverage};
}

static inline auto place_of(const material_point point) -> Surface_location { return {float3(point.at), float3(point.dx), float3(point.dy), point.outward}; }

#endif
