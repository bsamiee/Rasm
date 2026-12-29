#pragma once

#include <array>
#include <cstdint>

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/surfaces/properties.h"

namespace functions {

// --- [TYPES] ---------------------------------------------------------------------------

struct Surface {
    std::array<float, sizeof(shading_surface_properties) / sizeof(float)> lanes;
};

struct Plane {
    std::array<float, 3> across;
    std::array<float, 3> down;
    std::array<float, 3> outward;
};

struct Wall {
    float thickness;
    float suction;
    float water_content;
    float evaporation;
};

struct Marks {
    float share;
    float easing;
    float stretch;
    float contrast;
    std::uint32_t halvings;
    float evenness;
};

struct Pressed {
    float depth;
    float steepness;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rounds(std::uint32_t wanted) -> std::uint32_t;

auto rounds(float wanted) -> std::uint32_t;

auto octaves(const shading_octaves& spectrum) -> std::uint32_t;

auto mixed(const Surface& first, const Surface& second, float share) -> Surface;

auto pressed(const Marks& marks, std::array<float, 2> at, float texel) -> Pressed;

auto stony(float cut, std::array<float, 2> at, float texel) -> float;

auto tilted(const Plane& plane, std::array<float, 2> slope) -> std::array<float, 3>;

auto damp_height(Wall wall, float years) -> float;

auto fading_dose(float lightfastness, float filtered) -> float;

}
