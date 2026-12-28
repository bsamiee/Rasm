#pragma once

#include "graphics/shading/color/spectra.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/pigment.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [INKS]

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

// --- [TABLES]

typedef enum __attribute__((enum_extensibility(closed))) imaging_plate_limit { imaging_plate_limit_count MEANING("Most plates of one job, as many colorants as one DeviceN separation holds") = 32U } imaging_plate_limit;

typedef enum __attribute__((enum_extensibility(closed))) imaging_ink_table {
    imaging_ink_table_passed MEANING("Light one crossing of a full film passes, two columns of four bands") = 0U,
    imaging_ink_table_reflected MEANING("Light a full film turns back, two columns of four bands") = 2U,
    imaging_ink_table_facing MEANING("Color of flakes and foil seen head on, then the darkness of a solid") = 4U,
    imaging_ink_table_edge MEANING("Color of them seen along the sheet, then their roughness") = 5U,
    imaging_ink_table_width = 6U
} imaging_ink_table;

#ifdef __METAL_VERSION__

struct Ink_layer {
    Band_spectrum passed;
    Band_spectrum reflected;
};

#endif

// --- [VALUES] --------------------------------------------------------------------------

// --- [PAPER_SPECTRA]

PRESET shading_spectrum_table reflectance_coated_paper SOURCE("color.org/chardata/FOGRA51_Spectral.txt patch 1: premium coated paper, 115 g/m2") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.276F, 0.541F, 1.026F, 0.97F, 0.932F, 0.9098F, 0.8805F, 0.8628F, 0.8565F, 0.8645F, 0.887F, 0.9118F, 0.919F, 0.9258F, 0.936F, 0.936F}
};
PRESET shading_spectrum_table reflectance_gray_board SOURCE(
    "zenodo.org/records/3269922 paper400_700_10.tar.gz cardboardsce.asc line 120: unnamed board, nearest in color to the newsprint of IFRA26S") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.6179F, 0.6162F, 0.5989F, 0.5915F, 0.604F, 0.6429F, 0.6735F, 0.6839F, 0.7011F, 0.6896F, 0.6751F, 0.6834F, 0.6912F, 0.7162F, 0.7162F, 0.7162F}
};
PRESET shading_spectrum_table reflectance_office_paper SOURCE("exploriso.info RISO_MZ770_YellowFPinkBlueBlack.icc, targ tag: bare sheet") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.347F, 0.6256F, 1.0281F, 0.9862F, 0.9299F, 0.8939F, 0.8671F, 0.8505F, 0.841F, 0.8448F, 0.8595F, 0.8798F, 0.8861F, 0.8879F, 0.8946F, 0.8946F}
};
PRESET shading_spectrum_table reflectance_natural_paper SOURCE("zenodo.org/records/3269922 paper400_700_10.tar.gz papersce.asc line 140: unnamed white paper") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.5842F, 0.6444F, 0.8304F, 0.835F, 0.8334F, 0.8387F, 0.8456F, 0.856F, 0.8641F, 0.872F, 0.8786F, 0.8837F, 0.8877F, 0.8906F, 0.8906F, 0.8906F}
};
PRESET shading_spectrum_table reflectance_cream_paper SOURCE("zenodo.org/records/3269922 paper400_700_10.tar.gz papersce.asc line 130: unnamed cream paper") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.6799F, 0.6806F, 0.6736F, 0.673F, 0.6961F, 0.7677F, 0.8445F, 0.8728F, 0.8831F, 0.889F, 0.8922F, 0.8938F, 0.8947F, 0.8971F, 0.8971F, 0.8971F}
};
PRESET shading_spectrum_table reflectance_white_board SOURCE("zenodo.org/records/3269922 paper400_700_10.tar.gz cardboardsce.asc line 112: unnamed white board") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.6712F, 0.7114F, 0.8409F, 0.8628F, 0.8729F, 0.8826F, 0.8888F, 0.8968F, 0.9033F, 0.911F, 0.917F, 0.9225F, 0.9255F, 0.9286F, 0.9286F, 0.9286F}
};
PRESET shading_spectrum_table reflectance_rag_paper SOURCE(
    "redrivercatalog.com Red River Paper Epson P700 P900 ICC Profiles v2.1.zip, RR Aurora Natural Epson P700 P900 v2.icc, targ tag: bare sheet of cotton rag") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.415F, 0.7048F, 0.8682F, 0.8869F, 0.9044F, 0.9096F, 0.9122F, 0.9127F, 0.9257F, 0.9322F, 0.9342F, 0.9374F, 0.938F, 0.9398F, 0.9381F, 0.9381F}
};

// --- [INK_SPECTRA]

PRESET shading_spectrum_table reflectance_offset_black SOURCE("color.org/chardata/FOGRA51_Spectral.txt patch 1260: solid on premium coated paper") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.0185F, 0.0206F, 0.0214F, 0.0213F, 0.0215F, 0.0214F, 0.0212F, 0.0208F, 0.0205F, 0.0207F, 0.0213F, 0.0226F, 0.0236F, 0.0237F, 0.0257F, 0.0257F}
};
PRESET shading_spectrum_table reflectance_offset_cyan SOURCE("color.org/chardata/FOGRA51_Spectral.txt patch 73: solid on premium coated paper") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.0597F, 0.2822F, 0.5856F, 0.7478F, 0.744F, 0.6333F, 0.414F, 0.1818F, 0.0626F, 0.0389F, 0.0371F, 0.052F, 0.0609F, 0.0438F, 0.057F, 0.057F}
};
PRESET shading_spectrum_table reflectance_offset_magenta SOURCE("color.org/chardata/FOGRA51_Spectral.txt patch 9: solid on premium coated paper") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.1052F, 0.1452F, 0.2431F, 0.2196F, 0.1289F, 0.0607F, 0.03F, 0.0247F, 0.0467F, 0.4955F, 0.7783F, 0.836F, 0.8519F, 0.8602F, 0.8803F, 0.8803F}
};
PRESET shading_spectrum_table reflectance_offset_yellow SOURCE("color.org/chardata/FOGRA51_Spectral.txt patch 649: solid on premium coated paper") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.0715F, 0.0566F, 0.0526F, 0.0506F, 0.0693F, 0.4312F, 0.7662F, 0.7997F, 0.8048F, 0.8344F, 0.8596F, 0.8864F, 0.8947F, 0.9011F, 0.9141F, 0.9141F}
};

// --- [BINDER]

#ifdef __METAL_VERSION__
constexpr constant float print_binder_index = 1.5F;
constexpr constant float least_binder_cosine = 0.745356F;
#endif

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILMS]

template <typename Metal>
static inline auto flakes_reflectance(const Metal& flakes, const float cosine) -> Band_spectrum {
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

template <typename Ink>
static inline auto ink_layer(const Ink& ink, const float thickness) -> Ink_layer {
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

template <typename Table>
static inline auto solved_ink(const Table inks, const uint plate) -> Ink_layer {
    const auto band = [&](const uint column) { return inks.read(uint2(column, plate)); };
    return {{band(imaging_ink_table_passed), band(imaging_ink_table_passed + 1U)}, {band(imaging_ink_table_reflected), band(imaging_ink_table_reflected + 1U)}};
}

static inline auto solid_darkness(const Ink_layer ink) -> float {
    const auto over_white = [](const float4 passed, const float4 turned) { return turned + safe_div(passed * passed, 1.0F - turned); };
    return 1.0F - metal::dot(metal::saturate(ink.passed.mapped(ink.reflected, over_white).color()), float3(1.0F / 3.0F));
}

// --- [LAMPS]

struct Lamp_light {
    float3 color MEANING("Light seen, with what the inks give off");
    float4 emission MEANING("Light the inks give off alone, then the mean wavelength of what excites them, um");
};

struct Lamp_response {
    metal::texture2d<float, metal::access::read> table;
    metal::texture2d<float, metal::access::read> inks;
    uint count;

    auto lit(const uint row, const Band_spectrum light) const -> float4 {
        const auto coefficients = [&](const uint first) {
            return metal::float4x4(table.read(uint2(first, row)), table.read(uint2(first + 1U, row)), table.read(uint2(first + 2U, row)), table.read(uint2(first + 3U, row)));
        };
        return coefficients(0U) * light.shorter + coefficients(4U) * light.longer;
    }

    template <typename Film>
    auto operator()(const Band_spectrum reflected, const Film film, const bool apart) const -> Lamp_light {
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
};

#endif
