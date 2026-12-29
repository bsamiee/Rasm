#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <span>

#include "bake.h"
#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/surfaces/properties.h"
#include "library.h"
#include "texel.h"

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

auto material_texel_value(const material_texel* texel, material_property property, packed_float4* value) noexcept -> void {
    const auto bytes = std::as_bytes(data::outcomes::borrowed(texel, 1UZ));
    *value = derived_value(
        [&](std::uint32_t named) {
            packed_float4 held{};
            const auto start = named * sizeof(float);
            const auto width = material_property_lanes(named) * sizeof(float);
            std::ranges::copy(bytes.subspan(std::min(start, bytes.size()), width), std::as_writable_bytes(std::span{&held, 1UZ}).begin());
            return held;
        },
        property);
}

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
