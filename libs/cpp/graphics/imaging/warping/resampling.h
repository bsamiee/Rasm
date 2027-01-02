#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/camera/exposure.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"

#include "maps.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"

#include "strokes.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_warp_most_moments = 32, imaging_warp_most_taps = 1024, imaging_warp_most_frames = 1024, imaging_warp_most_planes = 8, imaging_warp_most_cuts = 64 };

enum {
    imaging_warp_constant_contents MEANING("imaging_warp_content of each plane, four bits apiece, the first plane lowest"),
    imaging_warp_constant_kinds MEANING("A bit for each imaging_warp_map_kind in the chain, so a pipeline holds the maps it runs"),
    imaging_warp_constant_followed MEANING("True where numbers of a map follow fields"),
    imaging_warp_constant_filter MEANING("The filter used to reconstruct every source plane"),
    imaging_warp_constant_sequence MEANING("True where a delay may lead to another frame"),
    imaging_warp_constant_softened MEANING("True where a softened picture accompanies the first plane"),
    imaging_warp_constant_exposure MEANING("True where an exposure follows more than one moment"),
    imaging_warp_constant_basis MEANING("One plus the noise basis shared by every turbulence map, zero where they vary")
};

CONSTANT packed_float4x4 imaging_warp_gain_exchanged = {.rows = {{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, -1.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {0.0F, 1.0F, 0.0F, 1.0F}}};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PLANES]

typedef enum __attribute__((enum_extensibility(closed))) imaging_warp_content : uint32_t {
    imaging_warp_content_none,
    imaging_warp_content_color MEANING("Premultiplied light, which a fringe parts into its spectrum"),
    imaging_warp_content_averaged MEANING("Mattes, heights and other numbers that mix"),
    imaging_warp_content_exact MEANING("Identities and other numbers that never mix, taken from the nearest texel"),
    imaging_warp_content_depth MEANING("Meters to the surface as its lens states them, nearest, and carried over to the lens the result is seen through"),
    imaging_warp_content_inverse_depth MEANING("One over those meters, in any scale"),
    imaging_warp_content_normal MEANING("Unit vectors right, up and toward the viewer, in the axes of the camera"),
    imaging_warp_content_motion
    MEANING("Ways the picture moves, as the field of its frame states them. The result holds them in its own pixels, right and down, over the same span, with the motion of the maps")
} imaging_warp_content;

typedef enum __attribute__((enum_extensibility(closed))) imaging_warp_sides : uint32_t { imaging_warp_sides_both, imaging_warp_sides_front, imaging_warp_sides_back } imaging_warp_sides;

typedef struct imaging_warp_frame {
#ifdef __METAL_VERSION__
    metal::texture2d<float> picture;
    metal::texture2d<float> motion MEANING("Way the picture moves, null where it is not known");
#else
    shading_texture_table picture;
    shading_texture_table motion MEANING("Way the picture moves, null where it is not known");
#endif
    shading_motion_field field MEANING("What the vectors of the motion mean, and those of the picture where it holds motion itself");
    float absent MEANING("Number written where exact content or depth has no source");
    uint32_t reserved;
} imaging_warp_frame;

// --- [SAMPLING]

typedef struct imaging_warp_sampling {
    shading_texture_table softened MEANING("Picture seen where the chain bends the first plane, as through frosted glass, over that plane where it covers nothing. Null for the plane alone");
    shading_texture_filter sampling;
    int32_t reach MEANING("Lobes of the Lanczos filter");
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "B of a cubic after Mitchell and Netravali, as an imaging_resampling states it. Numbers that mix always take that of Catmull and Rom");
    float overshoot PARAMETER(parameter_unit_one, 0.0F, 1.0F, "C of a cubic, by which it runs past an edge and looks sharper") USUAL(0.5F, 0.75F);
    shading_texture_wrap across;
    shading_texture_wrap down;
    float share MEANING("Strength of the whole chain, 1 for the whole move and below 0 the other way");
    uint32_t fields MEANING("Bytes from this record to the chain of the fields its numbers follow, as a map holds its own. 0 where each stands as stated");
    float feather PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the width over which the two sides of a repeating picture meet");
    float dispersion PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of the move by which the ends of the spectrum part from its middle, as in glass") USUAL(-0.1F, 0.1F);
    packed_float2 axis MEANING("Axis of the lens, as shares of the width and height");
    float fringe PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of the distance from the axis by which the ends of the spectrum part, half a short side out, at the whole strength of the chain")
        USUAL(-0.02F, 0.02F);
    float fringe_power PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Power of that distance by which the fringe grows");
    imaging_warp_sides sides MEANING("Sides of a folded picture that show");
    uint32_t taps PARAMETER(parameter_unit_one, 1, imaging_warp_most_taps, "Most places read for a pixel, over its area, its exposure and its spectrum together") USUAL(16, 256);
    imaging_shutter shutter MEANING("Exposure of the result, around the time of the picture");
    uint32_t moments PARAMETER(parameter_unit_one, 1, imaging_warp_most_moments, "Chains that follow, each at its imaging_warp_moment. A pixel follows the path between them");
    uint32_t frames PARAMETER(parameter_unit_one, 1, imaging_warp_most_frames, "Pictures of each plane, the newest first");
    float interval PARAMETER(parameter_unit_second, 0.0F, 1000.0F, "Time from one of them to the next");
    float time PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time of the picture, which the fields read");
    shading_kernel_origin origin SUPPLIED("First pixel of the result in the whole one, for a part of it. Fields, fringes and the rows of the shutter lie over the whole");
    shading_kernel_origin whole SUPPLIED("Pixels of the whole result, 0 where the result is all of it");
    shading_sample_region region SUPPLIED(
        "Texels of the whole source, all 0 for every one. Pictures can hold the part imaging_warp_reach names, and the region then reaches past their texels. Places and regions need it stated");
#ifdef __METAL_VERSION__
    auto filter(bool colored = true) const -> Texture_filter;
    auto period(float2 extent) const -> float2;
    auto shows(metal::float2x2 stretch) const -> bool;
    auto knot(float light, float2 place) const -> float;
    auto parted(float2 at, float2 still, float2 extent) const -> float2;
#endif
} imaging_warp_sampling;

// --- [MEASURES]

typedef struct imaging_warp_placement {
    uint32_t moment MEANING("Chain whose places are written, counted from 0");
    uint32_t exchanged MEANING("1 writes heights upward, within the edges and with the sides that show, as other programs read an ST map. 0 writes them downward and past the edges, for a "
                               "imaging_warp_reading_places map of a later chain");
    float parting PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place in the spectrum, -1 at violet and 1 at red. Three maps carry a fringe to a program that reads one for each channel");
} imaging_warp_placement;

typedef struct imaging_warp_regions {
    uint32_t tile PARAMETER(parameter_unit_pixel, 1, 16384, "Side of the tiles of the result, the first at its first pixel");
    uint32_t cuts PARAMETER(
        parameter_unit_one, 1, imaging_warp_most_cuts, "Cells along the side of a tile, each traced at its middle and its four sides. As many as the tile has pixels leaves nothing out");
} imaging_warp_regions;

typedef struct imaging_warp_box {
    packed_float2 low;
    packed_float2 high;
} imaging_warp_box;

typedef struct imaging_warp_bounds {
    imaging_warp_box source MEANING("Pixels of the source that are read, the filter included. High below low where nothing is");
    packed_float2 farthest MEANING("Farthest from its own place a pixel reads, right and down in pixels of the source");
    packed_float2 delay MEANING("Least and greatest frames back");
} imaging_warp_bounds;

static_assert(sizeof(imaging_warp_frame) == 56U && alignof(imaging_warp_frame) == 8U && __builtin_offsetof(imaging_warp_frame, field) == 16U);
static_assert(sizeof(imaging_warp_sampling) == 144U && alignof(imaging_warp_sampling) == 8U && __builtin_offsetof(imaging_warp_sampling, shutter) == 72U
              && __builtin_offsetof(imaging_warp_sampling, origin) == 112U);
static_assert(sizeof(imaging_warp_placement) == 12U && sizeof(imaging_warp_regions) == 8U && sizeof(imaging_warp_bounds) == 32U);

#ifndef __METAL_VERSION__

// --- [PLAN]

typedef enum __attribute__((enum_extensibility(open))) imaging_warp_role : uint32_t {
    imaging_warp_role_plane MEANING("The first plane, moved. Those of the others take the roles after it, in their order") = 0U,
    imaging_warp_role_places MEANING("Where in the source each pixel comes from, right and down as shares of it, then frames back and coverage") = imaging_warp_most_planes,
    imaging_warp_role_regions MEANING("Pixels of the source each tile reads, the least right and down, then the greatest. Least above greatest where it reads none") = imaging_warp_most_planes + 1,
    imaging_warp_role_delays MEANING("Least and greatest frames back each tile reads") = imaging_warp_most_planes + 2
} imaging_warp_role;

typedef struct imaging_warp {
    imaging_warp_sampling sampling;
    const void* _Nonnull SIZED_BY(bytes) moments
        MEANING("Chain of each moment, then that of the fields the sampling follows. A parameter_step opens a chain and each of its maps, the latest effect first");
    size_t bytes MEANING("Length of the moments");
    const imaging_warp_frame* _Nullable COUNTED_BY(frame_count) frames
        MEANING("Pictures of the first plane, the newest first, then those of the next plane. They and the pictures of the maps stand as IDs, so the caller lists them in graphics_operation.reached");
    size_t frame_count;
    const imaging_warp_content* _Nullable COUNTED_BY(plane_count) contents MEANING("What each plane holds");
    size_t plane_count;
    imaging_warp_placement placement MEANING("For the role of the places");
    imaging_warp_regions regions MEANING("For the roles of the regions and their delays");
} imaging_warp;

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Seconds from the pictured moment at which a chain is stated. The chains stand evenly over the exposure of the whole frame, or over an interval where it takes no time") METAL_INLINE float
imaging_warp_moment(const imaging_warp_sampling sampling, const uint32_t index) {
    const packed_float2 whole = {0.0F, 1.0F};
    const packed_float2 span = imaging_shutter_span(sampling.shutter, whole);
    const float spread = span.y > span.x ? span.y - span.x : sampling.interval;
    const float share = sampling.moments > 1U ? STATIC_CAST(float, index) / STATIC_CAST(float, sampling.moments - 1U) - 0.5F : 0.0F;
    return 0.5F * (span.x + span.y) + share * spread;
}

MEANING("Pixels around a place that its filter reads") METAL_INLINE float imaging_warp_filter_reach(const imaging_warp_sampling sampling) {
    const int32_t most = shading_sampling_limit_reach;
    const int32_t lobes = sampling.reach < 1 ? 1 : sampling.reach < most ? sampling.reach : most;
    return sampling.sampling == shading_texture_filter_lanczos ? STATIC_CAST(float, lobes) : STATIC_CAST(float, sampling.sampling);
}

#ifndef __METAL_VERSION__

[[gnu::nothrow]]
MEANING("Passes that move every plane of a picture through a chain in one reading, and write its places and the regions it reads. The reach of the plan is what imaging_warp_reach answers")
size_t imaging_warp_plan(const imaging_warp* _Nonnull warp, SCHEDULING_OUTPUT);

[[gnu::nothrow]] MEANING("Bound of what a part of the result reads, from the bytes the kernel takes: the chains of every moment after their sampling. The part is stated in pixels of the source, onto "
                         "which the result is "
                         "scaled. A number that follows a field stands at the value that moves farthest") imaging_warp_bounds
imaging_warp_reach(const imaging_warp_sampling* _Nonnull sampling, const void* _Nonnull SIZED_BY(bytes) moments __attribute__((noescape)), size_t bytes, packed_float2 extent, imaging_warp_box part);

[[gnu::nothrow]] MEANING("Farthest strokes move a point of the picture, in short sides right and down, for the picture map that reads their plane") packed_float2 imaging_warp_strokes_farthest(
    const imaging_warp_brushing* _Nonnull brushing);

#ifdef __cplusplus
}
#endif

#else

// --- [TYPES] ---------------------------------------------------------------------------

struct Warp_exposure {
    float4 light;
    float covered;
};

struct Warp_path {
    metal::array<float4, imaging_warp_most_moments> knots;
    Warp_place middle;
    imaging_warp_sampling sampling;
    float2 place;
    float2 period;
    float2 fringe;
    float2 rate;
    uint2 cells;
    uint count;
    bool still;

    auto during(const float light) const -> Warp_point {
        const float along = sampling.knot(light, place);
        const uint before = metal::min(uint(along), metal::max(sampling.moments, 2U) - 2U);
        const float4 from = knots[before];
        const float4 to = sampling.moments > 1U ? knots[before + 1U] : from;
        const float2 weights = float2(1.0F - along + float(before), along - float(before)) * float2(from.w, to.w);
        const float share = safe_div(weights.y, weights.x + weights.y);
        return {from.xy + share * nearest_way(to.xy - from.xy, period), weights.x + weights.y, metal::mix(from.z, to.z, share)};
    }

    template <typename Read>
    [[gnu::always_inline]] auto gathered(const Read read, const bool colored = false) const -> Warp_exposure {
        constexpr uint most_wavelengths = shading_spectral_most_wavelengths;
        const uint whole = cells.x * cells.y;
        const bool spectral = colored && metal::length_squared(fringe) > 0.0F;
        const auto seen = [&](const uint index, const float2 shift, const auto take) __attribute__((always_inline)) {
            const float drawn = float(metal::reverse_bits(index)) * 0x1p-32F;
            const uint cell = still && !spectral && count == whole ? index : metal::min(uint(drawn * float(whole)), whole - 1U);
            const float2 within = (float2(cell % cells.x, cell / cells.x) + 0.5F) / float2(cells) - 0.5F;
            const Warp_point at = during(still ? 0.5F : spectral ? golden_sequence(index, 0.5F) : (float(index) + 0.5F) / float(count));
            const metal::float2x2 stretch = middle.stretched(within);
            return at.coverage > 0.0F && sampling.shows(stretch) ? take(with<&Warp_place::at>(middle, at.at + shift)(within), at, stretch) : Warp_exposure{float4(0.0F), 0.0F};
        };
        const auto lit = [&](const float2 at, const Warp_point point, const metal::float2x2 stretch) { return Warp_exposure{point.coverage * read(at, point.delay, stretch), point.coverage}; };
        const auto summed = [&](const auto take) __attribute__((always_inline)) {
            const Warp_exposure sum = fold(Steps<uint(imaging_warp_most_taps)>(count), Warp_exposure{float4(0.0F), 0.0F}, [&](const uint index, const Warp_exposure held) {
                const Warp_exposure next = seen(index, float2(0.0F), take);
                return Warp_exposure{held.light + next.light, held.covered + next.covered};
            });
            return Warp_exposure{sum.light / float(count), sum.covered / float(count)};
        };
        const auto spread = [&]() {
            const float shortest = 0.5F * (shading_spectrum_samples_visible.shortest + shading_spectrum_samples_visible.longest);
            const float half_range = shading_spectrum_samples_visible.longest - shortest;
            const uint waves = metal::min(count, most_wavelengths);
            const float4 light = dispersed<most_wavelengths>(waves, [&](const float length) {
                const float along = (length - shortest) / half_range;
                return seen(metal::min(uint((0.5F + 0.5F * along) * float(waves)), waves - 1U), along * fringe, lit).light;
            });
            return Warp_exposure{light, summed([](const float2, const Warp_point point, const metal::float2x2) { return Warp_exposure{float4(0.0F), point.coverage}; }).covered};
        };
        return spectral ? spread() : summed(lit);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SAMPLING]

inline auto imaging_warp_sampling::filter(const bool colored) const -> Texture_filter {
    return {sampling, reach, across, down, colored, colored ? float2(softness, overshoot) : float2(catmull_rom_bend)};
}

inline auto imaging_warp_sampling::period(const float2 extent) const -> float2 { return extent * float2(across == shading_texture_wrap_periodic, down == shading_texture_wrap_periodic); }

inline auto imaging_warp_sampling::shows(const metal::float2x2 stretch) const -> bool {
    return sides == imaging_warp_sides_both || (metal::determinant(stretch) < 0.0F) == (sides == imaging_warp_sides_back);
}

inline auto imaging_warp_sampling::knot(const float light, const float2 place) const -> float {
    const float first = imaging_warp_moment(*this, 0U);
    const float last = imaging_warp_moment(*this, metal::max(moments, 1U) - 1U);
    return metal::saturate(safe_div(imaging_shutter_moment(shutter, light, packed_float2(place)) - first, last - first, 0.5F)) * float(metal::max(moments, 1U) - 1U);
}

inline auto imaging_warp_sampling::parted(const float2 at, const float2 still, const float2 extent) const -> float2 {
    const float2 offset = at - float2(axis) * extent;
    const float distance = 2.0F * metal::length(offset) / metal::min(extent.x, extent.y);
    return dispersion * (still - at) + (fringe != 0.0F ? share * fringe * metal::powr(distance, fringe_power) : 0.0F) * offset;
}

// --- [EXPOSURES]

static inline auto warp_moment_at(const device uchar* const first, const uint index) -> const device uchar* {
    return fold(Steps<uint(imaging_warp_most_moments)>(index), first, [](const uint, const device uchar* const held) { return next_record(held); });
}

static inline auto warp_middle(const imaging_warp_sampling& sampling, const float2 place) -> uint { return uint(metal::rint(sampling.knot(0.5F, place))); }

template <typename Trace>
METAL_INLINE auto warp_path(
    const imaging_warp_sampling stated, const device uchar* const first, const float2 start, const float2 extent, const float2 pitch, const Warp_place middle, const Trace trace) -> Warp_path {
    struct Traced {
        metal::array<float4, imaging_warp_most_moments> knots;
        const device uchar* moment;
        float length;
    };

    const imaging_warp_sampling sampling = with<&imaging_warp_sampling::moments>(stated, metal::clamp(stated.moments, 1U, uint(imaging_warp_most_moments)));
    const float2 place = start / extent;
    const float2 period = sampling.period(extent);
    const uint last = sampling.moments - 1U;
    const uint own = warp_middle(sampling, place);
    const float2 exposure(sampling.knot(0.0F, place), sampling.knot(1.0F, place));
    const uint opened = uint(exposure.x);
    const uint closed = uint(metal::ceil(exposure.y));
    const uint from = metal::min3(opened, own, metal::max(last, 1U) - 1U);
    const uint to = metal::max3(closed, own, metal::min(from + 1U, last));
    const Traced traced = fold(Steps<uint(imaging_warp_most_moments)>(to - from + 1U), Traced{{}, warp_moment_at(first, from), 0.0F}, [&](const uint step, Traced held) __attribute__((always_inline)) {
        const uint index = from + step;
        const auto seen = [&]() {
            const Warp_point point = trace(held.moment, imaging_warp_moment(sampling, index));
            return float4(point.at, point.delay, point.coverage);
        };
        const float4 knot = index == own ? float4(middle.at, middle.delay, middle.coverage) : seen();
        held.length += index > opened && index <= closed ? metal::length(nearest_way(knot.xy - held.knots[index - 1U].xy, period) / pitch) : 0.0F;
        held.knots[index] = knot;
        held.moment = next_record(held.moment);
        return held;
    });
    const uint beside = own < to ? own : metal::max(own, 1U) - 1U;
    const float gap = imaging_warp_moment(sampling, metal::min(1U, last)) - imaging_warp_moment(sampling, 0U);
    const float4 before = traced.knots[beside];
    const float4 after = traced.knots[beside + 1U];
    const float2 rate = before.w > 0.0F && after.w > 0.0F ? safe_div(nearest_way(after.xy - before.xy, period), float2(gap)) : float2(0.0F);
    const float2 fringe = sampling.parted(middle.at, start, extent);
    const float width = metal::length(fringe / pitch);
    const bool nearest = sampling.sampling == shading_texture_filter_nearest;
    const auto side = [&](const int axis) { return metal::max(metal::length((middle.stretch[axis] - middle.bend[axis]) / pitch), metal::length((middle.stretch[axis] + middle.bend[axis]) / pitch)); };
    const float most = float(metal::clamp(sampling.taps, 1U, uint(imaging_warp_most_taps)));
    const float2 wanted = nearest ? float2(1.0F) : metal::clamp(metal::ceil(float2(side(0), side(1)) - 1e-3F), 1.0F, most);
    const float2 sized = metal::max(metal::floor(wanted * metal::rsqrt(metal::max(wanted.x * wanted.y / most, 1.0F))), 1.0F);
    const uint2 cells = uint2(metal::min(sized, metal::max(metal::floor(most / sized.yx), 1.0F)));
    const float reads = metal::max3(float(cells.x * cells.y), traced.length, 2.0F * width);
    return {traced.knots, middle, sampling, place, period, width > 0.25F ? fringe : float2(0.0F), rate, cells, uint(metal::clamp(metal::ceil(reads), 1.0F, most)), exposure.x == exposure.y};
}

// --- [READS]

template <typename Read>
METAL_INLINE auto joined_seam(const float2 at, const float width, const float feather, const Read read) -> float4 {
    const float band = metal::saturate(feather);
    const float span = width / (1.0F + band);
    const float turn = coordinate_remainder(at.x, width);
    const float across = turn < 0.0F ? turn + width : turn;
    const bool left = across < 0.5F * width;
    const float x = metal::fma(across - 0.5F * width, span / width, 0.5F * width);
    const float4 color = read(float2(x, at.y));
    const float offset = left ? across : width - across;
    const float overlap = 0.5F * width * band;
    const auto joined = [&]() __attribute__((always_inline)) { return metal::mix(read(float2(x + (left ? span : -span), at.y)), color, metal::smoothstep(-overlap, overlap, offset)); };
    return offset < overlap ? joined() : color;
}

#endif
