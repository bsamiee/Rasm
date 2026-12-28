#pragma once

#include "graphics/imaging/relief/domain.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_cut_columns = 1024, material_cut_rows = 64, material_reduction_texels = 1024 };

enum { material_supplies_buffer = 13, material_supplies_constant = 5, material_supplies_most = 128 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Material_region {
    metal_packed_quaternion turn MEANING("Rotation from the domain into the material");
    packed_float3 origin MEANING("Point of the material in meters under the first corner of the domain");
    float feather MEANING("Meters the two ends of a tile blend over along its cut");
    Relief_domain domain;
    metal_grid_origin extent;
    metal_grid_origin first;
    metal_grid_origin continued;
    metal_grid_origin cut MEANING("Texels across the overlap a cut is searched in, and its places along the tile");
    uint32_t stride;
    uint32_t moved MEANING("1 where a break moved the matter in view, whose place on the domain each surface states");
    uint32_t words MEANING("Texels along each side of the block a coarser texel covers");
    uint32_t word MEANING("First texel of that block a pass adds");
    uint64_t rows;
    uint32_t axis;
    uint32_t margin;
    float spacing MEANING("Meters from one place of the cut to the next");
    float stretch MEANING("Most a regular spacing may change by to close the tile");
    float finest MEANING("Smallest radius the shape of the relief is measured at, 0 for a flat surface");
    uint32_t whole;
    uint32_t lane MEANING("Lane of the property water carried off");
    uint32_t windowed MEANING("1 where a map measured over a window is bound, 0 where it covers the whole domain");
    uint32_t slot MEANING("Material the bake forms among those a texture of slots names");
    uint32_t object;
    uint32_t instance;
    uint32_t face;
    metal_grid_origin mapped MEANING("Place of the first texel in the maps measured around it");
    Relief_domain measured MEANING("Domain of those maps, which can end before the wall does");
    float spanned MEANING("Meters of relief the surface is formed without, by steps as wide as half of it, 0 for the steps of a texel");
} Material_region;

typedef struct Material_supply {
    metal_table_texture map;
    uint32_t property MEANING("Rows of one property follow each other, the smallest radius first");
    uint32_t finished MEANING("1 for the finished surface, 0 for the object alone");
    float radius MEANING("Meters it was measured within, 0 for no size");
    uint32_t channels MEANING("Channel each lane of the property is read from, a byte for each");
    float scale MEANING("Value of a lane for each unit stored, 0 for a lane no channel holds")[4];
    float bias[4];
} Material_supply;

static_assert(sizeof(Material_region) == 184U && __builtin_offsetof(Material_region, rows) == 96U);
static_assert(sizeof(Material_supply) == 56U);

#ifdef __METAL_VERSION__

constant uint material_supplies_stated [[function_constant(material_supplies_constant)]];
constant uint material_supply_count = metal::is_function_constant_defined(material_supplies_stated) ? material_supplies_stated : 0U;
constant bool material_has_supplies = material_supply_count > 0U;

static inline auto extent_of(const constant Material_region& region) -> uint2 { return uint2(region.extent.x, region.extent.y); }

static inline auto size_of(const constant Material_region& region) -> float2 { return float2(extent_of(region)) * float2(region.domain.texel_size); }

struct Bake_pixel {
    uint2 pixel;
    uint index;
    uint2 stored;

    explicit Bake_pixel(const constant Material_region& region)
        : pixel{grid_position()}, index{(pixel.y - region.first.y) * region.stride + pixel.x - region.first.x}, stored{region.whole != 0U ? pixel : pixel - uint2(region.first.x, region.first.y)} {}
};

struct Raster_place {
    float2 at;
    metal::float2x2 steps = metal::float2x2(1.0F);

    static auto over(const Surface_location within, const constant Material_region& region) -> Raster_place {
        const float2 scale = safe_div(float2(1.0F), float2(region.domain.texel_size));
        return {within.point.xy * scale, metal::float2x2(within.dx.xy * scale, within.dy.xy * scale)};
    }

    static auto of(const Surface_location within, const constant Material_region& region) -> Raster_place {
        const Raster_place held = over(within, region);
        return {held.at - float2(extent_of(region) * uint2(region.continued.x, region.continued.y)), held.steps};
    }

    auto texel(const Relief_domain domain, const uint2 extent) const -> uint2 { return uint2(metal::max(texel_index(domain, int2(metal::floor(at)), extent), int2(0))); }

    auto beside() const -> float2 { return metal::fract(at) - 0.5F; }

    auto seen(const Dual<2> field) const -> Dual<2> { return field.pulled_back(steps); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TEXELS]

static inline auto window_origin(const constant Material_region& region) -> int2 { return int2(region.mapped.x, region.mapped.y) - int2(region.first.x, region.first.y); }

static inline auto coverage_at(metal::texture2d<float, metal::access::read> positions, metal::texture2d<uint, metal::access::read> slots, const constant Material_region& region, const uint2 pixel)
    -> float {
    return read_or(slots, pixel, uint4(region.slot)).x == region.slot ? read_or(positions, pixel, float4(1.0F)).a : 0.0F;
}

static inline auto continued_pixel(const constant Material_region& region, const uint2 pixel) -> uint2 { return pixel + extent_of(region) * uint2(region.continued.x, region.continued.y); }

// --- [LOCATIONS]

static inline auto within(const Surface_location at, const constant Material_region& region) -> Surface_location {
    return rotated(float4(region.turn) * float4(-1.0F, -1.0F, -1.0F, 1.0F), at.shifted(-float3(region.origin)));
}

static inline auto raster_place(const uint2 pixel, const Surface_location site, const constant Material_region& region) -> Raster_place {
    return region.moved != 0U ? Raster_place::of(within(site, region), region) : Raster_place{shading::sample_position(pixel)};
}

static inline auto placed(const Surface_location at, const constant Material_region& region) -> Surface_location { return rotated(float4(region.turn), at).shifted(float3(region.origin)); }

static inline auto planar(const float3 point, const float2 step) -> Surface_location { return {point, float3(step.x, 0.0F, 0.0F), float3(0.0F, step.y, 0.0F)}; }

static inline auto period_of(const constant Material_region& region) -> Pattern_period {
    return {metal::select(float2(0.0F), size_of(region), wraps(region.domain, metal_wrap_mode_code_periodic)), region.stretch};
}

static inline auto tiled(const Surface_location at, const constant Material_region& region) -> Surface_location {
    const float2 length = period_of(region).length;
    const auto side = [&](const float3 way) { return rotated(region.turn, way); };
    return with<&Surface_location::sides>(at, metal::array<metal::packed_float3, 2>{{side(float3(length.x, 0.0F, 0.0F)), side(float3(0.0F, length.y, 0.0F))}});
}

static inline auto spread(const Surface_location at, const constant Material_region& region) -> Surface_location {
    const float scale = metal::max(safe_div(0.5F * region.spanned, at.footprint()), 1.0F);
    return scale > 1.0F ? at.widened(scale) : at;
}

// --- [MAPS]

template <typename Texture>
[[gnu::always_inline]] static inline auto spanning_duals(const Texture map, const Raster_place seat, const constant Material_region& region) -> metal::array<Dual<2>, 4> {
    constexpr uint most = 4U;
    const float2 scale = float2(texture_extent(map)) / float2(extent_of(region));
    const metal::float2x2 steps(seat.steps[0] * scale, seat.steps[1] * scale);
    const uint side = uint(metal::clamp(metal::ceil(0.5F * metal::max(metal::length(steps[0]), metal::length(steps[1]))), 1.0F, float(most)));
    const float share = 1.0F / float(side * side);
    const auto lanes = fold(Steps<most * most>(side * side), metal::array<Dual<2>, 4>{}, [&](const uint index, const metal::array<Dual<2>, 4> held) {
        const float2 apart = (float2(uint2(index % side, index / side)) + 0.5F) / float(side) - 0.5F;
        const auto own = image_duals(map, region.domain, seat.at * scale + steps * apart);
        return collected<4>([&](const uint lane) { return held[lane] + own[lane] * share; });
    });
    return collected<4>([&](const uint lane) { return lanes[lane].pulled_back(steps); });
}

static inline auto values_of(const metal::array<Dual<2>, 4> lanes) -> float4 { return float4(lanes[0].value, lanes[1].value, lanes[2].value, lanes[3].value); }

// --- [SUPPLIES]

static inline auto combine_curvatures(const float2 relief, const float2 object) -> float2 {
    const float2 spans(relief.x - relief.y, object.x - object.y);
    const float narrowing = safe_div(spans.x * spans.y, spans.x + spans.y + metal::length(spans));
    return relief + object + float2(-narrowing, narrowing);
}

struct Supplied {
    float4 value;
    bool finished;
};

template <typename Read>
struct Supplies {
    constant Material_supply* rows;
    Read read MEANING("Four channels of a map at the place in view");

    auto lanes(const uint index) const -> metal::array<Dual<2>, 4> {
        constant Material_supply& row = rows[index];
        const auto held = read(row.map);
        return collected<4>([&](const uint lane) { return held[row.channels >> (8U * lane) & 3U] * row.scale[lane] + row.bias[lane]; });
    }

    auto opens(const uint index) const -> bool { return index == 0U || rows[index - 1U].property != rows[index].property; }

    auto within(const uint property, const float radius, const float4 absent) const -> Supplied {
        constexpr uint none = ~0U;
        const uint found = fold(Steps<material_supplies_most>(material_supply_count), none, [&](const uint index, const uint held) {
            return rows[index].property == property && (held == none || rows[held].radius < radius) ? index : held;
        });
        return found != none ? Supplied{values_of(lanes(found)), rows[found].finished != 0U} : Supplied{absent, false};
    }

    auto sky(const float4 relief) const -> float4 {
        const float3 square(0.0F, 0.0F, 1.0F);
        const Supplied way = within(material_property_sky, 0.0F, float4(square, 0.0F));
        const Supplied open = within(material_property_visibility, 0.0F, float4(1.0F));
        const float3 toward = way.finished ? way.value.xyz : relief.xyz + way.value.xyz - square;
        return float4(safe_normalize(toward), open.finished ? open.value.x : relief.w * open.value.x);
    }

    auto convexity(const float2 relief, const float radius) const -> float2 {
        const Supplied object = within(material_property_convexity, radius, float4(0.0F));
        return object.finished ? object.value.xy : combine_curvatures(relief, object.value.xy);
    }
};

template <typename Read>
Supplies(constant Material_supply*, Read) -> Supplies<Read>;

static inline auto held_lanes(const float4 lanes) -> metal::array<Dual<2>, 4> {
    return collected<4>([&](const uint lane) { return Dual<2>(lanes[lane]); });
}

static inline auto supplied_over(constant Material_supply* const rows, const Raster_place seat, const constant Material_region& region) {
    return Supplies{rows, [=, &region](const metal_table_texture map) { return spanning_duals(map, seat, region); }};
}

#endif
