#pragma once

#include "downsampling.h"
#include "graphics/imaging/camera/lens.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/camera/motion_blur.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#else
#include "graphics/scheduling/plan.h"
#include "graphics/shading/motion.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_blur_most_reads = 256 };

PRESET float imaging_blur_separable_softness = 0.6F;
PRESET float imaging_blur_least_rest = 0.85F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Imaging_blur_role : uint32_t {
    imaging_blur_role_scene MEANING("Picture to blur, linear and premultiplied"),
    imaging_blur_role_share MEANING("Share of the reach at each place, in red. All of it where absent"),
    imaging_blur_role_opening MEANING("Picture whose alpha draws the opening"),
    imaging_blur_role_motion MEANING("Picture of motion a path follows"),
    imaging_blur_role_picture MEANING("The blurred picture, linear and premultiplied")
} Imaging_blur_role;

typedef enum __attribute__((enum_extensibility(closed))) Imaging_blur_edge : uint32_t {
    imaging_blur_edge_transparent MEANING("Nothing lies beyond the picture, so its border fades"),
    imaging_blur_edge_clamp MEANING("The border goes on beyond the picture"),
    imaging_blur_edge_normalize MEANING("What lies beyond the picture is left out of the mean")
} Imaging_blur_edge;

typedef enum __attribute__((enum_extensibility(closed))) Imaging_blur_opening : uint32_t {
    imaging_blur_opening_even MEANING("Falls off from the middle by softness"),
    imaging_blur_opening_lens MEANING("Light that meets the blades of a lens over a flat picture. A picture with depth takes the defocus of camera/defocus.h"),
    imaging_blur_opening_picture MEANING("Shape the alpha of a second picture draws")
} Imaging_blur_opening;

typedef struct Imaging_blur {
    packed_float2 radius MEANING("Reach in points along the axis and across it. Equal for an even blur, 0 across for one direction alone");
    float angle PARAMETER(parameter_unit_radian, -6.2831853F, 6.2831853F, "Turn of the axis");
    Imaging_blur_opening opening;
    float softness PARAMETER(parameter_unit_one, 0.2F, 16.0F, "Standard deviation of an even falloff as a share of the reach. 0.42 falls off as a Gaussian does, 16 is a flat disc") USUAL(0.3F, 0.6F);
    Lens_pupil pupil MEANING("Blades, colors and barrel of a lens opening");
    float highlights PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Stops of weight white light gains over black through a lens or a picture, which stands in for clipped highlights");
    float steadiness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its own light by which a read weighs less, which stops a single bright pixel from flickering and dims it");
    Imaging_blur_edge edge;

#ifdef __METAL_VERSION__
    auto reached(float share) const -> Imaging_blur;
#endif
} Imaging_blur;

typedef struct Imaging_path_blur {
    packed_float2 travel MEANING("Points from the middle of the path to its end, the same at every place");
    packed_float2 center MEANING("Place the zoom and the spin leave still, as a share of the picture");
    float zoom MEANING("Points the path adds away from the center at the rim, toward it below 0");
    float spin MEANING("Points the path adds around the center at the rim");
    float order PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Power of the distance from the center by which zoom and spin grow, 1 for a turning or approaching picture");
    float roundness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shape of the rim through the corners, 1 a circle and 0 an ellipse with the sides of the picture");
    float seconds PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Exposure over a picture of motion, 0 for the path alone");
    float opening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the exposure the shutter takes to open");
    float closing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the exposure the shutter takes to close");
    float phase PARAMETER(parameter_unit_one, -0.5F, 0.5F, "Exposures from the pictured moment to the middle of the path, -0.5 to end on it");
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that parts into its wavelengths along the path");
    Imaging_blur_edge edge;

#ifdef __METAL_VERSION__
    auto reached(float share) const -> Imaging_path_blur;
    auto travelled(float2 position, float4 bounds) const -> float2;
#endif
} Imaging_path_blur;

typedef struct Imaging_blur_frame {
    float pixel MEANING("Points a pixel of the output spans");
    uint32_t reads PARAMETER(parameter_unit_one, 1, imaging_blur_most_reads, "Most reads of the picture a pixel takes") USUAL(8, 256);
} Imaging_blur_frame;

static_assert(sizeof(Imaging_blur) == 32U + sizeof(Lens_pupil) && alignof(Imaging_blur) == 4U);
static_assert(__builtin_offsetof(Imaging_blur, softness) == 16U && __builtin_offsetof(Imaging_blur, pupil) == 20U && __builtin_offsetof(Imaging_blur, highlights) == 20U + sizeof(Lens_pupil));
static_assert(sizeof(Imaging_path_blur) == 56U && alignof(Imaging_path_blur) == 4U);
static_assert(__builtin_offsetof(Imaging_path_blur, zoom) == 16U && __builtin_offsetof(Imaging_path_blur, seconds) == 32U && __builtin_offsetof(Imaging_path_blur, edge) == 52U);
static_assert(sizeof(Imaging_blur_frame) == 8U && alignof(Imaging_blur_frame) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline bool imaging_blur_round(const Imaging_blur blur) {
    return blur.opening == imaging_blur_opening_even && blur.softness <= imaging_blur_separable_softness && blur.radius.x == blur.radius.y;
}

#ifndef __METAL_VERSION__
size_t imaging_blur_plan(const Imaging_blur* _Nonnull blur,
    const Imaging_blur_frame* _Nonnull frame,
    const scheduling_request* _Nonnull request,
    void* _Nullable storage,
    size_t size,
    scheduling_refusal* _Nullable refusal);

size_t imaging_path_blur_plan(const Imaging_path_blur* _Nonnull blur,
    const motion_field* _Nullable motion,
    const Imaging_blur_frame* _Nonnull frame,
    const scheduling_request* _Nonnull request,
    void* _Nullable storage,
    size_t size,
    scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif

#ifdef __METAL_VERSION__
namespace blurs {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint most_reads = imaging_blur_most_reads;
constexpr constant uint most_pairs = 7U;
constexpr constant float normal_reach = 3.0F;
constexpr constant float narrowest_rest = 0.05F;
constexpr constant float level_variance = imaging_downsample_variance / 3.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Site {
    float4 bounds;
    float2 position;
    float pixel;
    uint reads;
};

struct Opened {
    float2 place;
    float4 weight;
};

template <typename Place, typename Picture>
struct Tap {
    Place site;
    Picture picture;
    Imaging_blur_edge edge;
    float steadiness;
    float highlights;

    auto inside(const float2 at, const float level) const -> float {
        const float2 rate = 1.0F / (metal::exp2(level) * picture.texel());
        const float2 local = at - site.bounds.xy;
        const float2 shown = metal::clamp(0.5F + metal::min(local, site.bounds.zw - local) * rate, float2(0.0F), metal::saturate(site.bounds.zw * rate));
        return shown.x * shown.y;
    }

    auto operator()(const float2 at, const float level, const float4 weight = float4(1.0F)) const -> metal::float2x4 {
        const float shown = edge == imaging_blur_edge_clamp ? 1.0F : inside(at, level);
        const auto read = [&] {
            const float4 color = picture(at, level);
            const float4 share = weight * (highlights > 0.0F ? highlight_weight(color, highlights) : float4(1.0F));
            const float4 restrained = color / metal::fma(steadiness, metal::max(rec709_luma(color.rgb), 0.0F), 1.0F);
            return metal::float2x4(restrained * share * shown, edge == imaging_blur_edge_normalize ? share * shown : share);
        };
        return shown > 0.0F ? read() : metal::float2x4(float4(0.0F), edge == imaging_blur_edge_normalize ? float4(0.0F) : weight);
    }

    auto mean(const metal::float2x4 sum) const -> float4 {
        const float4 held = safe_div(float4(sum[0]), float4(sum[1]));
        return held / metal::max(metal::fma(-steadiness, metal::max(rec709_luma(held.rgb), 0.0F), 1.0F), FLT_EPSILON);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SPACING]

template <typename Place>
static inline auto draws(const Place site) -> float2 {
    return sample_sequence(as_type<uint2>(int2(metal::floor(site.position / site.pixel))), 0U, 0U)(0U).square;
}

template <typename Picture>
static inline auto level_across(const Picture picture, const float gap) -> float {
    const float2 texel = picture.texel();
    return metal::log2(metal::max(gap / metal::max(texel.x, texel.y), 1.0F));
}

static inline auto shifted(const float draw, const float pixel, const float gap) -> float { return (draw - 0.5F) * metal::saturate(1.0F - safe_div(pixel, gap, 1.0F)); }

template <typename Place>
static inline auto allowed(const Place site) -> float {
    return float(metal::min(site.reads, most_reads));
}

static inline auto line_deviation(const float softness) -> float {
    const float edge = 1.0F / softness;
    const float density = 0.5F * M_2_SQRTPI_F * M_SQRT1_2_F * metal::exp(-0.5F * edge * edge);
    return softness * metal::sqrt(metal::max(1.0F - 2.0F * edge * density / (1.0F - 2.0F * normal_survival(edge)), 0.0F));
}

// --- [SPREAD]

template <typename Place, typename Picture>
[[gnu::always_inline]] static inline auto line(const Imaging_blur record, const Place site, const Picture picture) -> float4 {
    const Tap<Place, Picture> tap{site, picture, record.edge, record.steadiness, 0.0F};
    const float reach = metal::abs(float2(record.radius).x);
    const float held = metal::max(metal::floor(0.5F * (allowed(site) - 1.0F)), 1.0F);
    const float count = metal::clamp(metal::ceil(reach / site.pixel), 1.0F, held);
    const float gap = reach / count;
    const float shift = shifted(draws(site).x, site.pixel, gap);
    const float level = level_across(picture, gap);
    const float2 axis = reach * bearing(record.angle);
    return tap.mean(fold(Steps<most_reads>(2.0F * count + 1.0F), metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 sum) {
        const float place = (float(index) - count + shift) / count;
        return sum + tap(site.position + place * axis, level, float4(gaussian_weight(place * place, record.softness)));
    }));
}

template <typename Place, typename Picture, typename Opening>
[[gnu::always_inline]] static inline auto area(const Imaging_blur record, const Place site, const Picture picture, const float highlights, const Opening opening) -> float4 {
    const Tap<Place, Picture> tap{site, picture, record.edge, record.steadiness, highlights};
    const float2 reach = metal::abs(float2(record.radius));
    const float2 sides = 2.0F * reach / site.pixel + 1.0F;
    const float count = footprint_taps(sides.x * sides.y, allowed(site));
    const float level = level_across(picture, metal::sqrt(M_PI_F * reach.x * reach.y / count));
    const metal::float2x2 turn = rotation(record.angle);
    const float2 draw = draws(site);
    return tap.mean(fold(Steps<most_reads>(count), metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 sum) {
        const Opened opened = opening(float2((float(index) + draw.x) / count, metal::fract(float(index) * (math_golden_angle / math_tau) + draw.y)));
        return metal::any(opened.weight > 0.0F) ? sum + tap(site.position + turn * (reach * opened.place), level, opened.weight) : sum;
    }));
}

template <typename Place, typename Picture>
[[gnu::always_inline]] static inline auto even(const Imaging_blur record, const Place site, const Picture picture) -> float4 {
    const float held = 1.0F - gaussian_weight(1.0F, record.softness);
    return area(record, site, picture, 0.0F, [&](const float2 square) {
        const float squared = -2.0F * record.softness * record.softness * metal::log(metal::max(metal::fma(-square.x, held, 1.0F), FLT_EPSILON));
        return Opened{metal::sqrt(metal::min(squared, 1.0F)) * bearing(math_tau * square.y), float4(1.0F)};
    });
}

template <typename Place, typename Picture>
[[gnu::always_inline]] static inline auto lens(const Imaging_blur record, const Place site, const Picture picture) -> float4 {
    const float2 centered = site.position - site.bounds.xy - 0.5F * site.bounds.zw;
    const auto opening = lens_opening(record.pupil, field_offset(centered, site.bounds.zw));
    const float2 stretch = float2(1.0F / record.pupil.iris.squeeze, 1.0F) * record.pupil.iris.circumradius;
    const float2 reach = metal::abs(float2(record.radius)) / site.pixel;
    const float radius = metal::max(reach.x, reach.y);
    return area(record, site, picture, record.highlights, [&](const float2 square) {
        const float2 place = stretch * metal::sqrt(square.x) * bearing(math_tau * square.y);
        return Opened{place, opening(-place * radius, float4(radius))};
    });
}

template <typename Place, typename Picture, typename Shape>
[[gnu::always_inline]] static inline auto shaped(const Imaging_blur record, const Place site, const Picture picture, const Shape shape) -> float4 {
    return area(record, site, picture, record.highlights, [&](const float2 square) {
        const float2 place = 2.0F * square - 1.0F;
        return Opened{place, float4(shape(0.5F - 0.5F * place))};
    });
}

template <typename Place, typename Picture, typename Shape>
[[gnu::always_inline]] static inline auto spread(const Imaging_blur record, const Place site, const Picture picture, const Shape shape) -> float4 {
    switch (record.opening) {
    case imaging_blur_opening_even:
        return float2(record.radius).y == 0.0F ? line(record, site, picture) : even(record, site, picture);
    case imaging_blur_opening_lens:
        return lens(record, site, picture);
    case imaging_blur_opening_picture:
        return shaped(record, site, picture, shape);
    }
}

// --- [LEVELS]

template <typename Place, typename Levels>
[[gnu::always_inline]] static inline auto leveled(const Imaging_blur record, const Place site, const Levels levels) -> float4 {
    const Tap<Place, Levels> tap{site, levels, record.edge, record.steadiness, 0.0F};
    const float2 deviation = line_deviation(record.softness) * metal::abs(float2(record.radius).x) / levels.texel();
    const float2 variance = deviation * deviation + level_variance;
    const float finest = metal::min(variance.x, variance.y);
    const float level = metal::min(metal::floor(0.5F * metal::log2(metal::max(finest / (imaging_blur_least_rest * imaging_blur_least_rest + level_variance), 1.0F))), levels.top());
    const float2 rest = metal::sqrt(metal::max(variance * metal::exp2(-2.0F * level) - level_variance, narrowest_rest));
    const float2 size = levels.size(level);
    const float2 cell = site.bounds.zw / size;
    const float2 center = (site.position - site.bounds.xy) / cell;
    const float2 reach = metal::min(normal_reach * rest, 0.5F * float(2U * most_pairs - 2U));
    const float2 first = metal::floor(center - reach);
    const float2 pairs = metal::ceil(0.5F * (metal::floor(center + reach) - first + 1.0F));
    const auto weigh = [&](const float2 texel) { return metal::exp(-0.5F * ((texel - center) / rest) * ((texel - center) / rest)); };
    return tap.mean(fold(Steps<most_pairs * most_pairs>(pairs.x * pairs.y), metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 sum) {
        const float2 left = first + 2.0F * float2(float(index % uint(pairs.x)), float(index / uint(pairs.x))) + 0.5F;
        const float2 near = weigh(left);
        const float2 far = weigh(left + 1.0F);
        const float2 weight = near + far;
        return sum + tap(site.bounds.xy + (left + safe_div(far, weight)) * cell, level, float4(weight.x * weight.y));
    }));
}

// --- [PATH]

template <typename Place, typename Picture, typename Moved>
[[gnu::always_inline]] static inline auto path(const Imaging_path_blur record, const Place site, const Picture picture, const Moved moved) -> float4 {
    const Tap<Place, Picture> tap{site, picture, record.edge, 0.0F, 0.0F};
    const float2 travel = record.travelled(site.position, site.bounds) + (record.seconds > 0.0F ? 0.5F * moved(site.position, record.seconds) : float2(0.0F));
    const float length = 2.0F * metal::length(travel);
    const float count = footprint_taps(length / site.pixel, allowed(site));
    const float gap = length / count;
    const float shift = shifted(draws(site).x, site.pixel, gap);
    const float level = level_across(picture, gap);
    const metal_shutter shutter{.exposure = 2.0F, .interval = 1.0F, .opening = record.opening, .closing = record.closing, .phase = record.phase, .readout = packed_float2(0.0F)};
    const auto exposed = [&] {
        return tap.mean(fold(Steps<most_reads>(count), metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 sum) {
            return sum + tap(site.position - shutter((float(index) + 0.5F + shift) / count, float2(0.5F)) * travel, level);
        }));
    };
    const auto parted = [&] { return dispersed_along([&](const float2 at) { return tap(at, level); }, site.position - 2.0F * record.phase * travel, travel, site.pixel, allowed(site)); };
    const float share = metal::saturate(record.dispersion);
    return metal::mix(share < 1.0F ? exposed() : float4(0.0F), share > 0.0F ? parted() : float4(0.0F), share);
}

}

inline auto Imaging_blur::reached(const float share) const -> Imaging_blur { return with<&Imaging_blur::radius>(*this, packed_float2(share * float2(radius))); }

inline auto Imaging_path_blur::reached(const float share) const -> Imaging_path_blur {
    return with<&Imaging_path_blur::travel, &Imaging_path_blur::zoom, &Imaging_path_blur::spin, &Imaging_path_blur::seconds>(
        *this, packed_float2(share * float2(travel)), share * zoom, share * spin, share * seconds);
}

inline auto Imaging_path_blur::travelled(const float2 position, const float4 bounds) const -> float2 {
    const float2 rim = metal::mix(M_SQRT1_2_F * bounds.zw, float2(0.5F * metal::length(bounds.zw)), roundness);
    const float2 place = (position - bounds.xy - float2(center) * bounds.zw) / rim;
    const float distance = metal::length(place);
    const float2 outward = distance > 0.0F ? place * (metal::powr(metal::min(distance, 1.0F), order - 1.0F) / metal::max(distance, 1.0F)) : float2(0.0F);
    return float2(travel) + zoom * outward + spin * float2(-outward.y, outward.x);
}
#endif
