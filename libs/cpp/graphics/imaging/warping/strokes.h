#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { warp_most_strokes = 65536, warp_most_dabs = 64 };

enum { warp_constant_freezing = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__
struct Warp_brushed {
    float2 at;
    float2 way;
    float kept;
};
#endif

typedef struct SUBJECT(form) Warp_stroke {
    packed_float2 center MEANING("Middle of the way the brush went, as shares of the width and height");
    packed_float2 travel MEANING("Way the brush went while it pressed, in short sides");
    float radius PARAMETER(parameter_unit_short_side, 0.0F, 100.0F, "Radius of the brush in short sides") USUAL(0.01F, 0.5F);
    float pressure PARAMETER(parameter_unit_one, -16.0F, 16.0F, "Doublings by which the middle shrinks above 0 and grows below") USUAL(-1.0F, 1.0F);
    float turn PARAMETER(parameter_unit_radian, -1000.0F, 1000.0F, "Turn of the middle");
    float falloff PARAMETER(parameter_unit_one, 0.0F, 100.0F, "How early the brush softens toward its rim, 0 for a hard one") USUAL(1.0F, 4.0F);
    float restored PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the strokes before it that the brush undoes");
    float frozen PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share by which what it touches stands still under the strokes after it, below 0 to let it go again");
    float resting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its way over which it leaves the picture in place. 0 pushes, 1 turns, grows, restores or freezes along a way");
    uint32_t reserved;

#ifdef __METAL_VERSION__
    auto weight(float2 offset) const -> float;
    auto covered(float2 place, float2 shape) const -> float;
    auto dabs() const -> uint;
    auto moved(float2 place, float2 shape, float bare) const -> float2;
    auto undone(Warp_brushed held, float2 shape, float bare) const -> Warp_brushed;
    auto stilled(float held, float2 place, float2 shape) const -> float;
#endif
} Warp_stroke;

typedef struct Warp_box {
    packed_float2 low;
    packed_float2 high;
} Warp_box;

typedef struct SUBJECT(form) Warp_brushwork {
    uint32_t width MEANING("Pixels of the picture the plane lies over, 0 for those of the plane");
    uint32_t height;
    uint32_t count PARAMETER(parameter_unit_one, 0, warp_most_strokes, "Strokes laid over the plane, the oldest first");
    float kept PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the earlier plane that stays under the strokes, 0 to begin again");
} Warp_brushwork;

static_assert(sizeof(Warp_stroke) == 48U && alignof(Warp_stroke) == 4U && __builtin_offsetof(Warp_stroke, frozen) == 36U);
static_assert(sizeof(Warp_box) == 16U && sizeof(Warp_brushwork) == 16U && alignof(Warp_brushwork) == 4U);

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(closed))) warp_strokes_role : uint32_t {
    warp_strokes_role_earlier MEANING("Offsets the strokes are laid over"),
    warp_strokes_role_shield MEANING("Picture of what stands still from the start, 1 where nothing moves it"),
    warp_strokes_role_offsets MEANING("Ways to move in short sides, right and down, as a picture map reads them"),
    warp_strokes_role_frozen MEANING("What stands still after the last stroke, the shield of the strokes to come")
} warp_strokes_role;

typedef struct Warp_brushing {
    Warp_brushwork work;
    const Warp_stroke* _Nullable strokes;
} Warp_brushing;

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline packed_float2 warp_stroke_farthest(const Warp_stroke stroke) {
    const float bent = __builtin_fabsf(stroke.pressure) + __builtin_fabsf(stroke.turn);
    const float around = stroke.radius * (bent < 2.5F ? bent : 2.5F);
    const float carried = 1.0F - stroke.resting;
    const packed_float2 farthest = {around + carried * __builtin_fabsf(stroke.travel.x), around + carried * __builtin_fabsf(stroke.travel.y)};
    return farthest;
}

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Passes that lay strokes over a plane of offsets, whose size the request states. A stroke that freezes holds against every stroke after it") size_t imaging_warp_strokes_plan(
    const Warp_brushing* _Nonnull brushing, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Texels along a short side by which a plane holds the finest brush, at most as many as the picture has. A print and its preview then read one "
                         "plane") float
imaging_warp_strokes_detail(const Warp_brushing* _Nonnull brushing);

[[gnu::nothrow]] MEANING("Farthest the strokes move a point of a part of the picture, in short sides right and down, as a picture map states it. The part is in pixels") packed_float2
imaging_warp_strokes_farthest(const Warp_brushing* _Nonnull brushing, Warp_box part);

#ifdef __cplusplus
}
#endif

#else

// --- [BRUSHES]

inline auto Warp_stroke::weight(const float2 offset) const -> float {
    const float inside = 1.0F - safe_div(metal::length_squared(offset), radius * radius, 1.0F);
    return inside > 0.0F ? metal::powr(inside, falloff) : 0.0F;
}

inline auto Warp_stroke::covered(const float2 place, const float2 shape) const -> float {
    const float2 half_way = 0.5F * float2(travel);
    return weight(segment_offset(place - float2(center) * shape, -half_way, half_way));
}

inline auto Warp_stroke::dabs() const -> uint {
    const float steepest = 4.0F * metal::sqrt(metal::max(falloff, 1.0F)) * safe_div(metal::length(float2(travel)), radius);
    return Steps<uint(warp_most_dabs)>(metal::ceil(metal::max3(steepest, 2.0F * metal::abs(pressure), 1.0F))).count;
}

inline auto Warp_stroke::moved(const float2 place, const float2 shape, const float bare) const -> float2 {
    const float2 start = place - float2(center) * shape;
    const float2 way = float2(travel);
    const Steps<uint(warp_most_dabs)> steps(dabs());
    const float2 ended = fold(steps, start, [&](const uint index, const float2 held) {
        const float2 middle = way * (0.5F - (float(index) + 0.5F) / float(steps.count));
        const float2 radial = held - middle;
        const float share = bare * weight(radial) / float(steps.count);
        const auto dabbed = [&] { return middle + rotation(-turn * share) * radial * metal::exp2(pressure * share) - (share * (1.0F - resting)) * way; };
        return share > 0.0F ? dabbed() : held;
    });
    return ended - start;
}

// --- [HISTORY]

inline auto Warp_stroke::undone(const Warp_brushed held, const float2 shape, const float bare) const -> Warp_brushed {
    const float touched = bare * covered(held.at, shape);
    const float2 step = touched > 0.0F ? moved(held.at, shape, bare) : float2(0.0F);
    return {held.at + step, held.way + held.kept * step, held.kept * (1.0F - touched * metal::saturate(restored))};
}

inline auto Warp_stroke::stilled(const float held, const float2 place, const float2 shape) const -> float {
    return frozen != 0.0F ? metal::mix(held, float(frozen > 0.0F), metal::min(metal::abs(frozen), 1.0F) * covered(place, shape)) : held;
}

#endif
