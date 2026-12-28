#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "inks.h"
#include "processes.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[host_name("imaging_ink_table")]] [[kernel]] void ink_table(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device uchar* const printing [[buffer(0)]]) {
    const device imaging_print_process& process = print_process(printing);
    const uint2 position = grid_position();
    const device imaging_print_plate& plate = print_plates(process)[metal::min(position.y, uint(imaging_plate_limit_count) - 1U)];
    const Ink_layer ink = ink_layer(plate.ink, plate.press.film);
    const float3 facing = flakes_reflectance(plate.ink.metal, 1.0F).color();
    const float3 edge = flakes_reflectance(plate.ink.metal, least_binder_cosine).color();
    const metal::array<float4, imaging_ink_table_width> columns{
        {ink.passed.shorter, ink.passed.longer, ink.reflected.shorter, ink.reflected.longer, float4(facing, solid_darkness(ink)), float4(edge, plate.ink.metal.roughness)}
    };
    output.write(columns[metal::min(position.x, uint(imaging_ink_table_width) - 1U)], position);
}

[[kernel]] void imaging_lamp_table(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const device uchar* const printing [[buffer(0)]], constant shading_viewing_lamp& lamp [[buffer(2)]]) {
    const device imaging_print_process& process = print_process(printing);

    struct Light {
        float3 seen;
        float3 white;
        float emitted;
        float2 luminance;
        float3 absorbed;
    };

    constexpr float judging = 5003.0F;
    const uint2 at = grid_position();
    const bool whole = at.y > process.count;
    const device imaging_ink* const ink = at.y > 0U ? &print_plates(process)[(at.y - 1U) % process.count].ink : nullptr;
    const auto integrated = [&] {
        constexpr uint rows = sizeof(shading_spectrum_observer_cie_1931.matching) / sizeof(packed_float3);
        const float start = shading_spectrum_observer_cie_1931.shortest;
        const float end = start + float(rows - 1U) * shading_spectrum_observer_cie_1931.interval;
        const bool sampled = lamp.emitter.spectrum == shading_lamp_spectrum_sampled;
        const shading_spectrum_samples range{sampled ? metal::min(start, lamp.emitter.sampled.shortest) : start, end, shading_spectral_most_wavelengths, 0.5F, 1.0F};
        const shading_spectrum_daylight measuring{ink != nullptr && ink->light > 0.0F ? ink->light : judging, 1.0F};
        const Light total = fold(Steps<shading_spectral_most_wavelengths / 4U>(range.bundles()), Light{}, [&](const uint bundle, const Light held) {
            const Spectral_sample sample = range(bundle);
            const float4 wave = sample.at.length;
            const float4 band = each_wavelength(sample.at, [&](const float length) { return shading_band_share(int(at.x), length); });
            const auto power = [&](const shading_spectrum_table spectrum) { return each_wavelength(sample.at, [&](const float length) { return shading_spectrum_power(spectrum, length); }); };
            const float4 visible = float4(wave >= start);
            const float4 hung = sample.width * lamp.emitter(sample.at);
            const float4 measured = sample.width * visible * measuring(sample.at);
            const float4 emission = ink != nullptr ? sample.width * power(ink->fluorescence.emission) : hung;
            const float4 excited = ink != nullptr ? band * metal::saturate(power(ink->fluorescence.excitation)) : float4(0.0F);
            const auto matching = shading_spectrum_observer_cie_1931(sample.at);
            const float3 white = matching * (visible * hung);
            return Light{
                held.seen + matching * (visible * emission * band),
                held.white + white,
                held.emitted + metal::dot(emission, float4(1.0F)),
                held.luminance + float2(white.y, (matching * measured).y),
                held.absorbed + float3(metal::dot(excited, hung), metal::dot(excited, measured), metal::dot(excited, hung * wave))
            };
        });
        const metal::float3x3 seen_rgb = transform(shading_color_gamut_rec709.from_xyz);
        const metal::float3x3 adapting = white_conversion(seen_rgb * safe_div(total.white, float3(total.luminance.x)), float3(1.0F), lamp.adaptation);
        const float3 color = seen_rgb * safe_div(total.seen, float3(ink != nullptr ? total.emitted : total.luminance.x));
        const float3 given = ink != nullptr ? ink->fluorescence.efficiency * safe_div(total.absorbed, total.luminance.xyx) : float3(0.0F);
        return whole ? float4(given.x, given.z, 0.0F, 0.0F) : float4(adapting * color, given.x - given.y);
    };
    output.write(ink == nullptr || ink->fluorescence.efficiency > 0.0F ? integrated() : float4(0.0F), at);
}
