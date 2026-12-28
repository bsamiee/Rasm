#include "functions.hpp"

#include <metal_stdlib>

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/surfaces/lit_surface.h"
#include "graphics/shading/surfaces/properties.h"

namespace functions {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr auto counted = [](const uint, const uint held) { return held + 1U; };

}

auto rounds(const std::uint32_t wanted) -> std::uint32_t { return fold(Steps<most_rounds>(wanted), 0U, counted); }

auto rounds(const float wanted) -> std::uint32_t { return fold(Steps<most_rounds>(wanted), 0U, counted); }

auto octaves(const Octaves spectrum) -> std::uint32_t {
    return octave_fold(
        0U, metal_octaves_parameters{.detail = spectrum.detail, .roughness = spectrum.roughness, .lacunarity = spectrum.lacunarity}, [](const uint held, const auto) { return held + 1U; });
}

auto octave_limit() -> std::uint32_t { return metal_octaves_limit_count; }

auto mixed(const Surface& first, const Surface& second, const float share) -> Surface {
    return __builtin_bit_cast(Surface, phase_mixed(__builtin_bit_cast(metal_surface_properties, first), __builtin_bit_cast(metal_surface_properties, second), share));
}

auto tilted(const Plane& plane, const std::array<float, 2> slope) -> std::array<float, 3> {
    const auto vector = [](const std::array<float, 3>& held) { return float3(held[0], held[1], held[2]); };
    const float3 normal = shading::Tangent_plane{vector(plane.across), vector(plane.down), vector(plane.outward)}.tilted(float2(slope[0], slope[1]));
    return {normal.x, normal.y, normal.z};
}

}
