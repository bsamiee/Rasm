#include "functions.hxx"

#include <metal_stdlib>

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/weathering/damp.h"
#include "graphics/materials/weathering/fading.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/surfaces/lit_surface.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

namespace functions {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t most_rounds = 12;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto counted = [](const uint, const uint held) { return held + 1U; };

auto location(const std::array<float, 2> at, const float texel) -> Surface_location { return {float3(at[0], at[1], 0.0F), float3(texel, 0.0F, 0.0F), float3(0.0F, texel, 0.0F), 1.0F}; }

}

auto rounds(const std::uint32_t wanted) -> std::uint32_t { return fold(Steps<most_rounds>(wanted), 0U, counted); }

auto rounds(const float wanted) -> std::uint32_t { return fold(Steps<most_rounds>(wanted), 0U, counted); }

auto octaves(const shading_octaves& spectrum) -> std::uint32_t {
    return octave_fold(0U, spectrum, [](const uint held, const auto) { return held + 1U; });
}

auto mixed(const shading_surface_properties& first, const shading_surface_properties& second, const float share) -> shading_surface_properties { return phase_mixed(first, second, share); }

auto pressed(const material_marks& marks, const std::array<float, 2> at, const float texel) -> Pressed {
    const Dual<2> rise = marks.landed(location(at, texel)).rise;
    return {.depth = -rise.value, .steepness = (metal::length_squared(rise.slope) + rise.slope_variance()) / (texel * texel)};
}

auto stony(const float cut, const std::array<float, 2> at, const float texel) -> float {
    const std::array<material_sieve, 2> sieves{{{1.0F, 1.0F}, {0.7F, 0.0F}}};
    const material_packing sown{
        .grading = {.sieves = {.first = sieves.data(), .count = static_cast<std::uint32_t>(sieves.size())}},
        .shape = {.flatness = 1.0F, .elongation = 1.0F, .roundness = 1.0F},
        .volume = 0.1F,
        .seed = 7U
    };
    const Particle_exposure sawn{.settings = {.cut = cut}};
    return sown.met(sawn.settings.section(location(at, texel)), sawn).occupied_share().value;
}

auto tilted(const Plane& plane, const std::array<float, 2> slope) -> std::array<float, 3> {
    const auto vector = [](const std::array<float, 3>& held) { return float3(held[0], held[1], held[2]); };
    const float3 normal = graphics::shading::Tangent_plane{vector(plane.across), vector(plane.down), vector(plane.outward)}.tilted(float2(slope[0], slope[1]));
    return {normal.x, normal.y, normal.z};
}

auto damp_height(const material_capillary_rise& wall, const float years) -> float { return material_capillary_height(wall, years, 0.0F, 0.0F); }

auto fading_dose(const float lightfastness, const float filtered) -> float { return material_fading_dose(lightfastness, filtered); }

}
