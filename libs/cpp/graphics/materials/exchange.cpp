#include "exchange.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <span>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/surfaces/properties.h"

#include "bake.h"
#include "library.h"
#include "texel.h"

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

auto material_texel_value(const material_texel* texel, material_property property, packed_float4* value) noexcept -> void {
    const auto bytes = std::as_bytes(data::outcomes::borrowed(texel, 1UZ));
    *value = derived_value(
        [&](std::uint32_t named) {
            packed_float4 held{};
            const auto start = std::min(named * sizeof(float), bytes.size());
            const auto width = std::min(material_property_lanes(named) * sizeof(float), bytes.size() - start);
            std::ranges::copy(bytes.subspan(start, width), std::as_writable_bytes(std::span{&held, 1UZ}).begin());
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

auto material_layers_fold(material_texel* _Nullable texels, std::size_t count, packed_float4 taken, bool joined) noexcept -> void {
    std::ranges::for_each(data::outcomes::borrowed(texels, count), [=](material_texel& texel) {
        const auto weighed = [](float share) static { return simd_float4{1.0F, 1.0F, 1.0F, share}; };
        auto folded = texel.surface;
        folded.coat *= weighed(taken.x);
        folded.subsurface *= weighed(taken.y);
        folded.transmission *= weighed(taken.z);
        folded.fluorescence *= weighed(taken.w);
        texel = material_layers_taken(texel, folded, joined, folded.fluorescence.w > 0.0F ? material_daylight_read(&folded) : packed_float3{});
    });
}

#pragma clang assume_nonnull end
