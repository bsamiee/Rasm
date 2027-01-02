#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/camera/exposure.h"
#include "graphics/imaging/camera/lens.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"

#include "downsampling.h"

#if defined(__cplusplus) || defined(__METAL_VERSION__)
#include "graphics/shading/textures.h"
#endif

#ifdef __METAL_VERSION__
#include "graphics/imaging/camera/defocus.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_blur_most_reads MEMBER(imaging_blur_frame, most_reads) = 1024 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CHOICES]

typedef enum __attribute__((enum_extensibility(closed))) imaging_blur_role : uint32_t {
    imaging_blur_role_scene MEANING("Picture to blur, linear and premultiplied"),
    imaging_blur_role_share MEANING("Share of the reach at each place, from 0 to 1 in red. All of it where absent. The light of the scene itself serves too"),
    imaging_blur_role_opening MEANING("Picture whose alpha draws the opening, with its mip levels"),
    imaging_blur_role_motion MEANING("Picture of motion a path follows"),
    imaging_blur_role_picture MEANING("The blurred picture, linear and premultiplied")
} imaging_blur_role;

typedef enum __attribute__((enum_extensibility(closed))) imaging_blur_edge : uint32_t {
    imaging_blur_edge_transparent MEANING("Nothing lies beyond the picture, so its border fades"),
    imaging_blur_edge_clamp MEANING("The border goes on beyond the picture"),
    imaging_blur_edge_normalize MEANING("What lies beyond the picture is left out of the mean"),
    imaging_blur_edge_layer MEANING("The layer keeps its own coverage, and its color spreads within it alone"),
    imaging_blur_edge_periodic MEANING("The picture repeats, as a tile does"),
    imaging_blur_edge_mirror MEANING("The picture turns back at its border")
} imaging_blur_edge;

typedef enum __attribute__((enum_extensibility(closed))) imaging_blur_opening : uint32_t {
    imaging_blur_opening_even MEANING("Falls off from the middle by softness"),
    imaging_blur_opening_lens MEANING("Light that meets the blades of a lens over a flat picture. A picture with depth takes the defocus of camera/defocus.h"),
    imaging_blur_opening_picture MEANING("Shape the alpha of a second picture draws")
} imaging_blur_opening;

// --- [BLURS]

typedef struct SUBJECT(form) imaging_blur {
    packed_float2 radius PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Reach in points along the axis and across it. Equal for an even blur, 0 on one of them for one direction alone")
        USUAL(0.0F, 64.0F) LANES("along", "across");
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the axis") USUAL(-3.1415927F, 3.1415927F);
    imaging_blur_opening opening;
    float softness PARAMETER(parameter_unit_one, 0.2F, 16.0F, "Standard deviation of an even falloff as a share of the reach. 0.42 falls off as a Gaussian does, 16 is a flat disc") USUAL(0.3F, 0.6F);
    imaging_lens_pupil pupil MEANING("Blades, colors and barrel of a lens opening");
    float highlights PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Stops of weight white light gains over black, which stands in for clipped highlights");
    float steadiness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its own light by which a place weighs less, which stops a single bright pixel from flickering and dims it");
    imaging_blur_edge edge;
} imaging_blur;

typedef struct SUBJECT(form) imaging_path_blur {
    packed_float2 travel MEANING("Points from the middle of the path to its end, the same at every place");
    packed_float2 center MEANING("Place the zoom and the spin leave still, as a share of the picture");
    float zoom MEANING("Points the path adds away from the center at the rim, toward it below 0");
    float spin MEANING("Points the path adds around the center at the rim");
    float order PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Power of the distance from the center by which zoom and spin grow, 1 for a turning or approaching picture");
    float roundness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shape of the rim through the corners, 1 a circle and 0 an ellipse with the sides of the picture");
    imaging_shutter shutter MEANING("Exposure along the path, and in seconds over a picture of motion, which the light follows around its curves. No seconds for the path alone");
    float reach MEANING("Farthest a picture of motion carries light over the whole exposure, in points, which cuts its spikes. INFINITY where it has none");
    float softness PARAMETER(parameter_unit_one, 0.2F, 16.0F, "Standard deviation of the light along the path as a share of its half, 16 for an even one");
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that parts into its wavelengths along the path");
    float steadiness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its own light by which a place weighs less, which stops a single bright pixel from flickering and dims it");
    imaging_blur_edge edge;

#ifdef __METAL_VERSION__
    auto middle(float2 place) const -> float;
    auto passing(float place, float finest) const -> float;
    auto travelled(float2 position, float4 bounds) const -> float2;
#endif
} imaging_path_blur;

static_assert(sizeof(imaging_blur) == 32U + sizeof(imaging_lens_pupil) && alignof(imaging_blur) == 4U);
static_assert(__builtin_offsetof(imaging_blur, pupil) == 20U && __builtin_offsetof(imaging_blur, highlights) == 20U + sizeof(imaging_lens_pupil));
static_assert(sizeof(imaging_path_blur) == 76U && alignof(imaging_path_blur) == 4U);
static_assert(__builtin_offsetof(imaging_path_blur, shutter) == 32U && __builtin_offsetof(imaging_path_blur, softness) == 60U && __builtin_offsetof(imaging_path_blur, edge) == 72U);

// --- [PICTURES]

typedef struct SUBJECT(form) imaging_blur_frame {
    float pixel MEANING("Points a pixel of the picture spans");
    uint32_t reads PARAMETER(parameter_unit_one, 1, imaging_blur_most_reads, "Most reads one pass takes for a pixel of the picture") USUAL(32, 256);
    shading_color_primaries primaries MEANING("Colors of the picture, by which light parts into its wavelengths");
    uint16_t exact PARAMETER(parameter_unit_one, 0, 1, "1 for a picture of measures, such as heights in meters, which keeps 32 bits between passes. 0 for light");
} imaging_blur_frame;

typedef struct imaging_blur_work {
    imaging_blur blur;
    imaging_blur_frame frame;
} imaging_blur_work;

typedef struct imaging_path_blur_work {
    imaging_path_blur blur;
    shading_motion_field motion MEANING("How the picture of motion states it, read where the exposure is above 0");
    imaging_blur_frame frame;
} imaging_path_blur_work;

typedef struct imaging_blur_walk {
    float gap MEANING("Exposures between two reads of the picture as it is, so that the fastest light moves a pixel");
    uint32_t tents MEANING("Gaps of one stage that the next one fills");
    uint32_t stages MEANING("Pictures whose gaps are filled, each over the one before");
    float reach MEANING("Exposures the pass covers, 1 for the whole path");
} imaging_blur_walk;

static_assert(sizeof(imaging_blur_frame) == 12U && sizeof(imaging_blur_walk) == 16U);
static_assert(sizeof(imaging_blur_work) == 44U + sizeof(imaging_lens_pupil) && sizeof(imaging_path_blur_work) == 120U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Lines that give an even blur one after the other, 0 for a shape no two lines make") static inline uint32_t imaging_blur_lines(const imaging_blur blur) {
    const uint32_t lines = __builtin_fabsf(blur.radius.x) > 0.0F && __builtin_fabsf(blur.radius.y) > 0.0F ? 2U : 1U;
    return blur.opening != imaging_blur_opening_even || (lines == 2U && blur.softness > 0.6F) ? 0U : lines;
}

MEANING("One of those lines, the longer first, so that a share that changes from place to place shows along the shorter alone") static inline imaging_path_blur imaging_blur_line(
    const imaging_blur blur, const uint32_t index) {
    const uint32_t upright = __builtin_fabsf(blur.radius.y) > __builtin_fabsf(blur.radius.x) ? 0U : 1U;
    const float cosine = __builtin_cosf(blur.angle);
    const float sine = __builtin_sinf(blur.angle);
    const packed_float2 horizontal = {blur.radius.x * cosine, blur.radius.x * sine};
    const packed_float2 vertical = {-blur.radius.y * sine, blur.radius.y * cosine};
    const imaging_path_blur line = {
        .travel = index == upright ? vertical : horizontal, .center = {0.5F, 0.5F}, .order = 1.0F, .roundness = 1.0F, .softness = blur.softness, .steadiness = blur.steadiness, .edge = blur.edge
    };
    return line;
}

static inline float imaging_blur_spread(const imaging_blur blur) {
    switch (blur.opening) {
    case imaging_blur_opening_even:
        return 1.0F;
    case imaging_blur_opening_lens:
        return imaging_lens_reach(blur.pupil);
    case imaging_blur_opening_picture:
        return __builtin_sqrtf(2.0F);
    }
}

static inline float imaging_path_blur_length(const imaging_path_blur blur, const float moved) {
    return 2.0F * (__builtin_sqrtf(blur.travel.x * blur.travel.x + blur.travel.y * blur.travel.y) + __builtin_fabsf(blur.zoom) + __builtin_fabsf(blur.spin)) + moved;
}

static inline float imaging_blur_octave(const float variance, const float reads, const float most) {
    const float narrowest = 1.21F + imaging_downsample_variance / 3.0F;
    const float shaped = 0.5F * __builtin_log2f((variance + imaging_downsample_variance / 3.0F) / narrowest);
    const float afforded = reads > 0.0F ? 0.5F * __builtin_log2f(reads / most) + 1.0F : 0.0F;
    const float octave = shaped > afforded ? shaped : afforded;
    return octave > 0.0F ? octave : 0.0F;
}

#ifndef __METAL_VERSION__

[[gnu::nothrow]]
MEANING("Passes that soften a picture around each place, evenly, along an axis or through an opening") size_t imaging_blur_plan(const imaging_blur_work* _Nonnull work, SCHEDULING_OUTPUT);

[[gnu::nothrow]] MEANING("Passes that smear a picture along a path, around a center or after a picture of motion") RECORD(imaging_blur_role) size_t
    imaging_path_blur_plan(const imaging_path_blur_work* _Nonnull work, SCHEDULING_OUTPUT);

#ifdef __cplusplus
}
#endif

#endif

#if defined(__cplusplus) || defined(__METAL_VERSION__)
namespace graphics::imaging {

static inline auto wrap_of(const imaging_blur_edge edge) -> shading_texture_wrap {
    switch (edge) {
    case imaging_blur_edge_transparent:
    case imaging_blur_edge_normalize:
    case imaging_blur_edge_layer:
        return shading_texture_wrap_transparent_black;
    case imaging_blur_edge_clamp:
        return shading_texture_wrap_clamp;
    case imaging_blur_edge_periodic:
        return shading_texture_wrap_periodic;
    case imaging_blur_edge_mirror:
        return shading_texture_wrap_mirror;
    }
}

static inline auto sample_wrap(const imaging_blur_edge edge) -> shading_texture_wrap {
    const auto wrap = wrap_of(edge);
    return wrap == shading_texture_wrap_transparent_black ? shading_texture_wrap_clamp : wrap;
}

}
#endif

#ifdef __METAL_VERSION__

namespace graphics::imaging {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint most_reads = imaging_blur_most_reads;
constexpr constant float normal_reach = 3.0F;
constexpr constant float narrowest_variance = 0.02F;
constexpr constant float faintest = 1e-4F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Site {
    float4 bounds;
    float2 position;
    float2 pitch;
    uint reads;
};

struct Corners {
    float4 share;
    float4 tint = float4(1.0F);
};

struct Overlapping_levels {
    metal::texture2d<float> picture;
    float2 extent;
    imaging_blur_edge edge = imaging_blur_edge_clamp;

    auto top() const -> float { return float(picture.get_num_mip_levels() - 1U); }

    auto size(const uint level) const -> float2 { return float2(texture_extent(picture, level)); }

    auto texel_size(const uint level) const -> float2 { return extent / size(level); }

    auto held(const uint level) const -> float2 {
        const float2 cell = texel_size(level);
        const float2 finest = texel_size(0U);
        return (cell * cell - finest * finest) * (imaging_downsample_variance / 3.0F);
    }

    auto operator()(const float2 at, const uint level) const -> float4;
};

template <typename Read>
struct One_level {
    Read read;
    float2 extent;
    float2 pixels;

    auto top() const -> float { return 0.0F; }

    auto size(const uint) const -> float2 { return pixels; }

    auto texel_size(const uint) const -> float2 { return extent / pixels; }

    auto held(const uint) const -> float2 { return float2(0.0F); }

    auto operator()(const float2 at, const uint) const -> float4 { return read(at); }
};

template <typename Read>
One_level(Read, float2, float2) -> One_level<Read>;

struct Streamline {
    static constexpr constant uint most_steps = 32U;

    metal::array<float2, 2U * most_steps + 1U> knots;
    float2 start;
    float2 travel;
    float spacing;
    bool straight;

    template <typename Flow>
    [[gnu::always_inline]] static auto of(const float2 start, const float2 span, const bool straight, const float pixels, const Flow flow) -> Streamline {
        constexpr float knot_pixels = 4.0F;
        const float farthest = metal::max(-span.x, span.y);
        const float steps = metal::clamp(metal::ceil(pixels / knot_pixels), 1.0F, float(most_steps));
        Streamline line{{}, start, flow(start), farthest / steps, straight};
        line.knots[most_steps] = start;
        const auto walked = [&](const float side, const float length) {
            each(Steps<most_steps>(straight ? 0.0F : metal::ceil(length / line.spacing)), [&](const uint index) {
                const uint heading = side < 0.0F ? ~0U : 1U;
                const uint from = most_steps + heading * index;
                const float2 held = line.knots[from];
                const float step = side * line.spacing;
                line.knots[from + heading] = held - step * midway(held, -step, flow);
            });
        };
        walked(1.0F, span.y);
        walked(-1.0F, -span.x);
        return line;
    }

    auto operator()(const float time) const -> float2 {
        const auto bent = [&] {
            const float place = metal::clamp(time / spacing, -float(most_steps), float(most_steps)) + float(most_steps);
            const uint before = metal::min(uint(place), 2U * most_steps - 1U);
            return metal::mix(knots[before], knots[before + 1U], place - float(before));
        };
        return straight ? start - time * travel : bent();
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EDGES]

static inline auto bounded(const imaging_blur_edge edge) -> bool { return wrap_of(edge) == shading_texture_wrap_transparent_black; }

static inline auto read_wrapped(const metal::texture2d<float> picture, const float2 share, const float level, const imaging_blur_edge edge) -> float4 {
    const shading_texture_wrap wrap = sample_wrap(edge);
    return trilinear(picture, share * float2(texture_extent(picture)), level, wrap, wrap);
}

inline auto Overlapping_levels::operator()(const float2 at, const uint level) const -> float4 { return read_wrapped(picture, at / extent, float(level), edge); }

template <typename Place>
[[gnu::always_inline]] static inline auto inside(const Place site, const float2 at) -> float {
    const float2 shown = metal::saturate(0.5F + metal::min(at - site.bounds.xy, site.bounds.xy + site.bounds.zw - at) / site.pitch);
    return shown.x * shown.y;
}

static inline auto kept(const float4 mean, const float coverage) -> float4 { return mean * safe_div(coverage, mean.a); }

// --- [WEIGHTS]

static inline auto entered(const float4 color, const float steadiness, const float highlights) -> float4 {
    const float4 raised = highlights > 0.0F ? highlights_raised(color, highlights) : color;
    return raised / metal::fma(steadiness, metal::max(luminance(raised.rgb), 0.0F), 1.0F);
}

static inline auto left(const float4 mean, const float steadiness, const float highlights) -> float4 {
    const float4 restored = mean / metal::max(metal::fma(-steadiness, metal::max(luminance(mean.rgb), 0.0F), 1.0F), FLT_EPSILON);
    return highlights > 0.0F ? highlights_lowered(restored, highlights) : restored;
}

// --- [TEXELS]

template <typename Levels, typename Cover>
[[gnu::always_inline]] static inline auto across_levels(const Levels levels, const float2 at, const float octave, const imaging_blur_edge edge, const Cover cover) -> float4 {
    const float depth = metal::min(octave, levels.top());
    const uint nearest = uint(depth);
    const float next = metal::smoothstep(0.75F, 1.0F, depth - float(nearest));
    const auto every_texel = [&](const uint level) __attribute__((always_inline)) {
        const float2 size = levels.size(level);
        const float2 cell = levels.texel_size(level);
        const float2 center = at / cell;
        return cover(level, [&](const float3 form, const auto weigh) __attribute__((always_inline)) {
            const float high = metal::sqrt(form.y) / cell.y;
            const float lean = form.z * cell.y / (form.y * cell.x);
            const float wide = metal::sqrt(metal::max(form.x - form.z * form.z / form.y, 0.0F)) / cell.x + 0.5F * metal::abs(lean);
            const float2 fours = metal::floor(float2(wide, high) + 0.5F) + 1.0F;
            const float top = metal::floor(center.y - high) + 1.0F;
            const float4 right = float4(-0.5F, 0.5F, -0.5F, 0.5F);
            const float4 down = right.xxyy;
            const metal::float2x4 sum = fold(Steps<most_reads>(fours.x * fours.y), metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 held) {
                const float row = top + 2.0F * float(index / uint(fours.x));
                const float column = metal::floor(center.x + lean * (row - center.y) - wide) + 1.0F + 2.0F * float(index % uint(fours.x));
                const float4 x = column + right;
                const float4 y = row + down;
                const Corners corners = weigh((x - center.x) * cell.x, (y - center.y) * cell.y, cell);
                const float4 shown = metal::select(float4(0.0F), corners.share, x > 0.0F && x < size.x && y > 0.0F && y < size.y);
                const float4 share = bounded(edge) ? shown : corners.share;
                const float total = metal::dot(share, float4(1.0F));
                const auto read = [&] {
                    const float2 place = float2(column, row) + float2(metal::dot(share, right), metal::dot(share, down)) / total;
                    return total * corners.tint * levels(place * cell, level);
                };
                return held + metal::float2x4(total > 0.0F ? read() : float4(0.0F), corners.tint * (edge == imaging_blur_edge_transparent ? metal::dot(corners.share, float4(1.0F)) : total));
            });
            return safe_div(float4(sum[0]), float4(sum[1]));
        });
    };
    const float4 nearer = every_texel(nearest);
    return next > 0.0F ? metal::mix(nearer, every_texel(nearest + 1U), next) : nearer;
}

template <typename Levels>
[[gnu::always_inline]] static inline auto softened(const Levels levels, const float2 at, const float3 spread, const uint reads, const imaging_blur_edge edge) -> float4 {
    const float2 texel = levels.texel_size(0U);
    const float square = metal::max(texel.x, texel.y) * metal::max(texel.x, texel.y);
    const float middle = 0.5F * (spread.x + spread.y);
    const float apart = metal::length(float2(0.5F * (spread.x - spread.y), spread.z));
    const float least = metal::max(middle - apart, 0.0F);
    const float needed = 1.5F * normal_reach * normal_reach * metal::sqrt((middle + apart) / square * metal::max(least / square, 0.36F));
    const float octave = imaging_blur_octave(least / square, needed, float(metal::max(reads, 1U)));
    return across_levels(levels, at, octave, edge, [&](const uint level, const auto summed) __attribute__((always_inline)) {
        const float2 cell = levels.texel_size(level);
        const float2 held = levels.held(level);
        const float narrowest = narrowest_variance * metal::max(cell.x, cell.y) * metal::max(cell.x, cell.y);
        const float widened = metal::max(narrowest - (least - metal::max(held.x, held.y)), 0.0F);
        const float3 rest(spread.xy - held + widened, spread.z);
        const float3 inverse = float3(rest.yx, -2.0F * rest.z) / (rest.x * rest.y - rest.z * rest.z);
        return summed(
            normal_reach * normal_reach * rest, [&](const float4 x, const float4 y, const float2) { return Corners{metal::exp(-0.5F * (inverse.x * x * x + inverse.y * y * y + inverse.z * x * y))}; });
    });
}

template <typename Picture>
[[gnu::always_inline]] static inline auto gathered(const Picture picture, const float2 at, const metal::float2x2 deviations, const uint reads, const float turn) -> float4 {
    const Steps<most_reads> steps(metal::max(reads, 1U));
    const float evened = metal::rsqrt(1.0F - 0.5F * M_LN2_F / float(steps.count));
    const metal::float2x2 turned = deviations * rotation(math_tau * turn);
    const auto spot = [&](const uint index) { return evened * fibonacci_point(index, steps.count).gaussian(); };
    return fold(steps, float4(0.0F), [&](const uint index, const float4 held) { return held + picture(at + turned * spot(index)); }) / float(steps.count);
}

static inline auto spread_of(const metal::float2x2 deviations) -> float3 {
    const metal::float2x2 squared = deviations * metal::transpose(deviations);
    return float3(squared[0].x, squared[1].y, squared[0].y);
}

// --- [OPENINGS]

template <typename Place>
[[gnu::always_inline]] static inline auto drawn_at(const Place site) -> float2 {
    return sample_sequence(as_type<uint2>(int2(metal::floor(site.position / site.pitch))), 0U, 0U)(0U).square;
}

template <typename Place, typename Levels, typename Weigh>
[[gnu::always_inline]] static inline auto scattered(const Place site, const Levels levels, const float2 at, const metal::float2x2 window, const imaging_blur_edge edge, const Weigh weigh) -> float4 {
    const Steps<most_reads> steps(site.reads);
    const float2 draw = drawn_at(site);
    const float2 cell = float2(metal::sqrt(M_PI_F * metal::abs(metal::determinant(window)) / float(steps.count)));
    const metal::float2x4 sum = fold(steps, metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 held) {
        const float2 offset = window * fibonacci_point(index, steps.count, draw.yx).disc();
        const Corners corners = weigh(float4(offset.x), float4(offset.y), cell);
        const float shown = bounded(edge) ? corners.share.x * inside(site, site.bounds.xy + at + offset) : corners.share.x;
        return held + metal::float2x4(shown > 0.0F ? shown * corners.tint * levels(at + offset, 0U) : float4(0.0F), corners.tint * (edge == imaging_blur_edge_transparent ? corners.share.x : shown));
    });
    return safe_div(float4(sum[0]), float4(sum[1]));
}

template <typename Place, typename Levels, typename Shape>
[[gnu::always_inline]] static inline auto opened(const imaging_blur record, const Place site, const Levels levels, const Shape shape, const float share) -> float4 {
    const float2 texel = levels.texel_size(0U);
    const float pixel = metal::max(texel.x, texel.y);
    const float2 at = site.position - site.bounds.xy;
    const float2 radius = metal::max(share * metal::abs(float2(record.radius)), faintest * pixel);
    const metal::float2x2 turn = rotation(record.angle);
    const metal::float2x2 reach(radius.x * turn[0], radius.y * turn[1]);
    const metal::float2x2 inverse = metal::transpose(metal::float2x2(turn[0] / radius.x, turn[1] / radius.y));
    const metal::float2x2 window = imaging_blur_spread(record) * reach;
    const float reads = 1.2F * metal::abs(metal::determinant(window)) / (pixel * pixel);
    const auto gathered = [&](const auto weigh) __attribute__((always_inline)) {
        const auto exact = [&] {
            const auto covered = [&](const uint, const auto summed) __attribute__((always_inline)) { return summed(spread_of(window), weigh); };
            return across_levels(levels, at, imaging_blur_octave(0.0F, reads, float(site.reads)), record.edge, covered);
        };
        return levels.top() == 0.0F && reads > float(site.reads) ? scattered(site, levels, at, window, record.edge, weigh) : exact();
    };
    const auto even = [&] {
        return gathered([&](const float4 x, const float4 y, const float2 cell) {
            const float4 across = inverse[0].x * x + inverse[1].x * y;
            const float4 down = inverse[0].y * x + inverse[1].y * y;
            const float4 squared = across * across + down * down;
            const float4 distance = metal::sqrt(squared);
            const float4 slope_across = (inverse[0].x * across + inverse[0].y * down) * cell.x;
            const float4 slope_down = (inverse[1].x * across + inverse[1].y * down) * cell.y;
            const float4 steepness = metal::sqrt(slope_across * slope_across + slope_down * slope_down);
            const float4 covered = metal::saturate(0.5F + safe_div(distance, steepness, float4(1.0F / FLT_EPSILON)) * (1.0F - distance));
            return Corners{covered * gaussian_weight(metal::min(squared, 1.0F), record.softness)};
        });
    };
    const auto bladed = [&] {
        const auto opening = lens_opening(record.pupil, field_offset(at - 0.5F * site.bounds.zw, site.bounds.zw));
        return gathered([&](const float4 x, const float4 y, const float2 cell) {
            const float texels = metal::max(radius.x, radius.y) / metal::max(cell.x, cell.y);
            const metal::float4x4 passed = [&](const auto... corner) { return metal::float4x4(opening(-texels * (inverse * float2(x[corner], y[corner])), float4(texels))...); }(0, 1, 2, 3);
            const float4 lit = metal::max(float4(0.25F) * passed, 0.0F);
            return Corners{lit, safe_div(passed * float4(1.0F), float4(metal::dot(lit, float4(1.0F))), float4(1.0F))};
        });
    };
    const auto drawn = [&] {
        return gathered([&](const float4 x, const float4 y, const float2 cell) {
            const float2 place = inverse * float2(0.25F * metal::dot(x, float4(1.0F)), 0.25F * metal::dot(y, float4(1.0F)));
            const float footprint = metal::max(metal::length(inverse[0]) * cell.x, metal::length(inverse[1]) * cell.y);
            return Corners{float4(metal::all(metal::abs(place) <= 1.0F) ? shape(0.5F - 0.5F * place, footprint) : 0.0F)};
        });
    };
    switch (record.opening) {
    case imaging_blur_opening_even:
        return even();
    case imaging_blur_opening_lens:
        return bladed();
    case imaging_blur_opening_picture:
        return drawn();
    }
}

// --- [PATHS]

template <typename Place, typename Moved>
[[gnu::always_inline]] static inline auto flow_of(const imaging_path_blur record, const Place site, const Moved moved) {
    return [=, bounds = site.bounds](const float2 at) {
        const auto followed = [&] {
            const float2 motion = moved(at, record.shutter.seconds);
            return motion * metal::min(1.0F, record.reach / metal::max(metal::length(motion), FLT_MIN));
        };
        return 2.0F * record.travelled(at, bounds) + (record.shutter.seconds > 0.0F ? followed() : float2(0.0F));
    };
}

template <typename Place, typename Picture, typename Flow>
[[gnu::always_inline]] static inline auto along(
    const imaging_path_blur record, const Place site, const Picture picture, const Flow flow, const imaging_blur_walk walk, const float share, const shading_color_gamut gamut) -> float4 {
    const float length = metal::max(share * walk.reach, 1e-3F * walk.gap);
    const float middle = record.middle((site.position - site.bounds.xy) / site.bounds.zw);
    const float2 span = length * (middle + float2(-0.5F, 0.5F));
    const float allowed = float(metal::clamp(site.reads, 1U, most_reads));
    const float ratio = metal::log2(metal::max(length / (walk.gap * allowed), 1.0F));
    const float stage = walk.stages > 0U ? metal::min(metal::ceil(ratio / metal::log2(float(walk.tents)) - faintest), float(walk.stages)) : 0.0F;
    const float filled = walk.gap * metal::powr(float(metal::max(walk.tents, 1U)), stage);
    const float gap = metal::max(filled, length / allowed);
    const float shift = gap > filled ? (drawn_at(site).y - 0.5F) * (1.0F - filled / gap) : 0.0F;
    const Streamline line = Streamline::of(site.position, span + gap * float2(-0.5F, 0.5F), record.zoom == 0.0F && record.spin == 0.0F && record.shutter.seconds == 0.0F, length / walk.gap, flow);
    const auto read = [&](const float time) {
        const float covered = metal::saturate((metal::min(time + 0.5F * gap, span.y) - metal::max(time - 0.5F * gap, span.x)) / gap);
        const float weight = covered * record.passing(2.0F * (metal::clamp(time, span.x, span.y) / length - middle), gap / length);
        const float2 at = line(time);
        const float shown = bounded(record.edge) ? weight * inside(site, at) : weight;
        return metal::float2x4(shown > 0.0F ? shown * picture(at, uint(stage)) : float4(0.0F), float4(record.edge == imaging_blur_edge_transparent ? weight : shown));
    };
    const auto exposed = [&] {
        const float first = metal::floor(span.x / gap - shift + 0.5F);
        const float last = metal::ceil(span.y / gap - shift - 0.5F);
        const metal::float2x4 sum =
            fold(Steps<most_reads + 4U>(last - first + 1.0F), metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 held) { return held + read((first + float(index) + shift) * gap); });
        return safe_div(float4(sum[0]), float4(sum[1]));
    };
    const auto parted = [&] {
        const float half_band = 0.5F * (shading_spectrum_samples_visible.longest - shading_spectrum_samples_visible.shortest);
        const float center = shading_spectrum_samples_visible.shortest + half_band;
        const auto wavelength = [&](const float time) { return center - 2.0F * half_band * (time / length - middle); };
        const float2 ends(metal::floor(span.x / gap - shift), metal::ceil(span.y / gap - shift));
        const float count = 4.0F * metal::ceil(0.25F * (ends.y - ends.x));
        const float first = ends.x - metal::floor(0.5F * (count - (ends.y - ends.x)));
        const shading_spectrum_samples band{wavelength((first + count + shift) * gap), wavelength((first + shift) * gap), uint(count), 0.5F, 1.0F};
        return dispersed<most_reads>(uint(count), [&](const float seen) { return read(length * (middle + (center - seen) / (2.0F * half_band))); }, gamut, band);
    };
    const float parting = metal::saturate(record.dispersion) * metal::saturate(0.5F * length / gap - 1.0F);
    return metal::mix(parting < 1.0F ? exposed() : float4(0.0F), parting > 0.0F ? parted() : float4(0.0F), parting);
}

// --- [VIEWS]

template <typename Place, typename Picture, typename Flow>
[[gnu::always_inline]] static inline auto view(
    const imaging_path_blur record, const Place site, const Picture picture, const Flow flow, const float share, const shading_color_gamut gamut = shading_color_gamut_rec709) -> float4 {
    const float farthest = metal::isfinite(record.reach) ? record.reach : metal::length(site.bounds.zw);
    const float length = imaging_path_blur_length(record, record.shutter.seconds > 0.0F ? farthest : 0.0F);
    const imaging_blur_walk walk{.gap = site.pixel() / metal::max(length, site.pixel()), .tents = 1U, .stages = 0U, .reach = 1.0F};
    const auto weighed = [&](const float2 at, const uint) { return entered(picture(at), record.steadiness, 0.0F); };
    const float4 mean = left(along(record, site, weighed, flow, walk, share, gamut), record.steadiness, 0.0F);
    return record.edge == imaging_blur_edge_layer ? kept(mean, picture(site.position).a) : mean;
}

template <typename Place, typename Picture, typename Shape>
[[gnu::always_inline]] static inline auto view(const imaging_blur record, const Place site, const Picture picture, const Shape shape, const float share) -> float4 {
    const auto weighed = [&](const float2 at) { return entered(picture(site.bounds.xy + at), record.steadiness, record.highlights); };
    const One_level level{weighed, site.bounds.zw, metal::max(metal::round(site.bounds.zw / site.pitch), 1.0F)};
    const float4 mean = left(opened(record, site, level, shape, share), record.steadiness, record.highlights);
    return record.edge == imaging_blur_edge_layer ? kept(mean, picture(site.position).a) : mean;
}

}

inline auto imaging_path_blur::middle(const float2 place) const -> float { return shutter.phase + safe_div(metal::dot(float2(shutter.readout), place - 0.5F), float(shutter.seconds)); }

inline auto imaging_path_blur::passing(const float place, const float finest) const -> float {
    const imaging_shutter resolved =
        with<&imaging_shutter::opening, &imaging_shutter::closing>(shutter, shutter.opening > finest ? shutter.opening : 0.0F, shutter.closing > finest ? shutter.closing : 0.0F);
    return metal::max(imaging_shutter_open(resolved, 0.5F + 0.5F * place) * gaussian_weight(place * place, softness), graphics::imaging::faintest);
}

inline auto imaging_path_blur::travelled(const float2 position, const float4 bounds) const -> float2 {
    const float2 rim = metal::mix(M_SQRT1_2_F * bounds.zw, float2(0.5F * metal::length(bounds.zw)), roundness);
    const float2 place = (position - bounds.xy - float2(center) * bounds.zw) / rim;
    const float distance = metal::length(place);
    const float2 outward = distance > 0.0F ? place * (metal::powr(metal::min(distance, 1.0F), order - 1.0F) / metal::max(distance, 1.0F)) : float2(0.0F);
    return float2(travel) + zoom * outward + spin * float2(-outward.y, outward.x);
}

#endif
