#include "spectra.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <ranges>
#include <span>

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Received {
    simd_float3 light;
    std::size_t band;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto received(const lamp_emitter& lamp) {
    constexpr auto steps = 256U;
    constexpr auto curves = std::span{cie_1931_observer.matching};
    constexpr auto rows = curves.size();
    const auto end = [](const auto& table, std::size_t count) static { return table.shortest + table.interval * static_cast<float>(count - 1UZ); };
    const bool sampled = lamp.spectrum == lamp_spectrum_sampled;
    const float first = sampled ? std::max(cie_1931_observer.shortest, lamp.sampled.shortest) : cie_1931_observer.shortest;
    const float last = sampled ? std::min(end(cie_1931_observer, rows), end(lamp.sampled, std::size(lamp.sampled.values))) : end(cie_1931_observer, rows);
    const float width = std::max(last - first, 0.0F) / static_cast<float>(steps);
    return std::views::indices(steps) | std::views::transform([=](std::uint32_t step) {
        const float wavelength = first + width * (static_cast<float>(step) + 0.5F);
        const float place = shading_table_place(wavelength, cie_1931_observer.shortest, cie_1931_observer.interval, static_cast<float>(rows - 1UZ));
        const auto row = std::min(static_cast<std::size_t>(place), rows - 2UZ);
        const auto matching = shading_between(curves[row], curves[row + 1UZ], place - static_cast<float>(row));
        return Received{
            .light = simd_float3{matching.x, matching.y, matching.z} * shading_lamp_power(lamp, wavelength),
            .band = static_cast<std::size_t>(std::ranges::distance(std::begin(band_edges), std::ranges::upper_bound(band_edges, wavelength)))
        };
    });
}

}

auto shading_lamp_rendering(lamp_emitter lamp) noexcept -> lamp_rendering {
    const auto samples = received(lamp);
    const auto gathered = [&](const auto share) {
        return std::ranges::fold_left(samples, simd_float3{}, [&](const simd_float3 sum, const Received& sample) { return sum + sample.light * share(sample.band); });
    };
    const float luminance = gathered([](std::size_t) static { return 1.0F; }).y;
    const auto shown = [&](const auto share) {
        const simd_float3 light = gathered(share) * (luminance > 0.0F ? 1.0F / luminance : 0.0F);
        return shading_transformed(rec709_gamut.from_xyz, packed_float3{.x = light.x, .y = light.y, .z = light.z});
    };
    const auto colored = [&](float packed_float3::* primary) { return shown([primary](std::size_t band) { return std::span{band_colors}[band].*primary; }); };
#pragma clang unsafe_buffer_usage begin
    const auto black = [&](std::size_t index) { return shown([index](std::size_t band) { return band_blacks[band][index]; }); };
#pragma clang unsafe_buffer_usage end
    return {.color = {.c0 = colored(&packed_float3::x), .c1 = colored(&packed_float3::y), .c2 = colored(&packed_float3::z)}, .black = {black(0UZ), black(1UZ), black(2UZ), black(3UZ)}};
}

auto shading_lamp_viewed(Viewing_lamp viewing) noexcept -> lamp_rendering {
    const auto [color, black] = shading_lamp_rendering(viewing.emitter);
    const auto stimulus = [](const packed_float3 shown) static { return shading_transformed(rec709_gamut.to_xyz, shown); };
    const auto white = stimulus({.x = color.c0.x + color.c1.x + color.c2.x, .y = color.c0.y + color.c1.y + color.c2.y, .z = color.c0.z + color.c1.z + color.c2.z});
    const auto day = stimulus({.x = 1.0F, .y = 1.0F, .z = 1.0F});
    const auto seen = [&](const packed_float3 shown) { return shading_transformed(rec709_gamut.from_xyz, shading_white_converted(stimulus(shown), white, day, viewing.adaptation)); };
    return {.color = {.c0 = seen(color.c0), .c1 = seen(color.c1), .c2 = seen(color.c2)}, .black = {seen(black[0]), seen(black[1]), seen(black[2]), seen(black[3])}};
}
