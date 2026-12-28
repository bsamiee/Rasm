#include <metal_stdlib>

#include "graphics/shading/color/perceptual.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "inks.h"
#include "plates.h"
#include "processes.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Spectrum>
inline auto spectral_power(const Spectrum& spectrum, const Wavelengths at) -> float4 {
    constexpr uint samples = sizeof(spectrum.values) / sizeof(float);
    const bool4 within = at.length >= spectrum.shortest && at.length <= spectrum.shortest + float(samples - 1U) * spectrum.interval;
    return spectrum.interval > 0.0F ? metal::select(float4(0.0F), metal::max(spectrum(at), 0.0F), within) : float4(0.0F);
}

inline auto band_share(const uint band, const float4 wave) -> float4 {
    const auto center = [](const uint index) { return band_centers[index / 4U][index % 4U]; };
    const float middle = center(band);
    const float4 lower = band == 0U ? float4(1.0F) : metal::saturate((wave - center(band - 1U)) / (middle - center(band - 1U)));
    const float4 upper = band + 1U == uint(metal_spectral_bands) ? float4(1.0F) : metal::saturate((center(band + 1U) - wave) / (center(band + 1U) - middle));
    return lower * upper;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_ink_table(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device Print_process& process [[buffer(0)]]) {
    const uint2 position = grid_position();
    const device Print_plate& plate = print_plates(process)[metal::min(position.y, uint(plate_limit_count) - 1U)];
    const Ink_layer ink = ink_layer(plate.ink, plate.press.film);
    const float3 facing = flakes_reflectance(plate.ink.metal, 1.0F).color();
    const float3 edge = flakes_reflectance(plate.ink.metal, least_binder_cosine).color();
    const metal::array<float4, ink_table_width> columns{
        {ink.passed.shorter, ink.passed.longer, ink.reflected.shorter, ink.reflected.longer, float4(facing, solid_darkness(ink)), float4(edge, plate.ink.metal.roughness)}
    };
    output.write(columns[metal::min(position.x, uint(ink_table_width) - 1U)], position);
}

[[kernel]] void imaging_lamp_table(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device Print_process& process [[buffer(0)]], constant Viewing_lamp& lamp [[buffer(2)]]) {
    struct Light {
        float3 seen;
        float3 white;
        float emitted;
        float2 luminance;
        float2 absorbed;
    };

    constexpr float judging = 5003.0F;
    const uint2 at = grid_position();
    const device Print_ink* const ink = at.y > 0U ? &print_plates(process)[at.y - 1U].ink : nullptr;
    const auto integrated = [&] {
        constexpr uint rows = sizeof(cie_1931_observer.matching) / sizeof(packed_float3);
        const float start = cie_1931_observer.shortest;
        const float end = start + float(rows - 1U) * cie_1931_observer.interval;
        const bool stated = lamp.power.interval > 0.0F;
        const metal_spectral_quadrature range{stated ? metal::min(start, lamp.power.shortest) : start, end, metal_spectral_most_wavelengths, 0.5F, 1.0F};
        const metal_daylight measuring{ink != nullptr && ink->light > 0.0F ? ink->light : judging, 1.0F};
        const Light total = fold(Steps<metal_spectral_most_wavelengths / 4U>(range.bundles()), Light{}, [&](const uint bundle, const Light held) {
            const Spectral_sample sample = range(bundle);
            const float4 wave = sample.at.length;
            const float4 band = band_share(at.x, wave);
            const float4 visible = float4(wave >= start);
            const float4 hung = sample.width * (stated ? spectral_power(lamp.power, sample.at) : illuminant_d65(sample.at));
            const float4 measured = sample.width * visible * measuring(sample.at);
            const float4 emission = ink != nullptr ? sample.width * spectral_power(ink->fluorescence.emission, sample.at) : hung;
            const float4 excited = ink != nullptr ? band * metal::saturate(spectral_power(ink->fluorescence.excitation, sample.at)) : float4(0.0F);
            const auto matching = cie_1931_observer(sample.at);
            const float3 white = matching * (visible * hung);
            return Light{
                held.seen + matching * (visible * emission * band),
                held.white + white,
                held.emitted + metal::dot(emission, float4(1.0F)),
                held.luminance + float2(white.y, (matching * measured).y),
                held.absorbed + float2(metal::dot(excited, hung), metal::dot(excited, measured))
            };
        });
        const metal::float3x3 seen_rgb = transform(rec709_gamut.from_xyz);
        const float3 cones = metal::max(rgb_to_lms * (seen_rgb * safe_div(total.white, float3(total.luminance.x))), FLT_EPSILON);
        const float3 adapted = metal::mix(float3(1.0F), 1.0F / cones, lamp.adaptation);
        const float3 color = seen_rgb * safe_div(total.seen, float3(ink != nullptr ? total.emitted : total.luminance.x));
        const float2 absorbed = safe_div(total.absorbed, total.luminance);
        return float4(lms_to_rgb * (adapted * (rgb_to_lms * color)), ink != nullptr ? ink->fluorescence.efficiency * (absorbed.x - absorbed.y) : 0.0F);
    };
    output.write(ink == nullptr || ink->fluorescence.efficiency > 0.0F ? integrated() : float4(0.0F), at);
}
