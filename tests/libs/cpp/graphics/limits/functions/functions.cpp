#include <metal_stdlib>

#include "graphics/shading/noise.h"
#include "graphics/shading/surface_properties.h"

#include "functions.hpp"

namespace functions {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr auto counted = [](const uint, const uint held) { return held + 1U; };

}

auto rounds(const std::uint32_t wanted) -> std::uint32_t { return fold(Steps<most_rounds>(wanted), 0U, counted); }

auto rounds(const float wanted) -> std::uint32_t { return fold(Steps<most_rounds>(wanted), 0U, counted); }

auto octaves(const Octaves spectrum) -> std::uint32_t {
    return octave_fold(0U, metal_octaves_parameters{spectrum.detail, spectrum.roughness, spectrum.lacunarity}, [](const uint held, const auto) { return held + 1U; });
}

auto octave_limit() -> std::uint32_t { return metal_octaves_limit_count; }

auto dielectric() -> Surface { return __builtin_bit_cast(Surface, metal_surface_properties_dielectric); }

auto mixed(const Surface& first, const Surface& second, const float share) -> Surface {
    return __builtin_bit_cast(Surface, phase_mixed(__builtin_bit_cast(metal_surface_properties, first), __builtin_bit_cast(metal_surface_properties, second), share));
}

}
