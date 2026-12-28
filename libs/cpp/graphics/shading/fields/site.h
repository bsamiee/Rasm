#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/surfaces/location.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Field_site {
    float3 point;
    float3 dx;
    float3 dy;
    float time;
    float shutter;
    float3 period MEANING("Length after which its place repeats along each axis, 0 for never");

    explicit Field_site(const Surface_location at, const float now = 0.0F, const float open = 0.0F, const float3 whole = 0.0F)
        : point(at.point), dx(at.dx), dy(at.dy), time(now), shutter(open), period(whole) {}

    auto location() const -> Surface_location { return {point, dx, dy}; }
};

#endif
