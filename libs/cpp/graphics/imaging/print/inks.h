#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_plate_limit : uint32_t {
    imaging_plate_limit_count MEANING("Most plates of one job, as many colorants as one DeviceN separation holds") = 32U
} imaging_plate_limit;

typedef enum __attribute__((enum_extensibility(closed))) imaging_ink_table : uint32_t {
    imaging_ink_table_passed MEANING("Light one crossing of a full film passes, two columns of four bands") = 0U,
    imaging_ink_table_reflected MEANING("Light a full film turns back, two columns of four bands") = 2U,
    imaging_ink_table_facing MEANING("Color of flakes and foil seen head on, then the darkness of a solid") = 4U,
    imaging_ink_table_edge MEANING("Color of them seen along the sheet, then their roughness") = 5U,
    imaging_ink_table_width = 6U
} imaging_ink_table;

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) imaging_ink_measurement_flags : uint32_t {
    imaging_ink_measurement_flags_none MEANING("Every value fitted or chosen by eye") = 0U,
    imaging_ink_measurement_flags_reflectance = 1U << 0U,
    imaging_ink_measurement_flags_film MEANING("Thickness of the film whose reflectance was measured") = 1U << 1U,
    imaging_ink_measurement_flags_scattering = 1U << 2U,
    imaging_ink_measurement_flags_excitation = 1U << 3U,
    imaging_ink_measurement_flags_emission = 1U << 4U,
    imaging_ink_measurement_flags_metal = 1U << 5U
} imaging_ink_measurement_flags;

typedef struct SUBJECT(light) imaging_ink_fluorescence {
    shading_spectrum_table excitation MEANING("Share of incident energy absorbed by the fluorescent pigment at each wavelength");
    shading_spectrum_table emission MEANING("Relative energy emitted at each wavelength after excitation");
    float efficiency PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the absorbed energy emitted toward the viewing side by a full film");
} imaging_ink_fluorescence;

typedef struct SUBJECT(light) imaging_ink_metal {
    packed_float3 facing REFLECTANCE("Color of the flakes, leaf or foil seen head on");
    packed_float3 edge REFLECTANCE("Color of them seen along the sheet");
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a full film that flakes, leaf or foil cover, 0 for an ink without them");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Scatter of the flakes from the sheet, low for foil and high for a gold ink");
    float titania PARAMETER(parameter_unit_micrometer, 0.0F, 0.5F, "Titania on clear mica flakes, whose interference gives a pearl ink its color in place of the two above. 0 for metal")
        USUAL(0.04F, 0.16F);
} imaging_ink_metal;

typedef struct SUBJECT(color) imaging_ink {
    shading_spectrum_table printed MEANING("Reflectance of one full film as measured, with any light it gives off, or of the opaque ink where no sheet is given");
    shading_spectrum_table sheet MEANING("Reflectance of the bare sheet under that film, left out for an opaque ink");
    packed_float3 density PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Optical density added to the measured film in red, green and blue light, below 0 for a paler print");
    float scattering PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e+6F, "Light turned back per meter of dry ink, low for clear inks and high for covering ones") USUAL(5.0e+3F, 1.5e+5F);
    float solubility PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dry film water lifts from the sheet");
    float refusal PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of their film later inks of the same run fail to lay on this one while it is wet, 0.2 where a press room reads 80 % trapping. The largest beneath a place counts");
    imaging_ink_fluorescence fluorescence;
    imaging_ink_metal metal;
    float light PARAMETER(parameter_unit_kelvin, 0.0F, 25000.0F, "Daylight the reflectance was measured under. 0 where the source states none, which takes the 5003 K prints are judged in");
    imaging_ink_measurement_flags measured MEANING("Quantities taken from a measurement");
} imaging_ink;

static_assert(sizeof(imaging_ink_fluorescence) == 148U && sizeof(imaging_ink_metal) == 36U);
static_assert(sizeof(imaging_ink) == 360U && alignof(imaging_ink) == 4U && __builtin_offsetof(imaging_ink, density) == 144U && __builtin_offsetof(imaging_ink, fluorescence) == 168U);

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float print_binder_index = 1.5F;
constexpr constant float least_binder_cosine = 0.745356F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Ink_layer {
    Band_spectrum passed;
    Band_spectrum reflected;
};

struct Lamp_light {
    float3 color MEANING("Light seen, with what the inks give off");
    float4 emission MEANING("Light the inks give off alone, then the mean wavelength of what excites them, um");
};

struct Lamp_response {
    metal::texture2d<float, metal::access::read> table;
    metal::texture2d<float, metal::access::read> inks;
    uint count;

    auto lit(const uint row, const Band_spectrum light) const -> float4 {
        const auto response = [&](const uint first, const float4 bands) {
            const auto [c0, c1] = clamped_pair<2, 1>(table, int2(uint2(first, row)));
            const auto [c2, c3] = clamped_pair<2, 1>(table, int2(uint2(first + 2U, row)));
            return metal::float4x4(c0, c1, c2, c3) * bands;
        };
        return response(0U, light.shorter) + response(4U, light.longer);
    }

    template <typename Film>
    auto operator()(Band_spectrum reflected, Film film, bool apart) const -> Lamp_light;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto flakes_reflectance(const imaging_ink_metal& flakes, const float cosine) -> Band_spectrum {
    constexpr float2 titania(2.61F, 0.1F);
    constexpr float mica = 1.58F;
    const auto pearl = [&](const Wavelengths at) {
        const shading_thin_film film{flakes.titania, titania.x, titania.y, 0.0F};
        const float4 face = film_light(cosine, at, film, Phasor(mica), print_binder_index).reflected;
        return 2.0F * face / (1.0F + face);
    };
    const float facing = safe_div(cosine - least_binder_cosine, 1.0F - least_binder_cosine);
    return flakes.titania > 0.0F ? Band_spectrum::sampled(pearl) : Band_spectrum::reflecting(metal::mix(float3(flakes.edge), float3(flakes.facing), facing));
}

static inline auto ink_layer(const imaging_ink& ink, const float thickness) -> Ink_layer {
    const bool opaque = ink.sheet.interval <= 0.0F;
    const bool glows = ink.fluorescence.efficiency > 0.0F;
    const float4 scattering = metal::max(ink.scattering * thickness, 0.0F);
    const auto faced = [&](const float4 within) { return opaque ? saunderson_external(within, print_binder_index) : within; };
    const auto layered = [&](const float4 printed, const float4 sheet) {
        const float4 measured = metal::clamp(printed, FLT_MIN, glows ? 2.0F : 1.0F);
        const float4 stock = metal::clamp(sheet, FLT_MIN, 1.0F);
        const float4 absorption = opaque ? kubelka_munk_ratio(saunderson_internal(measured, print_binder_index)) * scattering : metal::max(-0.5F * metal::log(measured / stock), 0.0F);
        const float4 solid = opaque ? faced(kubelka_munk_reflectance(absorption, scattering, stock)) : measured;
        const float4 scattered = faced(kubelka_munk_reflectance(absorption, scattering, float4(0.0F)));
        const float4 brighter = metal::max(solid - stock, 0.0F);
        const float4 minimum = safe_div(brighter, (1.0F - stock) * (1.0F - stock) + stock * brighter);
        const float4 front = glows ? metal::min(scattered + brighter, solid) : metal::clamp(scattered, metal::min(minimum, solid), solid);
        const float4 through = metal::min(metal::sqrt((solid - front) * (1.0F - front * stock) / stock), glows ? float4(1.0F) : 1.0F - front);
        return metal::float2x4(through, front);
    };
    const Band_spectrum printed = Band_spectrum::sampled(ink.printed) * Band_spectrum::reflecting(metal::exp10(-float3(ink.density)));
    const Band_spectrum sheet = opaque ? Band_spectrum(1.0F) : Band_spectrum::sampled(ink.sheet);
    const metal::float2x4 shorter = layered(printed.shorter, sheet.shorter);
    const metal::float2x4 longer = layered(printed.longer, sheet.longer);
    const float cover = ink.metal.cover;
    const bool pearl = cover > 0.0F && ink.metal.titania > 0.0F;
    const Band_spectrum between = pearl ? Band_spectrum(1.0F) - flakes_reflectance(ink.metal, 1.0F) * cover : Band_spectrum(1.0F - cover);
    return thickness > 0.0F ? Ink_layer{Band_spectrum(shorter[0], longer[0]) * between, Band_spectrum(shorter[1], longer[1]) * between} : Ink_layer{1.0F, 0.0F};
}

static inline auto filmed(const Ink_layer ink, const float share, const float depth = 1.0F) -> Ink_layer {
    const auto deeper = [&](const float4 passed) { return depth == 1.0F ? passed : metal::powr(metal::max(passed, FLT_MIN), depth); };
    return {ink.passed.mapped([&](const float4 passed) { return metal::mix(float4(1.0F), deeper(passed), share); }), ink.reflected.mapped([&](const float4 turned) {
                return share * (1.0F - deeper(1.0F - turned));
            })};
}

static inline auto solved_ink(const shading_texture_table inks, const uint plate) -> Ink_layer {
    const auto [pass0, pass1] = clamped_pair<2, 1>(inks, int2(uint2(uint(imaging_ink_table_passed), plate)));
    const auto [refl0, refl1] = clamped_pair<2, 1>(inks, int2(uint2(uint(imaging_ink_table_reflected), plate)));
    return {{pass0, pass1}, {refl0, refl1}};
}

static inline auto solid_darkness(const Ink_layer ink) -> float {
    const auto over_white = [](const float4 passed, const float4 turned) { return turned + safe_div(passed * passed, 1.0F - turned); };
    return 1.0F - metal::dot(metal::saturate(ink.passed.mapped(ink.reflected, over_white).color()), float3(1.0F / 3.0F));
}

template <typename Film>
inline auto Lamp_response::operator()(const Band_spectrum reflected, const Film film, const bool apart) const -> Lamp_light {
    struct Emitted {
        Band_spectrum through;
        float3 color;
        float3 emission;
        float2 excited;
    };

    const auto over = [&](const uint index, const Emitted held) {
        const uint plate = count - 1U - index;
        const float2 laid = film(plate);
        const auto glowing = [&] {
            const float4 light = lit(plate + 1U, held.through);
            const float2 whole = apart ? laid.x * lit(count + 1U + plate, held.through).xy : float2(0.0F);
            return Emitted{
                held.through * filmed(solved_ink(inks, plate), laid.x, safe_div(laid.y, laid.x)).passed,
                held.color + light.rgb * (light.a * laid.x),
                held.emission + light.rgb * whole.x,
                held.excited + whole
            };
        };
        return laid.x > 0.0F ? glowing() : held;
    };
    const auto seen = [&] {
        const Emitted total = fold(Steps<imaging_plate_limit_count>(count), Emitted{1.0F, lit(0U, reflected).rgb, float3(0.0F), float2(0.0F)}, over);
        return Lamp_light{total.color, float4(total.emission, safe_div(total.excited.y, total.excited.x))};
    };
    return metal::is_null_texture(table) ? Lamp_light{reflected.color(), float4(0.0F)} : seen();
}

#endif
