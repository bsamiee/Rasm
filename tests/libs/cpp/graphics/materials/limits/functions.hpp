#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <span>

#include "graphics/shading/surfaces/properties.h"

namespace functions {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::uint32_t most_rounds = 12;

// --- [TYPES] ---------------------------------------------------------------------------

struct Surface {
    std::array<float, sizeof(metal_surface_properties) / sizeof(float)> lanes;
};

struct Octaves {
    float detail;
    float roughness;
    float lacunarity;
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

struct Board {
    std::uint32_t match;
    std::array<std::int32_t, 2> place;
    float feed;
    float kerf;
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

struct Loss {
    float mean;
    float variance;
};

struct Worn {
    float bared;
    float pierced;
    float below;
};

struct Crease {
    std::array<float, 2> from;
    std::array<float, 2> to;
    float angle = 0.0F;
    float taper = 0.0F;
    std::uint32_t crossing = 0U;
};

struct Folded_sheet {
    float height;
    std::array<float, 2> slope;
    std::array<float, 2> drawn;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rounds(std::uint32_t wanted) -> std::uint32_t;

auto rounds(float wanted) -> std::uint32_t;

auto octaves(Octaves spectrum) -> std::uint32_t;

auto octave_limit() -> std::uint32_t;

auto mixed(const Surface& first, const Surface& second, float share) -> Surface;

auto pressed(const Marks& marks, std::array<float, 2> at, float texel, float tile = 0.0F) -> Pressed;

auto stony(float cut, std::array<float, 2> at, float texel) -> float;

auto tilted(const Plane& plane, std::array<float, 2> slope) -> std::array<float, 3>;

auto sawn(const Board& board, std::array<float, 3> at) -> std::array<float, 3>;

auto damp_height(Wall wall, float years) -> float;

auto fading_dose(float lightfastness, float filtered) -> float;

auto folded(std::span<const Crease> creases, float relaxation, std::array<float, 2> at, float texel) -> Folded_sheet;

auto worn(std::span<const Loss> events, float thickness) -> Worn;

}
