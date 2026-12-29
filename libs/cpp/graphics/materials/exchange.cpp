#include <array>
#include <cstddef>

#include "bake.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/surfaces/properties.h"

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

auto material_lamp_response(float temperature, std::size_t count, const float* bodies, float* gains, float* colors) noexcept -> void {
    shading_lamp_response(temperature, count, bodies, gains, colors);
}

auto material_daylight_read(const shading_surface_properties* surface) noexcept -> packed_float3 {
    const auto color = surface->fluorescence;
    const auto band = surface->fluorescence_band;
    const std::array body{color.x, color.y, color.z, color.w, band.x, band.y};
    std::array<float, 3> gain{};
    shading_lamp_response(0.0F, 1UZ, body.data(), gain.data(), nullptr);
    const float absorbed = gain[0] + gain[1] + gain[2];
    return {.x = color.x * absorbed, .y = color.y * absorbed, .z = color.z * absorbed};
}

#pragma clang assume_nonnull end
