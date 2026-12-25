#pragma once

#include <array>
#include <cstddef>
#include <cstdint>

namespace functions {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::uint32_t most_rounds = 12;

// --- [TYPES] ---------------------------------------------------------------------------

struct Surface {
    std::array<float, 68> lanes;
};

struct Octaves {
    float detail;
    float roughness;
    float lacunarity;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rounds(std::uint32_t wanted) -> std::uint32_t;

auto rounds(float wanted) -> std::uint32_t;

auto octaves(Octaves spectrum) -> std::uint32_t;

auto octave_limit() -> std::uint32_t;

auto dielectric() -> Surface;

auto mixed(const Surface& first, const Surface& second, float share) -> Surface;

}
