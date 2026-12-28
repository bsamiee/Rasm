#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/drift.h"
#include "graphics/shading/random/hash.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_film_stage_kind : uint32_t { imaging_film_stage_kind_camera, imaging_film_stage_kind_print } imaging_film_stage_kind;

typedef struct SUBJECT(form) imaging_film_gauge {
    packed_float2 picture PARAMETER(parameter_unit_micrometer, 0x1p-126F, __FLT_MAX__, "Width and height of the picture on the film") LANES("width", "height") USUAL(1000.0F, 3.0e+5F);
    float pitch PARAMETER(parameter_unit_micrometer, 1000.0F, 3.0e+5F, "Travel of the film from one picture to the next");
    float travel PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction in the picture in which the next frame lies, 0 below it and a quarter turn beside it") USUAL(-3.1415927F, 3.1415927F);
    float rate PARAMETER(parameter_unit_hertz, -1000.0F, 1000.0F, "Frames shown each second, below 0 for film that runs backward") USUAL(12.0F, 60.0F);
} imaging_film_gauge;

#ifdef __METAL_VERSION__
struct Film_place {
    float2 at;
    int turn;
};

struct Film_picture {
    float2 texel;
    float share;
};
#endif

typedef struct imaging_film_motion {
    packed_float2 shift MEANING("Um across and down the picture by which the film lies off its place in the gate");
    float reduction MEANING("Share by which the film is seen smaller there, as it stands off the plane in focus");
} imaging_film_motion;

typedef struct SUBJECT(form) imaging_film_frame {
    imaging_film_gauge gauge;
    imaging_film_stage_kind stage MEANING("Film the frame lies on, the one in the camera or its print");
    int32_t index MEANING("Number of the frame on the strip, which runs on both ways from 0");
    uint32_t reel MEANING("Strip the frame belongs to. Another number gives other marks, grain and motion");
    float pixel PARAMETER(parameter_unit_micrometer, 0x1p-126F, __FLT_MAX__, "Width of a pixel on the film") USUAL(1.0F, 25.0F);
    shading_kernel_origin origin MEANING("Pixel of the frame at the first pixel of the picture");
    imaging_film_motion motion SUPPLIED("How the film lies under these pixels where a gate has moved it, 0 for film that lies straight");

#ifdef __METAL_VERSION__
    static constexpr constant float darkest = 3.2F;
    static constexpr constant float contrast = 3.0F;

    auto straight() const -> imaging_film_frame;
    MEANING("Pixels from the corner of the frame to the film under a place") auto cells(float2 place) const -> float2;
    MEANING("Um from the middle of the frame to the film under a place") auto point(float2 place) const -> float2;
    MEANING("The same from the middle of the frame that has come to lie there") auto passing(float2 place) const -> float2;
    auto texel(float2 point) const -> float2;
    auto strip(float2 point, float period, int first = 0) const -> Film_place;
    auto after(int first, float2 point) const -> float2;
    auto picture(float2 film) const -> Film_picture;
    auto draws(uint stream) const -> uint;
    auto drift(uint stream, float pace) const -> float;
    auto density(float3 light) const -> float3;
    auto shown(float4 color, float3 held, float3 changed) const -> float4;
#endif
} imaging_film_frame;

typedef struct SUBJECT(form) imaging_film_span {
    int32_t first MEANING("Frame it begins at");
    uint32_t count MEANING("Frames it lasts, 0 to the end of the reel. A span of zeros holds for the whole reel, the frames before its first one included");
    float fade PARAMETER(parameter_unit_one, 0.0F, 1.0e+5F, "Frames over which it comes in, and over which it goes") USUAL(0.0F, 48.0F);

#ifdef __METAL_VERSION__
    auto level(float frames) const -> float;
#endif
} imaging_film_span;

typedef struct SUBJECT(form) imaging_film_stop {
    float start PARAMETER(parameter_unit_second, 0.0F, 1.0e+5F, "Time of the shot at which the film stops in the gate");
    float length PARAMETER(parameter_unit_second, 0.0F, 1.0e+5F, "Time it stands there before it runs on, 0 to the end of the shot") USUAL(0.0F, 30.0F);
    float crawl PARAMETER(parameter_unit_micrometer, -1.0e+5F, 1.0e+5F, "Um a second at which the stopped film creeps on at first, above 0 toward the next frame") USUAL(0.0F, 3000.0F);
    float settling PARAMETER(parameter_unit_second, 0.0F, 1.0e+5F, "Time in which that creep slows to 37 percent. It rests where it ends and does not come back") USUAL(0.2F, 5.0F);
} imaging_film_stop;

static_assert(sizeof(imaging_film_stop) == 16U && sizeof(imaging_film_motion) == 12U && alignof(imaging_film_motion) == 4U);
static_assert(sizeof(imaging_film_gauge) == 20U && alignof(imaging_film_gauge) == 4U);
static_assert(sizeof(imaging_film_frame) == 56U && alignof(imaging_film_frame) == 4U);
static_assert(sizeof(imaging_film_span) == 12U && alignof(imaging_film_span) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEMBER(imaging_film_frame, draws(self:stream:)) static inline uint32_t imaging_film_draws(const imaging_film_frame frame, const uint32_t stream) {
    return shading_mixed_word(shading_mixed_word(shading_mixed_word(frame.reel ^ 0x9E3779B9U) ^ STATIC_CAST(uint32_t, frame.stage)) ^ stream);
}

MEMBER(imaging_film_frame, drift(self:stream:pace:)) static inline float imaging_film_drift(const imaging_film_frame frame, const uint32_t stream, const float pace) {
    return shading_drift_at(imaging_film_draws(frame, stream), frame.index, frame.gauge.rate, pace);
}

#ifndef __METAL_VERSION__

MEMBER(imaging_film_gauge, index(self:at:)) static inline int32_t imaging_film_frame_index(const imaging_film_gauge gauge, const double seconds) {
    const double farthest = 2147483647.0;
    const double frames = seconds * STATIC_CAST(double, gauge.rate < 0.0F ? -gauge.rate : gauge.rate) + 0.00390625;
    const double held = frames < -farthest ? -farthest : frames < farthest ? frames : farthest;
    const int32_t whole = STATIC_CAST(int32_t, held);
    const int32_t index = held < STATIC_CAST(double, whole) ? whole - 1 : whole;
    return gauge.rate < 0.0F ? -index : index;
}

MEMBER(imaging_film_stop, stood(self:at:)) static inline double imaging_film_stood(const imaging_film_stop stop, const double seconds) {
    const double since = seconds > STATIC_CAST(double, stop.start) ? seconds - STATIC_CAST(double, stop.start) : 0.0;
    return stop.length > 0.0F && since > STATIC_CAST(double, stop.length) ? STATIC_CAST(double, stop.length) : since;
}

MEMBER(imaging_film_stop, crawled(self:at:)) static inline float imaging_film_crawled(const imaging_film_stop stop, const double seconds) {
    return stop.settling > 0.0F ? -stop.crawl * stop.settling * __builtin_expm1f(-STATIC_CAST(float, imaging_film_stood(stop, seconds)) / stop.settling) : 0.0F;
}

MEMBER(imaging_film_gauge, covering(self:picture:)) static inline imaging_film_gauge imaging_film_gauge_covering(const imaging_film_gauge gauge, const packed_float2 picture) {
    const float cosine = __builtin_cosf(gauge.travel);
    const float below = cosine * cosine;
    const float along = below * (picture.y / gauge.picture.y) + (1.0F - below) * (picture.x / gauge.picture.x);
    const imaging_film_gauge covering = {.picture = picture, .pitch = along > 1.0F ? along * gauge.pitch : gauge.pitch, .travel = gauge.travel, .rate = gauge.rate};
    return covering;
}

MEMBER(imaging_film_gauge, frame(self:width:height:at:)) static inline imaging_film_frame imaging_film_frame_shown(
    const imaging_film_gauge gauge, const uint32_t width, const uint32_t height, const double seconds) {
    const float pixel = gauge.picture.x / STATIC_CAST(float, width);
    const packed_float2 picture = {gauge.picture.x, pixel * STATIC_CAST(float, height)};
    const imaging_film_frame shown = {
        .gauge = imaging_film_gauge_covering(gauge, picture),
        .stage = imaging_film_stage_kind_print,
        .index = imaging_film_frame_index(gauge, seconds),
        .reel = 0U,
        .pixel = pixel,
        .origin = {0U, 0U},
        .motion = {.shift = {0.0F, 0.0F}, .reduction = 0.0F}
    };
    return shown;
}

MEMBER(imaging_film_frame, printed(self:on:enlargement:)) static inline imaging_film_frame imaging_film_frame_printed(
    const imaging_film_frame negative, const imaging_film_gauge gauge, const float enlargement) {
    const packed_float2 picture = {enlargement * negative.gauge.picture.x, enlargement * negative.gauge.picture.y};
    const imaging_film_gauge camera = {.picture = picture, .pitch = enlargement * negative.gauge.pitch, .travel = negative.gauge.travel, .rate = negative.gauge.rate};
    const imaging_film_gauge print = {.picture = gauge.picture, .pitch = gauge.pitch, .travel = gauge.travel, .rate = negative.gauge.rate};
    imaging_film_frame printed = negative;
    printed.gauge = gauge.pitch > 0.0F ? imaging_film_gauge_covering(print, picture) : camera;
    printed.stage = imaging_film_stage_kind_print;
    printed.pixel *= enlargement;
    printed.motion.shift.x *= enlargement;
    printed.motion.shift.y *= enlargement;
    return printed;
}

#endif

#ifdef __METAL_VERSION__

inline auto imaging_film_frame::straight() const -> imaging_film_frame { return with<&imaging_film_frame::motion>(*this, imaging_film_motion{}); }

inline auto imaging_film_frame::cells(const float2 place) const -> float2 {
    const float2 aside = 0.5F * motion.reduction * float2(gauge.picture) + float2(motion.shift);
    return (place + float2(float(origin.x), float(origin.y))) * (1.0F + motion.reduction) - aside / pixel;
}

inline auto imaging_film_frame::point(const float2 place) const -> float2 { return cells(place) * pixel - 0.5F * float2(gauge.picture); }

inline auto imaging_film_frame::passing(const float2 place) const -> float2 {
    const metal::float2x2 axes = rotation(gauge.travel);
    const float2 film = axes * point(place);
    const float passed = metal::rint(film.y / gauge.pitch) - metal::rint((axes * straight().point(place)).y / gauge.pitch);
    return metal::transpose(axes) * float2(film.x, film.y - gauge.pitch * passed);
}

inline auto imaging_film_frame::texel(const float2 point) const -> float2 {
    return ((point + float2(motion.shift)) / (1.0F + motion.reduction) + 0.5F * float2(gauge.picture)) / pixel - float2(float(origin.x), float(origin.y));
}

inline auto imaging_film_frame::strip(const float2 point, const float period, const int first) const -> Film_place {
    constexpr float parts = 256.0F;
    const long turn = long(parts * period);
    const long travelled = (long(index) - long(first)) * long(parts * gauge.pitch);
    const long past = (travelled % turn + turn) % turn;
    return {rotation(gauge.travel) * point + float2(0.0F, float(past) / parts), int((travelled - past) / turn)};
}

inline auto imaging_film_frame::after(const int first, const float2 point) const -> float2 { return rotation(gauge.travel) * point + float2(0.0F, float(long(index) - long(first)) * gauge.pitch); }

inline auto imaging_film_frame::picture(const float2 film) const -> Film_picture {
    const metal::float2x2 axes = rotation(gauge.travel);
    const float2 framed(film.x, film.y - gauge.pitch * metal::rint(film.y / gauge.pitch));
    const float2 half_frame = 0.5F * metal::float2x2(metal::abs(axes[0]), metal::abs(axes[1])) * float2(gauge.picture);
    const float2 covered = metal::saturate(0.5F + (half_frame - metal::abs(framed)) / pixel);
    return {texel(metal::transpose(axes) * framed), covered.x * covered.y};
}

inline auto imaging_film_frame::draws(const uint stream) const -> uint { return imaging_film_draws(*this, stream); }

inline auto imaging_film_frame::drift(const uint stream, const float pace) const -> float { return imaging_film_drift(*this, stream, pace); }

inline auto imaging_film_frame::density(const float3 light) const -> float3 {
    const float3 seen = metal::clamp(-metal::log10(metal::max(light, FLT_MIN)), 0.0F, darkest);
    return stage == imaging_film_stage_kind_camera ? (darkest - seen) / contrast : seen;
}

inline auto imaging_film_frame::shown(const float4 color, const float3 held, const float3 changed) const -> float4 {
    const auto seen = [&](const float3 film) { return stage == imaging_film_stage_kind_camera ? metal::clamp(darkest - contrast * film, 0.0F, darkest) : film; };
    const float3 gain = metal::exp10(seen(held) - seen(changed));
    const float3 light = metal::max(color.rgb, color.a * metal::exp10(-darkest));
    return float4(light * gain - (light - color.rgb) * metal::min(gain, 1.0F), color.a);
}

inline auto imaging_film_span::level(const float frames) const -> float {
    const float since = frames - float(first) + 0.5F;
    const float inside = count > 0U ? metal::min(since, float(count) - since) : since;
    const bool endless = first == 0 && count == 0U && fade == 0.0F;
    return fade > 0.0F ? metal::saturate(inside / fade) : float(endless || inside >= 0.0F);
}

#endif
