#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum film_stage_code : uint32_t { film_stage_code_camera, film_stage_code_print } film_stage_code;

typedef struct Film_gauge {
    packed_float2 picture PARAMETER(parameter_unit_micrometer, 1000.0F, 3.0e+5F, "Width and height of the picture on the film");
    float pitch PARAMETER(parameter_unit_micrometer, 1000.0F, 3.0e+5F, "Travel of the film from one picture to the next");
    float travel PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction in the picture in which the next frame lies, 0 below it and a quarter turn beside it");
    float rate PARAMETER(parameter_unit_hertz, 0.0F, 1000.0F, "Frames shown each second") USUAL(12.0F, 60.0F);
} Film_gauge;

#ifdef __METAL_VERSION__
struct Film_place {
    float2 at;
    int turn;
};
#endif

typedef struct Film_frame {
    Film_gauge gauge;
    film_stage_code stage MEANING("Film the frame lies on, the one in the camera or its print");
    uint32_t index MEANING("Number of the frame on the strip");
    uint32_t reel MEANING("Strip the frame belongs to. Another number gives other marks, grain and motion");
    float pixel PARAMETER(parameter_unit_micrometer, 0.05F, 500.0F, "Width of a pixel on the film") USUAL(1.0F, 25.0F);
    metal_grid_origin origin MEANING("Pixel of the frame at the first pixel of the picture");

#ifdef __METAL_VERSION__
    auto gate(float2 place) const -> float2;
    auto texel(float2 point) const -> float2;
    auto strip(float2 point, float period) const -> Film_place;
    auto after(uint first, float2 point) const -> float2;
    auto draws(uint stream) const -> uint;
#endif
} Film_frame;

typedef struct Film_span {
    uint32_t first MEANING("Frame it begins at");
    uint32_t count MEANING("Frames it lasts, 0 to the end of the reel");
    float fade PARAMETER(parameter_unit_one, 0.0F, 1.0e+5F, "Frames over which it comes in, and over which it goes") USUAL(0.0F, 48.0F);

#ifdef __METAL_VERSION__
    auto level(float frames) const -> float;
#endif
} Film_span;

static_assert(sizeof(Film_gauge) == 20U && alignof(Film_gauge) == 4U);
static_assert(sizeof(Film_frame) == 44U && alignof(Film_frame) == 4U);
static_assert(sizeof(Film_span) == 12U && alignof(Film_span) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET Film_gauge film_gauge_super35 = {.picture = {24890.0F, 18660.0F}, .pitch = 19000.0F, .rate = 24.0F};
PRESET Film_gauge film_gauge_academy35 = {.picture = {21950.0F, 16000.0F}, .pitch = 19000.0F, .rate = 24.0F};
PRESET Film_gauge film_gauge_vistavision = {.picture = {37720.0F, 24920.0F}, .pitch = 38000.0F, .travel = 1.5707964F, .rate = 24.0F};
PRESET Film_gauge film_gauge_large65 = {.picture = {52480.0F, 23010.0F}, .pitch = 23750.0F, .rate = 24.0F};
PRESET Film_gauge film_gauge_imax = {.picture = {70410.0F, 52630.0F}, .pitch = 71250.0F, .travel = 1.5707964F, .rate = 24.0F};
PRESET Film_gauge film_gauge_super16 = {.picture = {12520.0F, 7410.0F}, .pitch = 7620.0F, .rate = 24.0F};
PRESET Film_gauge film_gauge_standard16 = {.picture = {10260.0F, 7490.0F}, .pitch = 7620.0F, .rate = 24.0F};
PRESET Film_gauge film_gauge_super8 = {.picture = {5790.0F, 4010.0F}, .pitch = 4234.0F, .rate = 18.0F};
PRESET Film_gauge film_gauge_standard8 = {.picture = {4800.0F, 3510.0F}, .pitch = 3810.0F, .rate = 16.0F};
PRESET Film_gauge film_gauge_still35 = {.picture = {36000.0F, 24000.0F}, .pitch = 38000.0F, .travel = 1.5707964F, .rate = 24.0F};
PRESET Film_gauge film_gauge_medium645 = {.picture = {56000.0F, 41500.0F}, .pitch = 45000.0F, .rate = 24.0F};

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

// --- [PLACES]

#ifndef __METAL_VERSION__

static inline uint32_t film_frame_index(const Film_gauge gauge, const double seconds) {
    const double frames = seconds * gauge.rate + 0.00390625;
    return frames < 1.0 ? 0U : frames < 4294967295.0 ? (uint32_t)frames : 0xFFFFFFFFU;
}

static inline Film_frame film_frame_shown(const Film_gauge gauge, const uint32_t width, const uint32_t height, const double seconds) {
    const float pixel = gauge.picture.x / (float)width;
    const float tall = pixel * (float)height;
    const float along = 1.0F + __builtin_fabsf(__builtin_cosf(gauge.travel)) * (tall / gauge.picture.y - 1.0F);
    const Film_frame shown = {
        .gauge = {.picture = {gauge.picture.x, tall}, .pitch = along > 1.0F ? along * gauge.pitch : gauge.pitch, .travel = gauge.travel, .rate = gauge.rate},
        .stage = film_stage_code_print,
        .index = film_frame_index(gauge, seconds),
        .reel = 0U,
        .pixel = pixel,
        .origin = {0U, 0U}
    };
    return shown;
}

#else

inline auto Film_frame::gate(const float2 place) const -> float2 { return (place + float2(float(origin.x), float(origin.y))) * pixel - 0.5F * float2(gauge.picture); }

inline auto Film_frame::texel(const float2 point) const -> float2 { return (point + 0.5F * float2(gauge.picture)) / pixel - float2(float(origin.x), float(origin.y)); }

inline auto Film_frame::strip(const float2 point, const float period) const -> Film_place {
    const ulong travelled = ulong(index) * ulong(gauge.pitch);
    const ulong turn = ulong(period);
    return {rotation(gauge.travel) * point + float2(0.0F, float(travelled % turn)), int(travelled / turn)};
}

inline auto Film_frame::after(const uint first, const float2 point) const -> float2 { return rotation(gauge.travel) * point + float2(0.0F, float(int(index - first)) * metal::floor(gauge.pitch)); }

inline auto Film_frame::draws(const uint stream) const -> uint { return pcg(uint3(reel, uint(stage), stream)).x; }

inline auto Film_span::level(const float frames) const -> float {
    const float since = frames - float(first) + 0.5F;
    const float inside = count > 0U ? metal::min(since, float(count) - since) : since;
    return fade > 0.0F ? metal::saturate(inside / fade) : float(inside >= 0.0F);
}

#endif

// --- [MOTION]

static inline uint32_t film_mixed(const uint32_t word) {
    const uint32_t first = (uint32_t)((uint64_t)(word ^ (word >> 16U)) * 0x21F0AAADU & 0xFFFFFFFFU);
    const uint32_t second = (uint32_t)((uint64_t)(first ^ (first >> 15U)) * 0x735A2D97U & 0xFFFFFFFFU);
    return second ^ (second >> 15U);
}

static inline float film_draw(const uint32_t field, const uint32_t knot) {
    const uint32_t word = film_mixed(field ^ knot);
    const uint32_t sum = (word & 0xFFU) + (word >> 8U & 0xFFU) + (word >> 16U & 0xFFU) + (word >> 24U);
    return ((float)sum - 510.0F) / 147.8F;
}

static inline float film_drift(const Film_frame frame, const uint32_t stream, const float pace) {
    const uint32_t field = film_mixed(film_mixed(film_mixed(frame.reel ^ 0x9E3779B9U) ^ (uint32_t)frame.stage) ^ stream);
    const float place = (float)frame.index * (pace < frame.gauge.rate ? pace / frame.gauge.rate : 1.0F);
    const uint32_t knot = (uint32_t)place;
    const float past = place - (float)knot;
    const float share = past * past * (3.0F - 2.0F * past);
    const float before = 1.0F - share;
    return (before * film_draw(field, knot) + share * film_draw(field, knot + 1U)) / __builtin_sqrtf(before * before + share * share);
}

#pragma clang diagnostic pop
