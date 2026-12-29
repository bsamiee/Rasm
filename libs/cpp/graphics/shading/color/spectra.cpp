#include "spectra.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "spaces.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto matching_at(float wavelength) -> simd_float3 {
    const auto& [shortest, interval, rows] = shading_spectrum_observer_cie_1931;
    const auto curves = std::span{rows};
    const auto place = shading_table_place(wavelength, shortest, interval, static_cast<float>(curves.size() - 1UZ));
    const auto row = std::min(static_cast<std::size_t>(place), curves.size() - 2UZ);
    const auto matching = shading_between(curves[row], curves[row + 1UZ], place - static_cast<float>(row));
    return {matching.x, matching.y, matching.z};
}

auto band_folded(float wavelength, auto init, auto&& step) {
    constexpr std::int32_t last = shading_spectral_bands - 1;
    const float place = shading_table_place(wavelength, shading_band_places.x, shading_band_places.y, static_cast<float>(last));
    const std::int32_t row = std::min(static_cast<std::int32_t>(place), last - 1);
    const packed_float4 s = shading_curve_shares(place - static_cast<float>(row));
    const auto tap = [](std::int32_t at, float share) static { return std::pair{static_cast<std::size_t>(at), share}; };
    return std::ranges::fold_left(std::array{tap(std::max(row - 1, 0), s.x), tap(row, s.y), tap(row + 1, s.z), tap(std::min(row + 2, last), s.w)}, std::move(init), step);
}

}

auto shading_lamp_rendering(shading_lamp lamp) noexcept -> shading_lamp_colors {
    constexpr std::uint32_t steps = shading_spectral_most_wavelengths;
    const auto end = [](const auto& table, std::size_t count) static { return table.shortest + table.interval * static_cast<float>(count - 1UZ); };
    const bool sampled = lamp.spectrum == shading_lamp_spectrum_sampled;
    const float first = sampled ? std::max(shading_spectrum_observer_cie_1931.shortest, lamp.sampled.shortest) : shading_spectrum_observer_cie_1931.shortest;
    const float longest = end(shading_spectrum_observer_cie_1931, std::size(shading_spectrum_observer_cie_1931.matching));
    const float last = sampled ? std::min(longest, end(lamp.sampled, std::size(lamp.sampled.values))) : longest;
    const float width = std::max(last - first, 0.0F) / static_cast<float>(steps);
    const bool day = lamp.spectrum == shading_lamp_spectrum_color || lamp.spectrum == shading_lamp_spectrum_daylight;
    const packed_float3 weights = day ? shading_daylight_weights(lamp.spectrum == shading_lamp_spectrum_color ? shading_spectrum_daylight_d65.temperature : lamp.temperature) : packed_float3{};
    const auto light = std::ranges::fold_left(std::views::indices(steps), std::array<simd_float3, shading_spectral_bands>{}, [&](auto sum, std::uint32_t step) {
        const float wavelength = first + width * (static_cast<float>(step) + 0.5F);
        const simd_float3 emitted = matching_at(wavelength) * (day ? shading_daylight_at(weights, wavelength) : shading_lamp_power(lamp, wavelength));
        return band_folded(wavelength, sum, [&](auto held, auto tap) {
            held[tap.first] += emitted * tap.second;
            return held;
        });
    });
    const float luminance = std::ranges::fold_left(light, simd_float3{}, std::plus{}).y;
    const float level = luminance > 0.0F ? 1.0F / luminance : 0.0F;
    const auto shown = [&](const auto reading) {
        const simd_float3 seen = std::ranges::fold_left(std::views::indices(light.size()), simd_float3{}, [&](const simd_float3 sum, std::size_t band) { return sum + light[band] * reading(band); });
        return shading_transformed(shading_color_gamut_rec709.from_xyz, packed_float3{.x = level * seen.x, .y = level * seen.y, .z = level * seen.z});
    };
    const auto colored = [&](float packed_float3::* primary) { return shown([primary](std::size_t band) { return std::span{shading_band_colors}[band].*primary; }); };
    const auto black = [&](std::size_t index) { return shown([index](std::size_t band) { return std::span{shading_band_blacks}[band][index]; }); };
    return {.color = {.c0 = colored(&packed_float3::x), .c1 = colored(&packed_float3::y), .c2 = colored(&packed_float3::z)}, .black = {black(0UZ), black(1UZ), black(2UZ), black(3UZ)}};
}

auto shading_lamp_viewed(shading_viewing_lamp viewing) noexcept -> shading_lamp_colors {
    const auto [color, black] = shading_lamp_rendering(viewing.emitter);
    const auto stimulus = [](const packed_float3 shown) static { return shading_transformed(shading_color_gamut_rec709.to_xyz, shown); };
    const auto white = stimulus({.x = color.c0.x + color.c1.x + color.c2.x, .y = color.c0.y + color.c1.y + color.c2.y, .z = color.c0.z + color.c1.z + color.c2.z});
    const packed_float3x3 moved = shading_composed(
        shading_color_gamut_rec709.from_xyz, shading_composed(shading_white_matrix(white, stimulus({.x = 1.0F, .y = 1.0F, .z = 1.0F}), viewing.adaptation), shading_color_gamut_rec709.to_xyz));
    const auto seen = [&](const packed_float3 shown) { return shading_transformed(moved, shown); };
    return {.color = {.c0 = seen(color.c0), .c1 = seen(color.c1), .c2 = seen(color.c2)}, .black = {seen(black[0]), seen(black[1]), seen(black[2]), seen(black[3])}};
}

// --- [FLUORESCENCE]

auto shading_lamp_response(float temperature, std::size_t count, const float* _Nonnull bodies, float* _Nonnull gains, float* _Nullable colors) noexcept -> void {
    using data::outcomes::borrowed;
    const shading_lamp lamp{.spectrum = temperature > 0.0F ? shading_lamp_spectrum_thermal : shading_lamp_spectrum_color, .temperature = temperature};
    std::ranges::for_each(borrowed(colors), [&](float&) {
        const auto columns = std::bit_cast<std::array<float, sizeof(shading_lamp_colors) / sizeof(float)>>(shading_lamp_rendering(lamp));
        std::ranges::copy(columns, borrowed(colors, columns.size()).begin());
    });
    const packed_float3 d65 = temperature > 0.0F ? packed_float3{} : shading_daylight_weights(shading_spectrum_daylight_d65.temperature);
    const auto emitter = [&](float wavelength) { return temperature > 0.0F ? shading_thermal_power(temperature, wavelength) : shading_daylight_at(d65, wavelength); };
    const auto& [shortest, longest, steps, offset, _] = shading_spectrum_samples_visible;
    const float step = (longest - shortest) / static_cast<float>(steps);
    const float level = temperature > 0.0F ? std::ranges::fold_left(std::views::indices(steps),
                                                 0.0F,
                                                 [&](float sum, std::uint32_t index) {
                                                     const float wavelength = shortest + step * (static_cast<float>(index) + offset);
                                                     return sum + step * matching_at(wavelength).y * emitter(wavelength);
                                                 })
                                           : 1.0F;
    const simd_float3 weights = simd_float3{shading_color_gamut_rec709.to_xyz.c0.y, shading_color_gamut_rec709.to_xyz.c1.y, shading_color_gamut_rec709.to_xyz.c2.y} / (level > 0.0F ? level : 1.0F);
    const auto power = [&](float wavelength) {
        const float energy = emitter(wavelength);
        return temperature > 0.0F ? energy * weights : energy * shading_luminous_efficacy * band_folded(wavelength, simd_float3{}, [](simd_float3 sum, auto tap) static {
            const auto color = std::span{shading_band_colors}[tap.first];
            return sum + simd_float3{color.x, color.y, color.z} * tap.second;
        });
    };
    const auto spectrum = [&](simd_float4 at) { return std::array{power(at.x), power(at.y), power(at.z), power(at.w)}; };
    const auto source = borrowed(bodies, count * 6UZ);
    const auto output = borrowed(gains, count * 3UZ);
    std::ranges::for_each(std::views::indices(count), [&](std::size_t index) {
        const auto row = source.subspan(index * 6UZ, 6UZ);
        const shading_fluorescence body{.color = {.x = row[0], .y = row[1], .z = row[2]}, .yield = row[3], .center = row[4], .width = row[5] / std::sqrt(8.0F * std::numbers::ln2_v<float>)};
        const auto gain = body.yield > 0.0F ? shading_fluorescence_gain<simd_float4>(body, spectrum) : simd_float3{};
        std::ranges::copy(std::array{gain.x, gain.y, gain.z}, output.subspan(index * 3UZ, 3UZ).begin());
    });
}
