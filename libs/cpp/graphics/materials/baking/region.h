#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/relief/domain.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/texel.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_cut_columns = 1024, material_cut_rows = 64, material_reduction_texels = 1024 };

enum { material_piece_lanes = 4, material_piece_probes = 32, material_pieces_side = 512, material_spanned_side = 8 };

enum { material_supplies_buffer = 13, material_supplies_constant = 5, material_supplies_most = 128, material_supply_lanes = 5 };

enum {
    material_stock_constant = 8,
    material_outlines_constant,
    material_places_constant,
    material_regions_constant,
    material_before_constant,
    material_reached_constant,
    material_tops_constant,
    material_partials_constant
};

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_region {
    packed_quaternion turn MEANING("Rotation from the domain into the material");
    packed_float3 origin MEANING("Point of the material in meters under the first corner of the domain");
    float feather MEANING("Meters the two ends of a tile blend over along its cut");
    imaging_relief_domain domain;
    shading_kernel_origin extent;
    shading_kernel_origin first;
    shading_kernel_origin continued;
    shading_kernel_origin cut MEANING("Texels across the overlap a cut is searched in, and its places along the tile");
    uint32_t stride;
    uint32_t moved MEANING("1 where a break moved the matter in view, whose place on the domain each surface states");
    uint32_t words MEANING("Texels along each side of the block a coarser texel covers");
    uint32_t word MEANING("First texel of that block a pass adds");
    uint64_t rows;
    uint32_t axis;
    uint32_t margin;
    float spacing MEANING("Meters from one place of the cut to the next");
    float stretch MEANING("Most a regular spacing may change by to close the tile");
    float finest MEANING("Smallest of the radii a surface holds its convexity at, 0 where a pass measures none");
    uint32_t whole;
    uint32_t lane MEANING("Lane of the property water carried off");
    uint32_t windowed MEANING("1 where a map measured over a window is bound, 0 where it covers the whole domain");
    uint32_t slot MEANING("Material the bake forms among those a texture of slots names");
    uint32_t object;
    uint32_t instance;
    uint32_t face;
    shading_kernel_origin mapped MEANING("Place of the first texel in the maps measured around it");
    imaging_relief_domain measured MEANING("Domain of those maps, which can end before the wall does");
    float spanned MEANING("Meters of relief the surface is formed without, by steps as wide as half of it, 0 for the steps of a texel");
    uint32_t solid MEANING("1 where positions state an object, which has no flat whole");
    uint32_t node MEANING("Surface number to record at a sampled point, 0 when the caller needs no stage");
} material_region;

#ifdef __METAL_VERSION__
typedef metal::texture2d<uint, metal::access::read> material_name_texture;
#else
typedef struct material_name_texture {
    uint64_t handle SLOT(gpu);
} material_name_texture;
#endif

typedef struct material_supply_row {
    shading_texture_table map MEANING("Numbers of a property, none for an identity");
    material_name_texture names MEANING("Whole numbers of an identity, none for any other property");
    uint32_t property MEANING("Rows of one property follow each other, the smallest radius first and those of one radius as they were given");
    uint32_t finished MEANING("1 for the finished surface, 0 for the object alone");
    float radius MEANING("Meters it was measured within, 0 for no size");
    uint32_t channels MEANING("Channel each lane of the property is read from, then that of the share it covers, 4 bits for each");
    float scale MEANING("Value of a lane for each unit stored, 0 for a lane no channel holds")[material_supply_lanes];
    float bias[material_supply_lanes];
} material_supply_row;

typedef struct material_piece_measure {
    uint32_t property;
    float radius MEANING("Meters it was measured within");
    uint32_t side MEANING("Entries of a table of pieces across and down");
} material_piece_measure;

typedef struct material_piece_sums {
    uint32_t key MEANING("Element of the piece, 0 for an open entry. The first entry stays open and holds the whole surface");
    uint32_t area MEANING("Sum of the area of its texels, in 256ths of the square of a texel, low word first")[2];
    uint32_t sums MEANING("Sums of that area times each lane, in steps of 1/4096")[material_piece_lanes][2];
} material_piece_sums;

static_assert(sizeof(material_piece_measure) == 12U && sizeof(material_piece_sums) == 44U);
static_assert(sizeof(material_region) == 192U && __builtin_offsetof(material_region, rows) == 96U);
static_assert(sizeof(material_name_texture) == 8U && sizeof(material_supply_row) == 72U);

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constant uint material_supplies_stated [[function_constant(material_supplies_constant)]];
constant bool material_reached_stated [[function_constant(material_reached_constant)]];

// --- [TYPES] ---------------------------------------------------------------------------

static inline auto extent_of(const constant material_region& region) -> uint2 { return uint2(region.extent.x, region.extent.y); }

struct Bake_pixel {
    uint2 pixel;
    uint index;
    uint2 stored;

    explicit Bake_pixel(const constant material_region& region)
        : pixel{grid_position()}, index{(pixel.y - region.first.y) * region.stride + pixel.x - region.first.x}, stored{region.whole != 0U ? pixel : pixel - uint2(region.first.x, region.first.y)} {}
};

struct Raster_place {
    float2 at;
    metal::float2x2 steps = metal::float2x2(1.0F);

    static auto over(const Surface_location within, const constant material_region& region) -> Raster_place {
        const float2 scale = safe_div(float2(1.0F), float2(region.domain.texel_size));
        return {within.point.xy * scale, metal::float2x2(within.dx.xy * scale, within.dy.xy * scale)};
    }

    static auto of(const Surface_location within, const constant material_region& region) -> Raster_place {
        const Raster_place held = over(within, region);
        return {held.at - float2(extent_of(region) * uint2(region.continued.x, region.continued.y)), held.steps};
    }

    auto texel(const imaging_relief_domain domain, const uint2 extent) const -> uint2 { return uint2(metal::max(texel_index(domain, int2(metal::floor(at)), extent), int2(0))); }

    auto beside() const -> float2 { return metal::fract(at) - 0.5F; }

    auto seen(const Dual<2> field) const -> Dual<2> { return field.pulled_back(steps); }
};

struct Supplied {
    metal::array<Dual<2>, 4> lanes;
    Dual<2> share MEANING("Share of the place it says something of") = 1.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TEXELS]

static inline auto material_supply_count() -> uint { return is_function_constant_defined(material_supplies_stated) ? material_supplies_stated : 0U; }

static inline auto size_of(const constant material_region& region) -> float2 { return float2(extent_of(region)) * float2(region.domain.texel_size); }

static inline auto window_origin(const constant material_region& region) -> int2 { return int2(uint2(region.mapped.x, region.mapped.y)) - int2(uint2(region.first.x, region.first.y)); }

static inline auto coverage_at(metal::texture2d<float, metal::access::read> positions, metal::texture2d<uint, metal::access::read> slots, const constant material_region& region, const uint2 pixel)
    -> float {
    return read_or(slots, pixel, uint4(region.slot)).x == region.slot ? read_or(positions, pixel, float4(1.0F)).a : 0.0F;
}

static inline auto continued_pixel(const constant material_region& region, const uint2 pixel) -> uint2 { return pixel + extent_of(region) * uint2(region.continued.x, region.continued.y); }

// --- [LOCATIONS]

static inline auto within(const Surface_location& at, const constant material_region& region) -> Surface_location {
    return rotated(float4(region.turn) * float4(-1.0F, -1.0F, -1.0F, 1.0F), at.shifted(-float3(region.origin)));
}

static inline auto raster_place(const uint2 pixel, const Surface_location site, const constant material_region& region) -> Raster_place {
    return region.moved != 0U ? Raster_place::of(within(site, region), region) : Raster_place{graphics::shading::sample_position(pixel)};
}

static inline auto placed(const Surface_location& at, const constant material_region& region) -> Surface_location { return rotated(float4(region.turn), at).shifted(float3(region.origin)); }

static inline auto planar(const float3 point, const float2 step) -> Surface_location { return {point, float3(step.x, 0.0F, 0.0F), float3(0.0F, step.y, 0.0F)}; }

static inline auto period_of(const constant material_region& region) -> Pattern_period {
    return {metal::select(float2(0.0F), size_of(region), wraps(region.domain, shading_texture_wrap_periodic)), region.stretch};
}

static inline auto tiled(const Surface_location at, const constant material_region& region) -> Surface_location {
    const float2 length = period_of(region).length;
    const auto side = [&](const float3 way) { return rotated(region.turn, way); };
    return with<&Surface_location::sides>(at, metal::array<metal::packed_float3, 2>{{side(float3(length.x, 0.0F, 0.0F)), side(float3(0.0F, length.y, 0.0F))}});
}

static inline auto spread(const Surface_location at, const constant material_region& region) -> Surface_location {
    const float scale = metal::max(safe_div(0.5F * region.spanned, at.footprint()), 1.0F);
    return scale > 1.0F ? at.widened(scale) : at;
}

// --- [MAPS]

MEANING("Mean of a map over a square of places in one texel, each named by its distance from the middle in shares of the steps") template <typename Read>
[[gnu::always_inline]] static inline auto mean_over(const uint side, const Read read) -> metal::array<Dual<2>, 4> {
    const float share = 1.0F / float(side * side);
    return fold(
        Steps<material_spanned_side * material_spanned_side>(side * side), metal::array<Dual<2>, 4>{}, [&](const uint index, const metal::array<Dual<2>, 4> held) __attribute__((always_inline)) {
            const auto own = read((float2(uint2(index % side, index / side)) + 0.5F) / float(side) - 0.5F);
            return collected<4>([&](const uint lane) { return held[lane] + own[lane] * share; });
        });
}

template <typename Texture>
[[gnu::always_inline]] static inline auto spanning_duals(const Texture map, const Raster_place seat, const constant material_region& region) -> metal::array<Dual<2>, 4> {
    return by_reference([&]() __attribute__((always_inline)) -> metal::array<Dual<2>, 4> {
        const float2 scale = float2(texture_extent(map)) / float2(extent_of(region));
        const metal::float2x2 steps(seat.steps[0] * scale, seat.steps[1] * scale);
        const uint side = uint(metal::clamp(metal::ceil(0.5F * metal::max(metal::length(steps[0]), metal::length(steps[1]))), 1.0F, float(material_spanned_side)));
        const auto lanes = mean_over(side, [&](const float2 apart) __attribute__((always_inline)) { return image_duals(map, region.domain, seat.at * scale + steps * apart); });
        return collected<4>([&](const uint lane) { return lanes[lane].pulled_back(steps); });
    });
}

[[gnu::always_inline]] static inline auto values_of(const metal::array<Dual<2>, 4> lanes) -> float4 { return float4(lanes[0].value, lanes[1].value, lanes[2].value, lanes[3].value); }

// --- [SUPPLIES]

[[gnu::always_inline]] static inline auto held_lanes(const float4 lanes) -> metal::array<Dual<2>, 4> {
    return collected<4>([&](const uint lane) { return Dual<2>(lanes[lane]); });
}

MEANING("What a property measured on relief is where there is none") static inline auto flat_relief(const uint property) -> float4 {
    return property == uint(material_property_sky) ? float4(0.0F, 0.0F, 1.0F, 1.0F) : float4(0.0F);
}

struct Supplies {
    constant material_supply_row* rows;
    Raster_place seat;
    constant material_region& region;

    MEANING("Nothing where it holds no number") [[gnu::always_inline]] auto lanes(const uint index) const -> Supplied {
        constant material_supply_row& row = rows[index];
        const auto held = spanning_duals(row.map, seat, region);
        const auto lane = [&](const uint at) { return held[row.channels >> (4U * at) & 3U] * row.scale[at] + row.bias[at]; };
        const auto stated = collected<4>(lane);
        return present(values_of(stated)) ? Supplied{stated, saturate(lane(4U))} : Supplied{{}, 0.0F};
    }

    auto name(const uint index) const -> uint {
        constant material_supply_row& row = rows[index];
        const uint2 extent = texture_extent(row.names);
        return row.names.read(Raster_place{seat.at * float2(extent) / float2(extent_of(region))}.texel(region.domain, extent))[row.channels & 3U];
    }

    MEANING("What a property is where the object alone has one value and the relief on it another") [[gnu::always_inline]] static auto joined(
        const uint property, const metal::array<Dual<2>, 4> relief, const metal::array<Dual<2>, 4> object) -> metal::array<Dual<2>, 4> {
        return by_reference([&]() __attribute__((always_inline)) -> metal::array<Dual<2>, 4> {
            const auto bent = [&]() __attribute__((always_inline)) {
                const Dual<2> own = relief[0] - relief[1];
                const Dual<2> other = object[0] - object[1];
                const Dual<2> narrowing = safe_div(own * other, own + other + sqrt(squared(own) + squared(other)));
                return metal::array<Dual<2>, 4>{{relief[0] + object[0] - narrowing, relief[1] + object[1] + narrowing, relief[2], relief[3]}};
            };
            return property == uint(material_property_sky)          ? collected<4>([&](const uint lane) { return relief[lane] + object[lane] - float(lane == 2U); })
                   : property == uint(material_property_visibility) ? collected<4>([&](const uint lane) { return relief[lane] * object[lane]; })
                   : property == uint(material_property_convexity)  ? bent()
                                                                    : object;
        });
    }

    MEANING("A property within a radius, over what the relief alone has: between the supplies next below and above that size, the later over the earlier of one size, each where it covers")
    [[gnu::always_inline]] auto
    within(const uint property, const float radius, const metal::array<Dual<2>, 4> relief) const -> metal::array<Dual<2>, 4> {
        return by_reference([&]() __attribute__((always_inline)) -> metal::array<Dual<2>, 4> {
            const uint first = partition_point(0U, material_supply_count(), [&](const uint index) { return rows[index].property < property; });
            const uint last = partition_point(first, material_supply_count(), [&](const uint index) { return rows[index].property <= property; });
            const Steps<material_supplies_most> count(last - first);
            const float2 sizes = fold(count, float2(-1.0F), [&](const uint index, const float2 held) {
                const float own = rows[first + index].radius;
                return metal::select(held, float2(own), bool2(held.x < 0.0F || own <= radius, held.y < radius));
            });
            const auto at = [&](const float size) __attribute__((always_inline)) {
                return fold(count, relief, [&](const uint index, const metal::array<Dual<2>, 4> held) __attribute__((always_inline)) {
                    const auto laid = [&]() __attribute__((always_inline)) {
                        const Supplied own = lanes(first + index);
                        const auto met = rows[first + index].finished != 0U ? own.lanes : joined(property, relief, own.lanes);
                        return collected<4>([&](const uint lane) { return mix(held[lane], met[lane], own.share); });
                    };
                    return rows[first + index].radius == size ? laid() : held;
                });
            };
            const float share = sizes.x > 0.0F && sizes.y > sizes.x ? metal::log2(radius / sizes.x) / metal::log2(sizes.y / sizes.x) : float(sizes.y > sizes.x);
            const auto narrow = at(sizes.x);
            const auto between = [&]() __attribute__((always_inline)) {
                const auto wide = at(sizes.y);
                return collected<4>([&](const uint lane) { return mix(narrow[lane], wide[lane], share); });
            };
            return share > 0.0F ? between() : narrow;
        });
    }

    [[gnu::always_inline]] auto opened(const metal::array<Dual<2>, 4> relief, const float radius = INFINITY) const -> metal::array<Dual<2>, 4> {
        const auto way = within(material_property_sky, radius, relief);
        const auto open = within(material_property_visibility, radius, {{relief[3]}});
        const float scale = safe_div(1.0F, metal::length(values_of(way).xyz));
        return {{way[0] * scale, way[1] * scale, way[2] * scale, open[0]}};
    }

    MEANING("A property measured on relief, the sky with the share open in its fourth lane") [[gnu::always_inline]] auto measured(
        const uint property, const float radius, const metal::array<Dual<2>, 4> relief) const -> metal::array<Dual<2>, 4> {
        return property == uint(material_property_sky) ? opened(relief, radius) : within(property, radius, relief);
    }

    auto convexity(const float2 relief, const float radius) const -> float2 { return values_of(within(material_property_convexity, radius, held_lanes(float4(relief, 0.0F, 0.0F)))).xy; }
};

// --- [PIECES]

MEANING("Entry of a table of pieces that is asked at each turn, past the first, which holds the whole surface") static inline auto piece_entry(const uint key, const uint probe, const uint entries)
    -> uint {
    const uint first = shading_mixed_word(key);
    return 1U + (first % (entries - 1U) + probe * (1U + shading_mixed_word(~first) % (entries - 2U))) % (entries - 1U);
}

MEANING("Means of a measured property over each piece of a surface, a square of entries with the pieces at the left and their means at the right") struct Piece_means {
    shading_texture_table table;

    MEANING("Nothing for a piece past the room of the table, which a texel then reads for itself") [[gnu::always_inline]] auto of(const uint key) const -> Supplied {
        return by_reference([&]() __attribute__((always_inline)) -> Supplied {
            const uint side = table.get_height();
            const auto texel = [&](const uint entry) { return uint2(entry % side, entry / side); };
            const auto holder = [&](const uint entry) {
                const float4 stored = table.read(texel(entry));
                return uint(stored.x) | (uint(stored.y) << 16U);
            };
            const auto probed = [&] {
                return fold(
                    Steps<material_piece_probes>(),
                    uint2(0U, ~key),
                    [&](const uint probe, const uint2) {
                        const uint entry = piece_entry(key, probe, side * side);
                        return uint2(entry, holder(entry));
                    },
                    [&](const uint2 held) { return held.y != key && held.y != 0U; });
            };
            const uint2 found = key != 0U ? probed() : uint2(0U);
            return {held_lanes(table.read(texel(found.x) + uint2(side, 0U))), Dual<2>(float(found.y == key))};
        });
    }
};

#endif
