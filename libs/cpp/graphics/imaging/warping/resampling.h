#pragma once

#include "graphics/shading/motion.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "maps.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/random/sequences.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { warp_most_moments = 256, warp_most_taps = 1024, warp_most_frames = 1024, warp_most_tile = 64 };

enum { warp_constant_content, warp_constant_placed, warp_constant_delayed };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Warp_content : uint32_t {
    warp_content_averaged MEANING("Premultiplied color, mattes and heights"),
    warp_content_exact MEANING("Depth and identities, taken from the nearest texel"),
    warp_content_normal MEANING("Unit vectors right, up and toward the viewer"),
    warp_content_motion MEANING("Ways the picture moves. The result holds them in its own pixels, right and down")
} Warp_content;

typedef enum __attribute__((enum_extensibility(closed))) Warp_sides : uint32_t { warp_sides_both, warp_sides_front, warp_sides_back } Warp_sides;

typedef struct Warp_sampling {
    metal_varying_parameters share MEANING("Strength of the whole chain, 1 for the whole move and below 0 the other way");
    metal_table_texture softened MEANING("Picture seen where the chain bends the source, as through frosted glass, over the source where it covers nothing. Null for the source alone");
    metal_sampling_code sampling;
    int32_t reach MEANING("Lobes of the Lanczos filter");
    metal_wrap_mode_code across;
    metal_wrap_mode_code down;
    float feather PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the width over which the two sides of a repeating picture meet");
    float dispersion PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of the move by which the ends of the spectrum part from its middle, as in glass") USUAL(-0.1F, 0.1F);
    packed_float2 axis MEANING("Axis of the lens, as shares of the width and height");
    float fringe PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of the distance from the axis by which the ends of the spectrum part, half a short side out") USUAL(-0.02F, 0.02F);
    float fringe_power PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Power of that distance by which the fringe grows");
    packed_float2 motion_across MEANING("Pixels of the source, right and down, that a unit of the first lane of a motion picture stands for");
    packed_float2 motion_down MEANING("Pixels of the source, right and down, that a unit of the second lane stands for");
    Warp_sides sides MEANING("Sides of a folded picture that show");
    uint32_t taps PARAMETER(parameter_unit_one, 1, warp_most_taps, "Most places read for a pixel at one moment") USUAL(16, 256);
    uint32_t moments PARAMETER(parameter_unit_one, 1, warp_most_moments, "Chains that follow, one for each moment of the exposure");
    uint32_t frames PARAMETER(parameter_unit_one, 0, warp_most_frames, "Pictures bound, the newest first");
    float interval PARAMETER(parameter_unit_second, 0.0F, 1000.0F, "Time from one of them to the next");
    float absent MEANING("Number written where exact content has no source");
#ifdef __METAL_VERSION__
    auto filter() const -> Texture_filter;
#endif
} Warp_sampling;

typedef struct Warp_moment {
    float weight MEANING("Share of the light, against the sum of all moments");
    uint32_t reserved[3];
} Warp_moment;

typedef struct Warp_frame {
    metal_table_texture picture;
#ifdef __METAL_VERSION__
    metal::texture2d<float> motion MEANING("Way the picture moves, null where it is not known");
#else
    metal_table_texture motion MEANING("Way the picture moves, null where it is not known");
#endif
    motion_field field;
} Warp_frame;

typedef struct Warp_placement {
    uint32_t width MEANING("Pixels of the source");
    uint32_t height;
    uint32_t exchanged MEANING("1 writes places as shares of the source with the height upward, as ST maps are exchanged. 0 writes pixels for a later warp");
    uint32_t reserved;
} Warp_placement;

typedef struct Warp_regions {
    uint32_t tile PARAMETER(parameter_unit_pixel, 1, warp_most_tile, "Side of the tiles of the result");
    float reach PARAMETER(parameter_unit_pixel, 0.0F, 16.0F, "Texels the filter reads on each side");
} Warp_regions;

static_assert(sizeof(Warp_sampling) == 104U && alignof(Warp_sampling) == 8U && __builtin_offsetof(Warp_sampling, softened) == 16U);
static_assert(sizeof(Warp_moment) == 16U && sizeof(Warp_frame) == 48U && sizeof(Warp_placement) == 16U && sizeof(Warp_regions) == 8U);

#ifdef __METAL_VERSION__

struct Warp_place {
    float2 at;
    float coverage;
    float delay;
    metal::float2x2 stretch;
    metal::float2x2 bend;

    auto operator()(const float2 within) const -> float2 { return at + stretch * within + bend * (within * within); }

    auto folded() const -> bool { return metal::determinant(stretch) < 0.0F; }

    auto shows(const Warp_sides sides) const -> bool { return coverage > 0.0F && (sides == warp_sides_both || folded() == (sides == warp_sides_back)); }

    auto turn() const -> metal::float2x2 {
        const float side = folded() ? -1.0F : 1.0F;
        const float2 first = safe_normalize(stretch[0] + side * float2(stretch[1].y, -stretch[1].x));
        const float2 heading = metal::all(first == 0.0F) ? float2(1.0F, 0.0F) : first;
        return metal::float2x2(heading, side * float2(-heading.y, heading.x));
    }

    auto stored() const -> uint4 {
        const auto packed = [](const float2 way) { return as_type<uint>(half2(metal::clamp(way, -float(HALF_MAX), float(HALF_MAX)))); };
        return uint4(packed(stretch[0]), packed(stretch[1]), packed(bend[0]), packed(bend[1]));
    }

    static auto read(const float4 place, const uint4 ways) -> Warp_place {
        const auto unpacked = [](const uint way) { return float2(as_type<half2>(way)); };
        return {place.xy, place.z, place.w, metal::float2x2(unpacked(ways.x), unpacked(ways.y)), metal::float2x2(unpacked(ways.z), unpacked(ways.w))};
    }
};

struct Warp_exposure {
    float4 light;
    float covered;
};

inline auto Warp_sampling::filter() const -> Texture_filter { return {sampling, reach, across, down, true}; }

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MOMENTS]

template <typename Planes>
[[gnu::always_inline]] static inline auto warp_chain_of(const device uchar* const moment, const float2 extent, const float2 period, const Planes planes) -> Warp_chain<Planes> {
    return {payload_after<Warp_moment>(moment), next_record(moment), extent, period, planes};
}

static inline auto warp_moment_at(const device uchar* const first, const uint index) -> const device uchar* {
    return fold(Steps<uint(warp_most_moments)>(index), first, [](const uint, const device uchar* const held) { return next_record(held); });
}

// --- [FOOTPRINT]

template <typename Chain, typename Strength>
[[gnu::always_inline]] static inline auto warp_traced(const Chain chain, const float2 start, const Strength strength) -> Warp_point {
    const float share = strength(start);
    const auto moved = [&]() __attribute__((always_inline)) { return shared_move(start, chain(start), share, chain.period); };
    return share != 0.0F ? moved() : Warp_point{start, 1.0F, 0.0F};
}

template <typename Trace>
[[gnu::always_inline]] static inline auto warp_place(const Trace trace, const float2 start, const float2 pixel, const float2 period) -> Warp_place {
    constexpr uint sites = 5U;
    const auto points = fold(Steps<sites>(), metal::array<Warp_point, sites>{}, [&](const uint index, metal::array<Warp_point, sites> held) __attribute__((always_inline)) {
        const float side = index == 0U ? 0.0F : (index & 1U) != 0U ? -0.5F : 0.5F;
        held[index] = trace(start + side * pixel * metal::select(float2(0.0F, 1.0F), float2(1.0F, 0.0F), bool2(index <= 2U)));
        return held;
    });
    const auto either = [](const Warp_point first, const Warp_point second) { return first.coverage > 0.0F ? first : second; };
    const Warp_point center = either(points[0], either(either(points[1], points[2]), either(points[3], points[4])));
    const auto ways = [&](const Warp_point before, const Warp_point after) {
        const float2 left = nearest_way(center.at - before.at, period);
        const float2 right = nearest_way(after.at - center.at, period);
        return metal::float2x2(before.coverage > 0.0F ? left : right, after.coverage > 0.0F ? right : left);
    };
    const auto across = ways(points[1], points[2]);
    const auto down = ways(points[3], points[4]);
    const float covered = (2.0F * points[0].coverage + points[1].coverage + points[2].coverage + points[3].coverage + points[4].coverage) / 6.0F;
    return {center.at, covered, center.delay, metal::float2x2(across[0] + across[1], down[0] + down[1]), metal::float2x2(2.0F * (across[1] - across[0]), 2.0F * (down[1] - down[0]))};
}

static inline auto warp_cells(const Warp_place place, const uint most) -> uint2 {
    const auto length = [&](const int axis) { return metal::max(metal::length(place.stretch[axis] - place.bend[axis]), metal::length(place.stretch[axis] + place.bend[axis])); };
    const float2 wanted = metal::clamp(metal::ceil(float2(length(0), length(1)) - 1e-3F), 1.0F, float(most));
    const float surplus = metal::max(wanted.x * wanted.y / float(most), 1.0F);
    const float2 sized = metal::max(metal::floor(wanted * metal::rsqrt(surplus)), 1.0F);
    return uint2(metal::min(sized, metal::max(metal::floor(float(most) / sized.yx), 1.0F)));
}

static inline auto warp_fringe(const Warp_sampling sampling, const float2 at, const float2 still, const float2 extent) -> float2 {
    const float2 offset = at - float2(sampling.axis) * extent;
    const float distance = 2.0F * metal::length(offset) / metal::min(extent.x, extent.y);
    return sampling.dispersion * (still - at) + (sampling.fringe != 0.0F ? sampling.fringe * metal::powr(distance, sampling.fringe_power) : 0.0F) * offset;
}

// --- [READS]

template <typename Read>
[[gnu::always_inline]] static inline auto joined_seam(const float2 at, const float width, const float feather, const Read read) -> float4 {
    const float band = metal::saturate(feather);
    const float span = width / (1.0F + band);
    const float turn = coordinate_remainder(at.x, width);
    const float across = turn < 0.0F ? turn + width : turn;
    const bool left = across < 0.5F * width;
    const float x = metal::fma(across - 0.5F * width, span / width, 0.5F * width);
    const float4 color = read(float2(x, at.y));
    const float offset = left ? across : width - across;
    const float overlap = 0.5F * width * band;
    const auto joined = [&] { return metal::mix(read(float2(x + (left ? span : -span), at.y)), color, metal::smoothstep(-overlap, overlap, offset)); };
    return offset < overlap ? joined() : color;
}

template <typename Read>
[[gnu::always_inline]] static inline auto warp_averaged(const Warp_place place, const uint2 cells, const uint part, const uint parts, const float2 fringe, const Read read) -> float4 {
    constexpr uint most_wavelengths = metal_spectral_most_wavelengths;
    const uint whole = cells.x * cells.y;
    const uint count = (whole + parts - 1U) / parts;
    const auto tap = [&](const uint index, const float2 shift) __attribute__((always_inline)) {
        const uint cell = parts == 1U ? index % whole : uint(golden_sequence(index * parts + part) * float(whole)) % whole;
        return read(place((float2(cell % cells.x, cell / cells.x) + 0.5F) / float2(cells) - 0.5F) + shift, place.delay);
    };
    const auto spectral = [&] {
        const uint waves = metal::min(metal::max(uint(metal::ceil(2.0F * metal::length(fringe))), count), most_wavelengths);
        const float middle = 0.5F * (visible_light.shortest + visible_light.longest);
        const float half_range = visible_light.longest - middle;
        return dispersed<most_wavelengths>(waves, [&](const float length) {
            const float along = (length - middle) / half_range;
            return tap(uint((0.5F + 0.5F * along) * float(waves)), along * fringe);
        });
    };
    const auto plain = [&] {
        return fold(Steps<uint(warp_most_taps)>(count), float4(0.0F), [&](const uint index, const float4 held) __attribute__((always_inline)) { return held + tap(index, float2(0.0F)); })
               / float(count);
    };
    return metal::length_squared(fringe) > 0.0625F ? spectral() : plain();
}

template <typename Planes, typename Strength, typename Read>
[[gnu::always_inline]] static inline auto warp_exposed(const Warp_sampling sampling,
    const device uchar* const first,
    const float2 start,
    const float2 extent,
    const float2 period,
    const float pixel,
    const Warp_place middle,
    const Planes planes,
    const Strength strength,
    const Read read) -> Warp_exposure {
    struct Exposed {
        float4 light;
        float covered;
        float weight;
        const device uchar* moment;
    };

    const bool placed = first == nullptr;
    const uint moments = placed ? 1U : metal::max(sampling.moments, 1U);
    const float scale = 1.0F / pixel;
    const metal::float2x2 stretch = middle.stretch * scale;
    const metal::float2x2 bend = middle.bend * scale;
    const auto sized = [&](const float2 at, const float coverage, const float delay) { return Warp_place{at * scale, coverage, delay, stretch, bend}; };
    const Warp_place center = sized(middle.at, middle.coverage, middle.delay);
    const uint2 cells = sampling.sampling == metal_sampling_code_nearest ? uint2(1U) : warp_cells(center, metal::clamp(sampling.taps, 1U, uint(warp_most_taps)));
    const auto tap = [&](const float2 at, const float delay) __attribute__((always_inline)) { return read(at * pixel, delay); };
    const auto gathered = [&](const uint part, const Exposed held) __attribute__((always_inline)) {
        const float weight = placed ? 1.0F : reinterpret_cast<const device Warp_moment*>(held.moment + sizeof(metal_step_header))->weight;
        const auto shifted = [&]() __attribute__((always_inline)) {
            const Warp_point point = warp_traced(warp_chain_of(held.moment, extent, period, planes), start, strength);
            return sized(point.at, point.coverage, point.delay);
        };
        const Warp_place seen = part == moments / 2U ? center : shifted();
        const auto averaged = [&]() __attribute__((always_inline)) { return warp_averaged(seen, cells, part, moments, scale * warp_fringe(sampling, seen.at * pixel, start, extent), tap); };
        const bool shown = seen.shows(sampling.sides);
        return Exposed{
            shown ? held.light + weight * seen.coverage * averaged() : held.light,
            held.covered + (shown ? weight * seen.coverage : 0.0F),
            held.weight + weight,
            placed ? held.moment : next_record(held.moment)
        };
    };
    const Exposed all = fold(Steps<uint(warp_most_moments)>(moments), Exposed{float4(0.0F), 0.0F, 0.0F, first}, gathered);
    return {safe_div(all.light, float4(all.weight)), safe_div(all.covered, all.weight)};
}

#endif
