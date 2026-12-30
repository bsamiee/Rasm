#pragma once

#include <array>
#include <cstdint>

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/weathering/damp.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/surfaces/properties.h"

namespace functions {

// --- [TYPES] ---------------------------------------------------------------------------

struct Plane {
    std::array<float, 3> across;
    std::array<float, 3> down;
    std::array<float, 3> outward;
};

struct Pressed {
    float depth;
    float steepness;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rounds(std::uint32_t wanted) -> std::uint32_t;

auto rounds(float wanted) -> std::uint32_t;

auto octaves(const shading_octaves& spectrum) -> std::uint32_t;

auto mixed(const shading_surface_properties& first, const shading_surface_properties& second, float share) -> shading_surface_properties;

auto pressed(const material_marks& marks, std::array<float, 2> at, float texel) -> Pressed;

auto stony(float cut, std::array<float, 2> at, float texel) -> float;

auto tilted(const Plane& plane, std::array<float, 2> slope) -> std::array<float, 3>;

auto damp_height(const material_capillary_rise& wall, float years) -> float;

auto fading_dose(float lightfastness, float filtered) -> float;

}
