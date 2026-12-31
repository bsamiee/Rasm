#pragma once

#ifndef __METAL_VERSION__
#include <stddef.h>
#endif

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "spaces.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum { shading_spectral_bands = 8, shading_spectral_visible_wavelengths = 16, shading_spectral_most_wavelengths = 256 };

#ifdef __METAL_VERSION__
#define SPECTRUM \
    auto spectral_values(const Wavelengths at) const -> float4; \
    auto operator()(const Wavelengths at) const->float4 { return spectral_values(at); } \
    auto operator()(const Wavelengths at) const constant->float4 { \
        const auto held = *this; \
        return held.spectral_values(at); \
    }
#else
#define SPECTRUM
#endif

#ifdef __METAL_VERSION__

struct Wavelengths {
    float4 length;
    float4 spacing;
};

struct Spectral_sample {
    Wavelengths at;
    float4 width;
};

struct Phasor {
    float4 real;
    float4 imaginary;

    Phasor(const float4 across = 0.0F, const float4 up = 0.0F)
        : real(across), imaginary(up) {}

    static auto turned(const float4 turns) -> Phasor {
        float4 cosine;
        const float4 sine = metal::fast::sincos(math_tau * (turns - metal::rint(turns)), cosine);
        return {cosine, sine};
    }

    auto power() const -> float4 { return real * real + imaginary * imaginary; }

    auto conjugate() const -> Phasor { return {real, -imaginary}; }

    auto root() const -> Phasor {
        const float4 major = metal::fast::sqrt(0.5F * (metal::fast::sqrt(power()) + metal::abs(real)));
        const float4 minor = safe_div(0.5F * metal::abs(imaginary), major);
        const bool4 leading = real >= 0.0F;
        return {metal::select(minor, major, leading), metal::select(major, minor, leading)};
    }

    friend auto operator+(const Phasor a, const Phasor b) -> Phasor {
#pragma METAL fp math_mode(fast)
        return {a.real + b.real, a.imaginary + b.imaginary};
    }

    friend auto operator-(const Phasor a) -> Phasor { return {-a.real, -a.imaginary}; }

    friend auto operator-(const Phasor a, const Phasor b) -> Phasor {
#pragma METAL fp math_mode(fast)
        return {a.real - b.real, a.imaginary - b.imaginary};
    }

    friend auto operator*(const Phasor a, const Phasor b) -> Phasor {
#pragma METAL fp math_mode(fast)
        return {a.real * b.real - a.imaginary * b.imaginary, a.real * b.imaginary + a.imaginary * b.real};
    }

    friend auto operator*(const Phasor a, const float4 b) -> Phasor {
#pragma METAL fp math_mode(fast)
        return {a.real * b, a.imaginary * b};
    }

    friend auto operator/(const Phasor a, const Phasor b) -> Phasor {
#pragma METAL fp math_mode(fast)
        return a * b.conjugate() * (1.0F / b.power());
    }
};

struct Band_spectrum {
    float4 shorter;
    float4 longer;

    Band_spectrum(const float level = 0.0F)
        : shorter(level), longer(level) {}

    Band_spectrum(const float4 first, const float4 second)
        : shorter(first), longer(second) {}

    static auto reflecting(const float3 color, const float4 metamerism = 0.0F) -> Band_spectrum;

    template <typename Values>
    static auto loaded(const Values values) -> Band_spectrum {
        return {float4(values[0], values[1], values[2], values[3]), float4(values[4], values[5], values[6], values[7])};
    }

    template <typename Spectrum>
    static auto sampled(const Spectrum& spectrum) -> Band_spectrum;

    auto operator[](const int index) const -> float { return index < 4 ? shorter[index] : longer[index - 4]; }

    auto operator()(const Wavelengths at) const -> float4;
    auto color() const -> float3;

    auto color(const Band_spectrum light) const -> float3 { return safe_div((*this * light).color(), light.color()); }

    auto metamerism() const -> float4;

    auto total() const -> float { return metal::dot(shorter + longer, float4(1.0F)); }

    template <typename Curve>
    auto mapped(const Curve curve) const -> Band_spectrum {
        return {curve(shorter), curve(longer)};
    }

    template <typename Curve>
    auto mapped(const Band_spectrum other, const Curve curve) const -> Band_spectrum {
        return {curve(shorter, other.shorter), curve(longer, other.longer)};
    }

    friend auto operator+(const Band_spectrum a, const Band_spectrum b) -> Band_spectrum { return {a.shorter + b.shorter, a.longer + b.longer}; }

    friend auto operator-(const Band_spectrum a, const Band_spectrum b) -> Band_spectrum { return {a.shorter - b.shorter, a.longer - b.longer}; }

    friend auto operator*(const Band_spectrum a, const Band_spectrum b) -> Band_spectrum { return {a.shorter * b.shorter, a.longer * b.longer}; }

    friend auto operator/(const Band_spectrum a, const Band_spectrum b) -> Band_spectrum { return {a.shorter / b.shorter, a.longer / b.longer}; }

    friend auto mix(const Band_spectrum a, const Band_spectrum b, const float share) -> Band_spectrum { return {metal::mix(a.shorter, b.shorter, share), metal::mix(a.longer, b.longer, share)}; }
};

#endif

// --- [OBSERVATION]

typedef struct SUBJECT(light) shading_spectrum_observer {
    float shortest PARAMETER(parameter_unit_micrometer, 0.3F, 0.4F, "Wavelength of the first row");
    float interval PARAMETER(parameter_unit_micrometer, 0.001F, 0.01F, "Step between rows");
    packed_float3 matching MEANING("CIE color matching functions as XYZ")[81];
#ifdef __METAL_VERSION__
    auto operator()(const Wavelengths at) const constant->metal::float4x3;
#endif
} shading_spectrum_observer;

typedef struct SUBJECT(light) shading_spectrum_samples {
    float shortest PARAMETER(parameter_unit_micrometer, 0.36F, 0.83F, "Least wavelength integrated");
    float longest PARAMETER(parameter_unit_micrometer, 0.36F, 0.83F, "Greatest wavelength integrated");
    uint32_t count PARAMETER(parameter_unit_one, 4, shading_spectral_most_wavelengths, "Wavelengths evaluated, in fours");
    float offset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Place of each wavelength in its band, 0.5 for a still image and a draw per pixel for an accumulated one");
    float averaging PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a band over which fringes finer than the band average out");
#ifdef __METAL_VERSION__
    auto bundles() const -> uint { return (count + 3U) / 4U; }

    auto operator()(const uint bundle) const -> Spectral_sample {
        const float width = (longest - shortest) / float(4U * bundles());
        return {{shortest + width * (float4(4U * bundle + uint4(0U, 1U, 2U, 3U)) + offset), averaging * width}, width};
    }
#endif
} shading_spectrum_samples;

typedef struct shading_air_light {
    packed_float4 wavelengths MEANING("Wavelengths at which light through air is computed, in um");
    packed_float4 irradiance MEANING("Light of the sun above the air at each, in W/(m2 um)");
    packed_float3 illuminance MEANING("That light in linear Rec.709, in lx");
    packed_float3 colors MEANING("Linear Rec.709 in lm of one W/um at each")[4];
    packed_float4 shares MEANING("Share at each wavelength of a red, a green and a blue one under that sun")[3];
} shading_air_light;

// --- [EMITTERS]

typedef struct SUBJECT(light) shading_spectrum_thermal {
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 1.0e+5F, "Temperature of the glowing matter") USUAL(800.0F, 1.2e+4F);
    float optical_depth PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Absorption along the view at 0.55 um. 100 is a blackbody") USUAL(0.01F, 10.0F);
    float absorption_exponent PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Power of wavelength by which absorption falls, 0 for a gray body") USUAL(1.0F, 1.6F);
    SPECTRUM
} shading_spectrum_thermal;

typedef struct SUBJECT(light) shading_spectrum_daylight {
    float temperature PARAMETER(parameter_unit_kelvin, 4000.0F, 25000.0F, "Correlated color temperature of the CIE D series");
    float luminance PARAMETER(parameter_unit_candela_per_square_meter, 0.0F, 2.0e+9F, "Luminance under the CIE 1931 observer");
    SPECTRUM
} shading_spectrum_daylight;

typedef struct SUBJECT(light) shading_spectrum_lines {
    packed_float4 lengths MEANING("Wavelengths of the lines in um, 0 for an unused place")[4];
    packed_float4 radiances MEANING("Radiance of each line in W/(m2 sr) from levels all equally filled")[4];
    packed_float4 energies MEANING("Energy in eV of the level each line leaves, above the lowest of them. 0 keeps the radiance as stated")[4];
    float temperature PARAMETER(parameter_unit_kelvin, 300.0F, 1.0e+5F, "Temperature that fills the levels") USUAL(1800.0F, 1.2e+4F);
#ifdef __METAL_VERSION__
    auto bundles() const -> uint { return sizeof(lengths) / sizeof(packed_float4); }

    auto operator()(const uint bundle) const -> Spectral_sample {
        constexpr float boltzmann = 8.617333262e-5F;
        return {{lengths[bundle], 0.0F}, radiances[bundle] * metal::exp(-float4(energies[bundle]) / (boltzmann * temperature))};
    }
#endif
} shading_spectrum_lines;

// --- [SPECTRAL_MATERIALS]

typedef struct SUBJECT(light) shading_spectrum_table {
    float shortest PARAMETER(parameter_unit_micrometer, 0.1F, 10.0F, "Wavelength of the first value");
    float interval PARAMETER(parameter_unit_micrometer, 0.001F, 1.0F, "Step between values");
    float values PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Quantity at each wavelength, evenly spaced from the first")[16];
#ifdef __METAL_VERSION__
    auto operator()(const Wavelengths at) const -> float4;
    auto operator()(const Wavelengths at) const constant->float4;
#endif
} shading_spectrum_table;

typedef enum __attribute__((enum_extensibility(closed))) shading_lamp_spectrum : uint32_t {
    shading_lamp_spectrum_color MEANING("Daylight filtered to the color of the lamp"),
    shading_lamp_spectrum_thermal MEANING("A glowing body at a temperature: filament, flame, ember"),
    shading_lamp_spectrum_daylight MEANING("A phase of daylight at a color temperature"),
    shading_lamp_spectrum_sampled MEANING("Power measured at even steps: tube, diode, discharge")
} shading_lamp_spectrum;

typedef struct SUBJECT(light) shading_fluorescence {
    packed_float3 color COLOR("Color of the light given off, linear Rec.709");
    float yield PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Photons given off for each one absorbed");
    float center PARAMETER(parameter_unit_micrometer, 0.3F, 0.7F, "Wavelength absorbed most") USUAL(0.36F, 0.55F);
    float width PARAMETER(parameter_unit_micrometer, 0.0F, 0.2F, "Standard deviation of the band absorbed around it") USUAL(0.01F, 0.04F);
} shading_fluorescence;

typedef struct SUBJECT(light) shading_lamp {
    shading_lamp_spectrum spectrum MEANING("Where the power at each wavelength comes from");
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 25000.0F, "Temperature of a glowing body, or the color temperature of daylight") USUAL(1800.0F, 7500.0F);
    shading_spectrum_table sampled MEANING("Power of a measured lamp in any unit, none outside its steps");
#ifdef __METAL_VERSION__
    auto visible() const -> shading_spectrum_samples;
    auto fluoresced(const shading_fluorescence body, const float3 radiance) const -> float3;
#endif
    SPECTRUM
} shading_lamp;

typedef struct shading_lamp_colors {
    packed_float3x3 color MEANING("Light a red, a green and a blue body give back under the lamp, a column each, linear Rec.709 at a luminance of 1. A white body shows the color of the lamp");
    packed_float3 black MEANING("Light each metameric black gives back under it, 0 by day")[4];
#ifdef __METAL_VERSION__
    auto operator()(const float3 value, const float4 metameric) const -> float3 {
        return transform(color) * value + metal::float4x3(float3(black[0]), float3(black[1]), float3(black[2]), float3(black[3])) * metameric;
    }
#endif
} shading_lamp_colors;

typedef struct SUBJECT(light) shading_viewing_lamp {
    shading_lamp emitter MEANING("Lamp a thing is seen under, with its ultraviolet where measured. Daylight of 6504 K where left out");
    float adaptation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lamp's own color that eyes take for white") USUAL(0.6F, 1.0F);
} shading_viewing_lamp;

typedef struct shading_lamp_source {
    shading_lamp emitter;
    shading_lamp_colors rendering MEANING("What that spectrum makes of colors, from shading_lamp_rendering");
} shading_lamp_source;

typedef struct SUBJECT(light) shading_spectrum_dye {
    packed_float3 color COLOR("Light passed by one depth of the dyed matter, linear Rec.709");
    float depth PARAMETER(parameter_unit_meter, 1.0e-7F, 100.0F, "Thickness that passes the color") USUAL(1.0e-5F, 0.1F);
    SPECTRUM
} shading_spectrum_dye;

typedef struct shading_optical_index {
    packed_float4 strengths MEANING("Sellmeier strengths");
    packed_float4 resonances MEANING("Squared Sellmeier resonances in um2");
    packed_float2 cauchy MEANING("Cauchy terms added to the index, over the second and fourth power of wavelength in um");
    SPECTRUM
} shading_optical_index;

typedef struct shading_dielectric {
    shading_optical_index index;
    shading_spectrum_table absorption MEANING("Absorption in 1/m, with an interval of 0 where its source gives the index alone");
} shading_dielectric;

typedef struct SUBJECT(light) shading_conductor {
    shading_spectrum_table index;
    shading_spectrum_table extinction;
    packed_float3 reflectance PARAMETER(parameter_unit_one, 0.0F, 1.1F, "Color of the bare metal seen head-on, linear Rec.709, where gold and copper pass 1 in red");
    packed_float3 edge PARAMETER(parameter_unit_one, 0.0F, 1.1F, "Factor on Schlick's reflectance at 82 degrees, linear Rec.709");
#ifdef __METAL_VERSION__
    auto measured() const -> bool { return index.interval > 0.0F && extinction.interval > 0.0F; }

    auto absorptance(const Wavelengths at) const -> float4 {
#pragma METAL fp math_mode(safe)
        const float4 n = index(at);
        const float4 k = extinction(at);
        const float4 scale = 4.0F / metal::max(n + 1.0F, k);
        return (4.0F * scale) * (n * scale) / Phasor((n + 1.0F) * scale, k * scale).power();
    }
#endif
} shading_conductor;

// --- [INTERFERENCE]

typedef struct SUBJECT(light) shading_thin_film {
    float thickness PARAMETER(parameter_unit_micrometer, 0.0F, 100.0F, "Thickness of the layer") USUAL(0.02F, 1.5F);
    float index PARAMETER(parameter_unit_one, 1.0F, 5.0F, "Refractive index at the helium d line");
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Reciprocal Abbe number");
    float extinction PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Extinction coefficient, 0 for a clear film");
#ifdef __METAL_VERSION__
    auto medium(const Wavelengths at) const -> Phasor;

    template <typename Index, typename Extinction>
    [[gnu::always_inline]] static auto measured(const float thickness, const Index index, const Extinction extinction) {
        struct Layer {
            float thickness;
            Index index;
            Extinction extinction;

            auto medium(const Wavelengths at) const -> Phasor { return {index(at), extinction(at)}; }
        };

        return Layer{thickness, index, extinction};
    }
#endif
} shading_thin_film;

typedef struct SUBJECT(light) shading_optical_grating {
    float period PARAMETER(parameter_unit_micrometer, 0.3F, 1000.0F, "Distance between grooves");
    float depth PARAMETER(parameter_unit_micrometer, 0.0F, 10.0F, "Height of the ridges");
    float duty PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the period that is ridge");
#ifdef __METAL_VERSION__
    auto efficiency(const float4 order, const float cosines, const Wavelengths at, const float grouped = 1.0F) const -> float4 {
        const float4 lift = metal::sinpi(depth * cosines / at.length);
        const float beat = safe_div(metal::sinpi(duty * grouped), grouped * metal::sinpi(duty), 1.0F);
        const float4 share = 0.5F * (1.0F - beat * metal::cospi(2.0F * duty * order));
        return metal::select(4.0F * lift * lift * share / (M_PI_F * M_PI_F * order * order), 1.0F - 4.0F * duty * (1.0F - duty) * lift * lift, order == 0.0F);
    }

    auto directed(const float3 incident, const float order, const Wavelengths at) const -> metal::float4x3 {
        const float4 across = order * at.length / period - incident.x;
        const float4 up = metal::sqrt(1.0F - across * across - incident.y * incident.y);
        return metal::transpose(metal::float3x4(across, float4(-incident.y), up));
    }
#endif
} shading_optical_grating;

static_assert(sizeof(shading_spectrum_observer) == 980U && alignof(shading_spectrum_observer) == 4U);
static_assert(sizeof(shading_spectrum_samples) == 20U);
static_assert(sizeof(shading_spectrum_thermal) == 12U && sizeof(shading_spectrum_daylight) == 8U && sizeof(shading_spectrum_lines) == 196U);
static_assert(sizeof(shading_spectrum_table) == 72U && sizeof(shading_optical_index) == 40U);
static_assert(sizeof(shading_spectrum_dye) == 16U && sizeof(shading_dielectric) == 112U && sizeof(shading_conductor) == 168U);
static_assert(sizeof(shading_air_light) == 140U && alignof(shading_air_light) == 4U);
static_assert(sizeof(shading_thin_film) == 16U && sizeof(shading_optical_grating) == 12U);
static_assert(sizeof(shading_fluorescence) == 24U && sizeof(shading_lamp) == 80U && alignof(shading_lamp) == 4U);
static_assert(sizeof(shading_lamp_colors) == 84U && sizeof(shading_lamp_source) == 164U && sizeof(shading_viewing_lamp) == 84U && alignof(shading_lamp_source) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

// --- [PAPER_SPECTRA]

PRESET(shading_spectrum_table, coated_paper) SOURCE("color.org/chardata/FOGRA51_Spectral.txt patch 1: premium coated paper, 115 g/m2") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.276F, 0.541F, 1.026F, 0.97F, 0.932F, 0.9098F, 0.8805F, 0.8628F, 0.8565F, 0.8645F, 0.887F, 0.9118F, 0.919F, 0.9258F, 0.936F, 0.936F}
};
PRESET(shading_spectrum_table, gray_board) SOURCE("zenodo.org/records/3269922 paper400_700_10.tar.gz cardboardsce.asc line 120: unnamed board, nearest in color to the newsprint of IFRA26S") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.6179F, 0.6162F, 0.5989F, 0.5915F, 0.604F, 0.6429F, 0.6735F, 0.6839F, 0.7011F, 0.6896F, 0.6751F, 0.6834F, 0.6912F, 0.7162F, 0.7162F, 0.7162F}
};
PRESET(shading_spectrum_table, office_paper) SOURCE("exploriso.info RISO_MZ770_YellowFPinkBlueBlack.icc, targ tag: bare sheet") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.347F, 0.6256F, 1.0281F, 0.9862F, 0.9299F, 0.8939F, 0.8671F, 0.8505F, 0.841F, 0.8448F, 0.8595F, 0.8798F, 0.8861F, 0.8879F, 0.8946F, 0.8946F}
};
PRESET(shading_spectrum_table, natural_paper) SOURCE("zenodo.org/records/3269922 paper400_700_10.tar.gz papersce.asc line 140: unnamed white paper") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.5842F, 0.6444F, 0.8304F, 0.835F, 0.8334F, 0.8387F, 0.8456F, 0.856F, 0.8641F, 0.872F, 0.8786F, 0.8837F, 0.8877F, 0.8906F, 0.8906F, 0.8906F}
};
PRESET(shading_spectrum_table, cream_paper) SOURCE("zenodo.org/records/3269922 paper400_700_10.tar.gz papersce.asc line 130: unnamed cream paper") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.6799F, 0.6806F, 0.6736F, 0.673F, 0.6961F, 0.7677F, 0.8445F, 0.8728F, 0.8831F, 0.889F, 0.8922F, 0.8938F, 0.8947F, 0.8971F, 0.8971F, 0.8971F}
};
PRESET(shading_spectrum_table, white_board) SOURCE("zenodo.org/records/3269922 paper400_700_10.tar.gz cardboardsce.asc line 112: unnamed white board") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.6712F, 0.7114F, 0.8409F, 0.8628F, 0.8729F, 0.8826F, 0.8888F, 0.8968F, 0.9033F, 0.911F, 0.917F, 0.9225F, 0.9255F, 0.9286F, 0.9286F, 0.9286F}
};
PRESET(shading_spectrum_table, rag_paper) SOURCE(
    "redrivercatalog.com Red River Paper Epson P700 P900 ICC Profiles v2.1.zip, RR Aurora Natural Epson P700 P900 v2.icc, targ tag: bare sheet of cotton rag") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.415F, 0.7048F, 0.8682F, 0.8869F, 0.9044F, 0.9096F, 0.9122F, 0.9127F, 0.9257F, 0.9322F, 0.9342F, 0.9374F, 0.938F, 0.9398F, 0.9381F, 0.9381F}
};

// --- [INK_SPECTRA]

PRESET(shading_spectrum_table, offset_black) SOURCE("color.org/chardata/FOGRA51_Spectral.txt patch 1260: solid on premium coated paper") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.0185F, 0.0206F, 0.0214F, 0.0213F, 0.0215F, 0.0214F, 0.0212F, 0.0208F, 0.0205F, 0.0207F, 0.0213F, 0.0226F, 0.0236F, 0.0237F, 0.0257F, 0.0257F}
};
PRESET(shading_spectrum_table, offset_cyan) SOURCE("color.org/chardata/FOGRA51_Spectral.txt patch 73: solid on premium coated paper") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.0597F, 0.2822F, 0.5856F, 0.7478F, 0.744F, 0.6333F, 0.414F, 0.1818F, 0.0626F, 0.0389F, 0.0371F, 0.052F, 0.0609F, 0.0438F, 0.057F, 0.057F}
};
PRESET(shading_spectrum_table, offset_magenta) SOURCE("color.org/chardata/FOGRA51_Spectral.txt patch 9: solid on premium coated paper") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.1052F, 0.1452F, 0.2431F, 0.2196F, 0.1289F, 0.0607F, 0.03F, 0.0247F, 0.0467F, 0.4955F, 0.7783F, 0.836F, 0.8519F, 0.8602F, 0.8803F, 0.8803F}
};
PRESET(shading_spectrum_table, offset_yellow) SOURCE("color.org/chardata/FOGRA51_Spectral.txt patch 649: solid on premium coated paper") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.0715F, 0.0566F, 0.0526F, 0.0506F, 0.0693F, 0.4312F, 0.7662F, 0.7997F, 0.8048F, 0.8344F, 0.8596F, 0.8864F, 0.8947F, 0.9011F, 0.9141F, 0.9141F}
};

// --- [STANDARDS]

#if __STDC_HOSTED__ || defined(__METAL_VERSION__)

PRESET(shading_spectrum_observer, cie_1931) = {
    .shortest = 0.38F,
    .interval = 0.005F,
    .matching = {
        {0.001368F, 3.9e-05F, 0.006450001F},
        {0.002236F, 6.4e-05F, 0.01054999F},
        {0.004243F, 0.00012F, 0.02005001F},
        {0.00765F, 0.000217F, 0.03621F},
        {0.01431F, 0.000396F, 0.06785001F},
        {0.02319F, 0.00064F, 0.1102F},
        {0.04351F, 0.00121F, 0.2074F},
        {0.07763F, 0.00218F, 0.3713F},
        {0.13438F, 0.004F, 0.6456F},
        {0.21477F, 0.0073F, 1.03905F},
        {0.2839F, 0.0116F, 1.3856F},
        {0.3285F, 0.01684F, 1.62296F},
        {0.34828F, 0.023F, 1.74706F},
        {0.34806F, 0.0298F, 1.7826F},
        {0.3362F, 0.038F, 1.77211F},
        {0.3187F, 0.048F, 1.7441F},
        {0.2908F, 0.06F, 1.6692F},
        {0.2511F, 0.0739F, 1.5281F},
        {0.19536F, 0.09098F, 1.28764F},
        {0.1421F, 0.1126F, 1.0419F},
        {0.09564F, 0.13902F, 0.8129501F},
        {0.05795001F, 0.1693F, 0.6162F},
        {0.03201F, 0.20802F, 0.46518F},
        {0.0147F, 0.2586F, 0.3533F},
        {0.0049F, 0.323F, 0.272F},
        {0.0024F, 0.4073F, 0.2123F},
        {0.0093F, 0.503F, 0.1582F},
        {0.0291F, 0.6082F, 0.1117F},
        {0.06327F, 0.71F, 0.07824999F},
        {0.1096F, 0.7932F, 0.05725001F},
        {0.1655F, 0.862F, 0.04216F},
        {0.2257499F, 0.9148501F, 0.02984F},
        {0.2904F, 0.954F, 0.0203F},
        {0.3597F, 0.9803F, 0.0134F},
        {0.4334499F, 0.9949501F, 0.008749999F},
        {0.5120501F, 1.0F, 0.005749999F},
        {0.5945F, 0.995F, 0.0039F},
        {0.6784F, 0.9786F, 0.002749999F},
        {0.7621F, 0.952F, 0.0021F},
        {0.8425F, 0.9154F, 0.0018F},
        {0.9163F, 0.87F, 0.001650001F},
        {0.9786F, 0.8163F, 0.0014F},
        {1.0263F, 0.757F, 0.0011F},
        {1.0567F, 0.6949F, 0.001F},
        {1.0622F, 0.631F, 0.0008F},
        {1.0456F, 0.5668F, 0.0006F},
        {1.0026F, 0.503F, 0.00034F},
        {0.9384F, 0.4412F, 0.00024F},
        {0.8544499F, 0.381F, 0.00019F},
        {0.7514F, 0.321F, 0.0001F},
        {0.6424F, 0.265F, 4.999999e-05F},
        {0.5419F, 0.217F, 3e-05F},
        {0.4479F, 0.175F, 2e-05F},
        {0.3608F, 0.1382F, 1e-05F},
        {0.2835F, 0.107F, 0.0F},
        {0.2187F, 0.0816F, 0.0F},
        {0.1649F, 0.061F, 0.0F},
        {0.1212F, 0.04458F, 0.0F},
        {0.0874F, 0.032F, 0.0F},
        {0.0636F, 0.0232F, 0.0F},
        {0.04677F, 0.017F, 0.0F},
        {0.0329F, 0.01192F, 0.0F},
        {0.0227F, 0.00821F, 0.0F},
        {0.01584F, 0.005723F, 0.0F},
        {0.01135916F, 0.004102F, 0.0F},
        {0.008110916F, 0.002929F, 0.0F},
        {0.005790346F, 0.002091F, 0.0F},
        {0.004109457F, 0.001484F, 0.0F},
        {0.002899327F, 0.001047F, 0.0F},
        {0.00204919F, 0.00074F, 0.0F},
        {0.001439971F, 0.00052F, 0.0F},
        {0.0009999493F, 0.0003611F, 0.0F},
        {0.0006900786F, 0.0002492F, 0.0F},
        {0.0004760213F, 0.0001719F, 0.0F},
        {0.0003323011F, 0.00012F, 0.0F},
        {0.0002348261F, 8.48e-05F, 0.0F},
        {0.0001661505F, 6e-05F, 0.0F},
        {0.000117413F, 4.24e-05F, 0.0F},
        {8.307527e-05F, 3e-05F, 0.0F},
        {5.870652e-05F, 2.12e-05F, 0.0F},
        {4.150994e-05F, 1.499e-05F, 0.0F}
    }
};

CONSTANT float shading_luminous_efficacy = 683.002F;
CONSTANT packed_float3 shading_fraunhofer_wavelengths = {0.6562725F, 0.5875618F, 0.4861327F};
CONSTANT packed_float3 shading_daylight_components[] = {
    {0.04F, 0.02F, 0.0F},
    {6.0F, 4.5F, 2.0F},
    {29.6F, 22.4F, 4.0F},
    {55.3F, 42.0F, 8.5F},
    {57.3F, 40.6F, 7.8F},
    {61.8F, 41.6F, 6.7F},
    {61.5F, 38.0F, 5.3F},
    {68.8F, 42.4F, 6.1F},
    {63.4F, 38.5F, 3.0F},
    {65.8F, 35.0F, 1.2F},
    {94.8F, 43.4F, -1.1F},
    {104.8F, 46.3F, -0.5F},
    {105.9F, 43.9F, -0.7F},
    {96.8F, 37.1F, -1.2F},
    {113.9F, 36.7F, -2.6F},
    {125.6F, 35.9F, -2.9F},
    {125.5F, 32.6F, -2.8F},
    {121.3F, 27.9F, -2.6F},
    {121.3F, 24.3F, -2.6F},
    {113.5F, 20.1F, -1.8F},
    {113.1F, 16.2F, -1.5F},
    {110.8F, 13.2F, -1.3F},
    {106.5F, 8.6F, -1.2F},
    {108.8F, 6.1F, -1.0F},
    {105.3F, 4.2F, -0.5F},
    {104.4F, 1.9F, -0.3F},
    {100.0F, 0.0F, 0.0F},
    {96.0F, -1.6F, 0.2F},
    {95.1F, -3.5F, 0.5F},
    {89.1F, -3.5F, 2.1F},
    {90.5F, -5.8F, 3.2F},
    {90.3F, -7.2F, 4.1F},
    {88.4F, -8.6F, 4.7F},
    {84.0F, -9.5F, 5.1F},
    {85.1F, -10.9F, 6.7F},
    {81.9F, -10.7F, 7.3F},
    {82.6F, -12.0F, 8.6F},
    {84.9F, -14.0F, 9.8F},
    {81.3F, -13.6F, 10.2F},
    {71.9F, -12.0F, 8.3F},
    {74.3F, -13.3F, 9.6F},
    {76.4F, -12.9F, 8.5F},
    {63.3F, -10.6F, 7.0F},
    {71.7F, -11.6F, 7.6F},
    {77.0F, -12.2F, 8.0F},
    {65.2F, -10.2F, 6.7F},
    {47.7F, -7.8F, 5.2F},
    {68.6F, -11.2F, 7.4F},
    {65.0F, -10.4F, 6.8F}
};
CONSTANT packed_float2 shading_band_places = {0.43F, 0.03F};
CONSTANT packed_float3 shading_band_colors[shading_spectral_bands] = {
    {0.053281F, 0.010633F, 0.936087F},
    {0.0F, 0.00912F, 0.99088F},
    {0.0F, 0.504579F, 0.495421F},
    {0.0F, 0.983463F, 0.016537F},
    {0.0F, 1.0F, 0.0F},
    {0.188526F, 0.758086F, 0.053387F},
    {0.939055F, 0.060945F, 0.0F},
    {1.0F, 0.0F, 0.0F}
};
CONSTANT packed_float3 shading_band_weights[shading_spectral_bands] = {
    {0.05303F, -0.050277F, 0.384256F},
    {0.006044F, -0.032267F, 0.564804F},
    {-0.150413F, 0.125373F, 0.167023F},
    {-0.261892F, 0.373144F, -0.017521F},
    {-0.034069F, 0.418052F, -0.04989F},
    {0.434919F, 0.201417F, -0.033848F},
    {0.610388F, -0.002435F, -0.012007F},
    {0.341993F, -0.033007F, -0.002817F}
};
CONSTANT packed_float4 shading_band_blacks[shading_spectral_bands] = {
    {0.149986F, -0.04569F, 0.437146F, -0.664891F},
    {-0.004348F, 0.017415F, -0.138103F, 0.455397F},
    {-0.247887F, 0.030678F, -0.475739F, 0.030607F},
    {-0.428858F, 0.090503F, -0.152672F, -0.400489F},
    {0.159491F, -0.082888F, 0.551463F, 0.393141F},
    {0.571098F, -0.14473F, -0.468844F, -0.18265F},
    {-0.386912F, 0.588031F, 0.116862F, 0.03049F},
    {-0.480445F, -0.784142F, 0.051106F, 0.018849F}
};

PRESET(shading_air_light, daylit) = {
    .wavelengths = {0.45F, 0.51F, 0.57F, 0.63F},
    .irradiance = {2034.7F, 1829.8F, 1834.5F, 1646.5F},
    .illuminance = {144002.0F, 130105.0F, 127601.0F},
    .colors = {{6.45872F, -7.51652F, 68.7095F}, {-36.8681F, 42.0228F, -5.09041F}, {42.7799F, 42.0859F, 0.447858F}, {72.7841F, -5.28439F, -2.25486F}},
    .shares = {{0.00805814F, -0.204971F, 0.305504F, 0.885273F}, {0.0628991F, 0.981047F, 0.728258F, 0.068445F}, {0.929043F, 0.223924F, -0.033762F, 0.0462823F}}
};

PRESET(shading_spectrum_samples, visible) = {.shortest = 0.4F, .longest = 0.7F, .count = shading_spectral_visible_wavelengths, .offset = 0.5F, .averaging = 1.0F};
PRESET(shading_spectrum_samples, glowing) = {.shortest = 0.4F, .longest = 0.76F, .count = 16U, .offset = 0.5F, .averaging = 1.0F};

PRESET(shading_spectrum_daylight, d65) = {.temperature = 6504.0F, .luminance = 1.0F};

PRESET(shading_lamp, incandescent) SOURCE("Blackbody at the color temperature lamps of 60 W are sold by") = {.spectrum = shading_lamp_spectrum_thermal, .temperature = 2700.0F};
PRESET(shading_lamp, daylight) SOURCE("CIE D65") = {.spectrum = shading_lamp_spectrum_daylight, .temperature = 6504.0F};
PRESET(shading_lamp, led_warm) SOURCE("CIE 15:2018 LED-B1, blue diode under phosphor, 2733 K, 16 values fitted to its color and to the 24 colors of a chart under it") = {
    .spectrum = shading_lamp_spectrum_sampled,
    .sampled = {.shortest = 0.38F, .interval = 0.025F, .values = {0.00111F, 0.0F, 0.0717F, 0.357F, 0.157F, 0.292F, 0.44F, 0.629F, 0.859F, 1.0F, 0.889F, 0.636F, 0.386F, 0.209F, 0.106F, 0.0543F}}
};
PRESET(shading_lamp, led_neutral) SOURCE("CIE 15:2018 LED-B3, blue diode under phosphor, 4103 K, 16 values fitted to its color and to the 24 colors of a chart under it") = {
    .spectrum = shading_lamp_spectrum_sampled,
    .sampled = {.shortest = 0.38F, .interval = 0.025F, .values = {0.00315F, 0.0F, 0.259F, 0.998F, 0.227F, 0.619F, 0.735F, 0.911F, 0.98F, 1.0F, 0.82F, 0.551F, 0.314F, 0.162F, 0.0783F, 0.0372F}}
};
PRESET(shading_lamp, fluorescent_warm) SOURCE("CIE 15:2018 FL12, tube of three phosphors, 3000 K, 16 values fitted to its color and to the 24 colors of a chart under it") = {
    .spectrum = shading_lamp_spectrum_sampled,
    .sampled = {.shortest = 0.435F, .interval = 0.018F, .values = {0.598F, 0.0F, 0.0F, 0.295F, 0.0477F, 0.0362F, 0.91F, 0.0893F, 0.241F, 0.48F, 1.0F, 0.0F, 0.0F, 0.0F, 0.0F, 0.0F}}
};
PRESET(shading_lamp, fluorescent_neutral) SOURCE("CIE 15:2018 FL11, tube of three phosphors, 4000 K, 16 values fitted to its color and to the 24 colors of a chart under it") = {
    .spectrum = shading_lamp_spectrum_sampled,
    .sampled = {.shortest = 0.42F, .interval = 0.018F, .values = {0.411F, 0.304F, 0.15F, 0.139F, 0.303F, 0.0F, 0.134F, 1.0F, 0.00834F, 0.298F, 0.519F, 0.627F, 0.0F, 0.0F, 0.0F, 0.0F}}
};
PRESET(shading_lamp, sodium_high_pressure) SOURCE("CIE 15:2018 HP1, standard high pressure sodium, 1959 K, 16 values fitted to its color and to the 24 colors of a chart under it") = {
    .spectrum = shading_lamp_spectrum_sampled,
    .sampled = {.shortest = 0.42F, .interval = 0.018F, .values = {0.0748F, 0.0F, 0.0745F, 0.0203F, 0.0625F, 0.0754F, 0.0F, 0.027F, 0.282F, 1.0F, 0.895F, 0.301F, 0.103F, 0.118F, 0.0453F, 0.00955F}}
};
PRESET(shading_lamp, sodium_low_pressure) SOURCE("NIST, the pair of sodium lines at 0.5890 and 0.5896 um") = {
    .spectrum = shading_lamp_spectrum_sampled,
    .sampled = {.shortest = 0.582F, .interval = 0.001F, .values = {0.0F, 0.0F, 0.0F, 0.0F, 0.0F, 0.0F, 0.0F, 1.0F, 0.5F, 0.0F, 0.0F, 0.0F, 0.0F, 0.0F, 0.0F, 0.0F}}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

#ifndef __METAL_VERSION__
#pragma clang unsafe_buffer_usage begin
#endif

static inline float shading_table_place(const float wavelength, const float shortest, const float interval, const float last) {
    const float place = (wavelength - shortest) / interval;
    return place > 0.0F ? (place < last ? place : last) : 0.0F;
}

static inline packed_float3 shading_between(const packed_float3 low, const packed_float3 high, const float share) {
    const packed_float3 row = {low.x + share * (high.x - low.x), low.y + share * (high.y - low.y), low.z + share * (high.z - low.z)};
    return row;
}

MEANING("Shares of four evenly spaced readings in the curve through them, at a place between the middle two") static inline packed_float4 shading_curve_shares(const float place) {
    const float bend = 0.5F * place * (1.0F - place);
    const float level = place * place * (3.0F - 2.0F * place);
    const packed_float4 shares = {-bend * (1.0F - place), 1.0F - level + bend * place, level + bend * (1.0F - place), -bend * place};
    return shares;
}

MEANING("Quantity of a measured spectrum at a wavelength in um, none outside its steps") static inline float shading_spectrum_power(const shading_spectrum_table spectrum, const float wavelength) {
    const int32_t last = STATIC_CAST(int32_t, sizeof(spectrum.values) / sizeof(float)) - 1;
    const float place = shading_table_place(wavelength, spectrum.shortest, spectrum.interval, STATIC_CAST(float, last));
    const int32_t row = place < STATIC_CAST(float, last - 1) ? STATIC_CAST(int32_t, place) : last - 1;
    const packed_float4 shares = shading_curve_shares(place - STATIC_CAST(float, row));
    const float power =
        shares.x * spectrum.values[row > 0 ? row - 1 : 0] + shares.y * spectrum.values[row] + shares.z * spectrum.values[row + 1] + shares.w * spectrum.values[row < last - 1 ? row + 2 : last];
    return power > 0.0F && spectrum.interval > 0.0F && wavelength >= spectrum.shortest && wavelength <= spectrum.shortest + STATIC_CAST(float, last) * spectrum.interval ? power : 0.0F;
}

MEANING("Share of one of the eight bands in a spectrum read in them, at a wavelength in um") static inline float shading_band_share(const int32_t band, const float wavelength) {
    const int32_t last = shading_spectral_bands - 1;
    const float place = shading_table_place(wavelength, shading_band_places.x, shading_band_places.y, STATIC_CAST(float, last));
    const int32_t row = place < STATIC_CAST(float, last - 1) ? STATIC_CAST(int32_t, place) : last - 1;
    const packed_float4 shares = shading_curve_shares(place - STATIC_CAST(float, row));
    return (band == (row > 0 ? row - 1 : 0) ? shares.x : 0.0F) + (band == row ? shares.y : 0.0F) + (band == row + 1 ? shares.z : 0.0F) + (band == (row < last - 1 ? row + 2 : last) ? shares.w : 0.0F);
}

// --- [POWER]

MEANING("Radiance a blackbody has at a wavelength in um, in W/(m2 sr um)") static inline float shading_thermal_power(const float temperature, const float wavelength) {
    const float squared = wavelength * wavelength;
    return 1.191042972e+8F / (squared * squared * wavelength * (PRECISE(exp)(14387.76877F / (wavelength * temperature)) - 1.0F));
}

MEANING("Basis weights of a phase of daylight with a luminance of 1 cd/m2") static inline packed_float3 shading_daylight_weights(const float temperature) {
    const float inverse = 1.0e+3F / temperature;
    const float x = temperature <= 7000.0F ? 0.244063F + inverse * (0.09911F + inverse * (2.9678F - inverse * 4.6070F)) : 0.237040F + inverse * (0.24748F + inverse * (1.9018F - inverse * 2.0064F));
    const float y = x * (2.870F - 3.000F * x) - 0.275F;
    const packed_float3 shares = {0.0241F + 0.2562F * x - 0.7341F * y, -1.3515F - 1.7703F * x + 5.9114F * y, 0.0300F - 31.4424F * x + 30.0717F * y};
    const float luminance = shading_luminous_efficacy * (10.67666F * shares.x + 0.1930196F * shares.y + 0.07642117F * shares.z);
    const packed_float3 weights = {shares.x / luminance, shares.y / luminance, shares.z / luminance};
    return weights;
}

static inline float shading_daylight_at(const packed_float3 weights, const float wavelength) {
    const int32_t last = STATIC_CAST(int32_t, sizeof(shading_daylight_components) / sizeof(shading_daylight_components[0])) - 1;
    const float place = shading_table_place(wavelength, 0.3F, 0.01F, STATIC_CAST(float, last));
    const int32_t row = place < STATIC_CAST(float, last - 1) ? STATIC_CAST(int32_t, place) : last - 1;
    const packed_float3 parts = shading_between(shading_daylight_components[row], shading_daylight_components[row + 1], place - STATIC_CAST(float, row));
    return weights.x * parts.x + weights.y * parts.y + weights.z * parts.z;
}

MEANING("The same for a phase of daylight with a luminance of 1 cd/m2") static inline float shading_daylight_power(const float temperature, const float wavelength) {
    return shading_daylight_at(shading_daylight_weights(temperature), wavelength);
}

MEANING("Power of a lamp at a wavelength in um. A measured one keeps its own unit and gives nothing outside its steps") static inline float shading_lamp_power(
    const shading_lamp lamp, const float wavelength) {
    switch (lamp.spectrum) {
    case shading_lamp_spectrum_color:
        return shading_daylight_power(shading_spectrum_daylight_d65.temperature, wavelength);
    case shading_lamp_spectrum_thermal:
        return shading_thermal_power(lamp.temperature, wavelength);
    case shading_lamp_spectrum_daylight:
        return shading_daylight_power(lamp.temperature, wavelength);
    case shading_lamp_spectrum_sampled:
        return shading_spectrum_power(lamp.sampled, wavelength);
    }
}

// --- [INDEX]

MEANING("Index of refraction at a wavelength in um") METAL_INLINE float shading_optical_index_at(const shading_optical_index held, const float wavelength) {
    const float squared = wavelength * wavelength;
    const float terms = held.strengths.x * squared / (squared - held.resonances.x) + held.strengths.y * squared / (squared - held.resonances.y)
                        + held.strengths.z * squared / (squared - held.resonances.z) + held.strengths.w * squared / (squared - held.resonances.w);
    return SCALAR(sqrt)(1.0F + terms) + (held.cauchy.x + held.cauchy.y / squared) / squared;
}

MEANING("Inverse Abbe number over the Fraunhofer C, d and F lines, 0 where the index at d is 1 or less") METAL_INLINE float shading_optical_index_inverse_abbe(const shading_optical_index held) {
    const float middle = shading_optical_index_at(held, shading_fraunhofer_wavelengths.y);
    return middle > 1.0F ? (shading_optical_index_at(held, shading_fraunhofer_wavelengths.z) - shading_optical_index_at(held, shading_fraunhofer_wavelengths.x)) / (middle - 1.0F) : 0.0F;
}

#ifndef __METAL_VERSION__
#pragma clang unsafe_buffer_usage end
#endif

#if defined(__cplusplus) || defined(__METAL_VERSION__)

// --- [FLUORESCENCE]

template <typename Vector, typename Spectrum>
static inline auto shading_fluorescence_gain(const shading_fluorescence body, const Spectrum& spectrum) {
    const Vector nodes{-2.3344142F, -0.7419638F, 0.7419638F, 2.3344142F};
    const Vector at = body.center + body.width * nodes;
    const auto power = spectrum(at);
    const float photons = 0.924862F * body.color.x + 0.524086F * body.color.y + 0.435111F * body.color.z;
    const float scale = photons > 0.0F ? 2.50662827463F * body.width * body.yield / photons : 0.0F;
    return scale * (0.0458759F * (power[0] * at.x + power[3] * at.w) + 0.4541241F * (power[1] * at.y + power[2] * at.z));
}

#endif

// --- [RENDERING]

#ifndef __METAL_VERSION__
#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] void shading_lamp_response(float temperature, size_t count, const float* _Nonnull bodies, float* _Nonnull gains, float* _Nullable colors);

[[gnu::nothrow]] MEANING("What a lamp makes of colors. The columns of color together are its own, at a luminance of 1. All 0 for a lamp without visible light") shading_lamp_colors
shading_lamp_rendering(shading_lamp lamp);

[[gnu::nothrow]] MEANING("The same to an eye that takes part of the lamp's color for white. White stays white at an adaptation of 1") shading_lamp_colors shading_lamp_viewed(
    shading_viewing_lamp viewing);

#ifdef __cplusplus
}
#endif
#endif

// --- [AIR]

static inline packed_float4 shading_air_shares(const packed_float3 color) {
    const packed_float4 red = shading_air_light_daylit.shares[0];
    const packed_float4 green = shading_air_light_daylit.shares[1];
    const packed_float4 blue = shading_air_light_daylit.shares[2];
    const packed_float4 shares = {
        SCALAR(fmax)(color.x * red.x + color.y * green.x + color.z * blue.x, 0.0F),
        SCALAR(fmax)(color.x * red.y + color.y * green.y + color.z * blue.y, 0.0F),
        SCALAR(fmax)(color.x * red.z + color.y * green.z + color.z * blue.z, 0.0F),
        SCALAR(fmax)(color.x * red.w + color.y * green.w + color.z * blue.w, 0.0F)
    };
    return shares;
}

static inline packed_float4 shading_air_emitted(const packed_float3 light) {
    const packed_float3 color = {light.x / shading_air_light_daylit.illuminance.x, light.y / shading_air_light_daylit.illuminance.y, light.z / shading_air_light_daylit.illuminance.z};
    const packed_float4 shares = shading_air_shares(color);
    const packed_float4 sun = shading_air_light_daylit.irradiance;
    const packed_float4 emitted = {sun.x * shares.x, sun.y * shares.y, sun.z * shares.z, sun.w * shares.w};
    return emitted;
}

static inline packed_float3 shading_air_seen(const packed_float4 light) {
    const packed_float3 seen = {
        light.x * shading_air_light_daylit.colors[0].x + light.y * shading_air_light_daylit.colors[1].x + light.z * shading_air_light_daylit.colors[2].x
            + light.w * shading_air_light_daylit.colors[3].x,
        light.x * shading_air_light_daylit.colors[0].y + light.y * shading_air_light_daylit.colors[1].y + light.z * shading_air_light_daylit.colors[2].y
            + light.w * shading_air_light_daylit.colors[3].y,
        light.x * shading_air_light_daylit.colors[0].z + light.y * shading_air_light_daylit.colors[1].z + light.z * shading_air_light_daylit.colors[2].z
            + light.w * shading_air_light_daylit.colors[3].z
    };
    return seen;
}

#endif

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float photopic_wavelength = 0.55F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Tristimulus {
    float3 received;
    float3 emitted;

    auto light(const shading_color_gamut gamut = shading_color_gamut_rec709) const -> float3 { return transform(gamut.from_xyz) * (shading_luminous_efficacy * received); }

    auto color(const shading_color_gamut gamut = shading_color_gamut_rec709) const -> float3 { return transform(gamut.from_xyz) * safe_div(received, float3(received.y)); }

    auto reflectance(const shading_color_gamut gamut = shading_color_gamut_rec709) const -> float3 {
        return transform(gamut.from_xyz) * (transform(gamut.to_xyz) * float3(1.0F) * safe_div(received, emitted));
    }
};

struct Seen_bundle {
    Wavelengths at;
    metal::float4x3 colors;

    auto operator()(const float4 reflectance) const -> float3 { return colors * reflectance; }
};

struct Repeated_layers {
    struct Plate {
        float index;
        float thickness;
    };

    Plate plate;
    Plate gap;
    float disorder;
    float spread;
    float count;

    auto operator()(const float cosine, const Wavelengths at) const -> float4 {
        const float lateral = 1.0F - cosine * cosine;
        const float inside = metal::sqrt(plate.index * plate.index - lateral);
        const float between = metal::sqrt(gap.index * gap.index - lateral);
        const float4 turns = 2.0F * inside / at.length;
        const float4 order = 2.0F * (inside * plate.thickness + between * gap.thickness) / at.length;
        const float4 sampled = order * at.spacing / at.length;
        const float4 width = metal::max(metal::sqrt(sampled * sampled + 12.0F * spread * spread * turns * turns), 0x1p-10F);
        const float4 wander = M_PI_F * disorder * turns;
        const float4 kept = (count - 1.0F) / (count + 1.0F) * metal::exp(-2.0F * wander * wander);
        const auto gathered = [&](const float4 place, const float4 climb) {
            const float4 whole = metal::rint(place);
            return whole + M_1_PI_F * metal::precise::atan2(climb * metal::sinpi(place - whole), metal::cospi(place - whole));
        };
        const auto polarized = [&](const float ratio) {
            const float4 returned = 0.5F * (ratio - 1.0F / ratio) * metal::sinpi(2.0F * between * gap.thickness / at.length);
            const float4 strength = count * returned * returned * (1.0F - kept * kept);
            const float4 least = strength + (1.0F - kept) * (1.0F - kept);
            const float4 climb = metal::sqrt(1.0F + 4.0F * kept / least);
            return strength / (least * climb * width) * (gathered(order + 0.5F * width, climb) - gathered(order - 0.5F * width, climb));
        };
        const float bend = plate.index / gap.index;
        return 0.5F * (polarized(inside / between) + polarized(bend * bend * between / inside));
    }
};

struct Diffraction {
    shading_optical_grating grating;
    shading_spectrum_samples range;
    float sine;
    float spread;
    float cosines;
    uint limit;

    static constexpr constant float reach MEANING("Deviations of the lobe that are followed") = 3.0F;

    struct Orders {
        float2 first;
        float2 end;
        uint2 groups;
        uint parts;
    };

    auto orders() const -> Orders {
        const float2 facing = float2(1.0F, -1.0F) * sine;
        const float aside = reach * spread;
        const float2 first = metal::max(metal::ceil(grating.period * (facing - aside) / range.longest), 1.0F);
        const float2 end = metal::max(metal::floor(grating.period * (facing + aside) / range.shortest) + 1.0F, first);
        const float lowest = metal::min(end.x > first.x ? first.x : INFINITY, end.y > first.y ? first.y : INFINITY);
        const float span = range.longest - range.shortest;
        const float swept = metal::min(2.0F * aside * grating.period / lowest, span);
        return {first, end, uint2(metal::min(end - first, float(limit))), uint(metal::max(metal::ceil(swept * float(range.count) / (4.0F * span)), 1.0F))};
    }

    auto bundles() const -> uint {
        const Orders held = orders();
        return (held.groups.x + held.groups.y) * held.parts;
    }

    auto operator()(const uint bundle) const -> Spectral_sample {
        const Orders held = orders();
        const uint group = bundle / held.parts;
        const uint side = uint(group >= held.groups.x);
        const uint within = group - side * held.groups.x;
        const float first = held.first[side];
        const float end = held.end[side];
        const float2 rank = float2(within) + float2(0.0F, 1.0F);
        const float2 span = metal::min(metal::max(first + rank, metal::round(first * metal::powr(end / first, rank / float(held.groups[side])))), end);
        const float grouped = span.y - span.x;
        const float order = metal::sqrt(span.x * metal::max(span.y - 1.0F, span.x));
        const float facing = side == 0U ? sine : -sine;
        const float width = metal::max(spread, FLT_EPSILON);
        const float2 edges = metal::clamp((order * float2(range.shortest, range.longest) / grating.period - facing) / width, -reach, reach);
        const float step = (edges.y - edges.x) / float(4U * held.parts);
        const float4 place = edges.x + step * (float4(4U * (bundle % held.parts) + uint4(0U, 1U, 2U, 3U)) + 0.5F);
        const Wavelengths at{metal::clamp(grating.period * (facing + width * place) / order, range.shortest, range.longest), 0.0F};
        const float4 share = step * normal_density(place);
        return {at, share * grating.efficiency(order, cosines, at, metal::max(grouped, 1.0F)) * (grouped * grating.period / order)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TABLES]

template <typename Law>
static inline auto each_wavelength(const Wavelengths at, const Law law) {
    return metal::conditional_t<sizeof(law(0.0F)) == sizeof(float), float4, metal::float4x3>(law(at.length.x), law(at.length.y), law(at.length.z), law(at.length.w));
}

template <typename Values>
static inline auto spectral_curve(const Values values, const int count, const float2 grid, const Wavelengths at) {
    return each_wavelength(at, [&](const float length) {
        const float place = shading_table_place(length, grid.x, grid.y, float(count - 1));
        const int row = metal::min(int(place), count - 2);
        const float4 shares = float4(shading_curve_shares(place - float(row)));
        return shares.x * values[metal::max(row - 1, 0)] + shares.y * values[row] + shares.z * values[row + 1] + shares.w * values[metal::min(row + 2, count - 1)];
    });
}

inline auto shading_spectrum_table::operator()(const Wavelengths at) const constant -> float4 {
    return metal::max(spectral_curve(&values[0], sizeof(values) / sizeof(float), {shortest, interval}, at), 0.0F);
}

inline auto shading_spectrum_table::operator()(const Wavelengths at) const -> float4 { return metal::max(spectral_curve(&values[0], sizeof(values) / sizeof(float), {shortest, interval}, at), 0.0F); }

MEANING("Light a red, a green and a blue body of 1 give back at each wavelength, linear Rec.709. A color times it is the spectrum of that color") static inline auto primary_spectra(
    const Wavelengths at) -> metal::float4x3 {
    return spectral_curve(&shading_band_colors[0], shading_spectral_bands, float2(shading_band_places), at);
}

inline auto shading_spectrum_observer::operator()(const Wavelengths at) const constant -> metal::float4x3 {
    constexpr int last = sizeof(matching) / sizeof(packed_float3) - 1;
    return each_wavelength(at, [rows = &matching[0], grid = float2(shortest, interval)](const float length) {
        const float place = shading_table_place(length, grid.x, grid.y, float(last));
        const int row = metal::min(int(place), last - 1);
        return float3(shading_between(rows[row], rows[row + 1], place - float(row)));
    });
}

// --- [COLOR_CONVERSION]

template <typename Samples, typename Emitter, typename Response>
static inline auto observed(const Samples& range, const Emitter& emitter, const Response& response, constant shading_spectrum_observer& observer = shading_spectrum_observer_cie_1931) -> Tristimulus {
    const auto samples = range;
    return fold(Steps<shading_spectral_most_wavelengths>(samples.bundles()), Tristimulus{}, [&](const uint bundle, const Tristimulus sum) {
        const Spectral_sample sample = samples(bundle);
        const metal::float4x3 matching = observer(sample.at);
        const float4 power = sample.width * emitter(sample.at);
        return Tristimulus{sum.received + matching * (power * response(sample.at)), sum.emitted + matching * power};
    });
}

template <typename Samples, typename Emitter>
static inline auto observed(const Samples& samples, const Emitter& emitter) -> Tristimulus {
    return observed(samples, emitter, [](const Wavelengths) { return float4(1.0F); });
}

static inline auto seen_bundle(const Spectral_sample sample, const shading_color_gamut gamut = shading_color_gamut_rec709) -> Seen_bundle {
    const metal::float4x3 matching = shading_spectrum_observer_cie_1931(sample.at);
    const float4 power = sample.width * shading_spectrum_daylight_d65(sample.at);
    const float3 balance = transform(gamut.to_xyz) * float3(1.0F) / (matching * power);
    const metal::float3x3 shown = transform(gamut.from_xyz);
    const auto color = [&](const int lane) { return shown * (balance * matching[lane] * power[lane]); };
    return {sample.at, {color(0), color(1), color(2), color(3)}};
}

// --- [LIGHT_THROUGH_AIR]

static inline auto air_seen(const float4 light) -> float3 { return float3(shading_air_seen(packed_float4(light))); }

static inline auto air_passed(const float4 share) -> float3 { return metal::saturate(air_seen(float4(shading_air_light_daylit.irradiance) * share) / float3(shading_air_light_daylit.illuminance)); }

// --- [EMITTERS]

inline auto shading_spectrum_thermal::spectral_values(const Wavelengths at) const -> float4 {
    const float4 squared = at.length * at.length;
    const float4 ratio = float4(14387.76877F / temperature) / at.length;
    const float4 planck = 1.191042972e+8F / (squared * squared * at.length * expm1(ratio, metal::precise::exp(ratio)));
    return metal::isinf(optical_depth) ? planck : planck * -expm1(-optical_depth * metal::powr(photopic_wavelength / at.length, absorption_exponent));
}

inline auto shading_spectrum_daylight::spectral_values(const Wavelengths at) const -> float4 {
    const packed_float3 weights(luminance * float3(shading_daylight_weights(temperature)));
    return each_wavelength(at, [weights](const float length) { return shading_daylight_at(weights, length); });
}

// --- [LAMPS]

inline auto shading_lamp::spectral_values(const Wavelengths at) const -> float4 {
    switch (spectrum) {
    case shading_lamp_spectrum_color:
        return shading_spectrum_daylight_d65(at);
    case shading_lamp_spectrum_thermal:
        return shading_spectrum_thermal{temperature, INFINITY, 0.0F}(at);
    case shading_lamp_spectrum_daylight:
        return shading_spectrum_daylight{temperature, 1.0F}(at);
    case shading_lamp_spectrum_sampled:
        return sampled.interval > 0.0F
                   ? metal::select(float4(0.0F), sampled(at), at.length >= sampled.shortest && at.length <= sampled.shortest + float(sizeof(sampled.values) / sizeof(float) - 1U) * sampled.interval)
                   : float4(0.0F);
    }
}

inline auto shading_lamp::visible() const -> shading_spectrum_samples {
    const float2 steps = spectrum == shading_lamp_spectrum_sampled ? sampled.shortest + sampled.interval * float2(0.0F, float(sizeof(sampled.values) / sizeof(float) - 1U))
                                                                   : float2(shading_spectrum_samples_visible.shortest, shading_spectrum_samples_visible.longest);
    return with<&shading_spectrum_samples::shortest, &shading_spectrum_samples::longest>(
        shading_spectrum_samples(shading_spectrum_samples_visible), metal::max(steps.x, shading_spectrum_samples_visible.shortest), metal::min(steps.y, shading_spectrum_samples_visible.longest));
}

inline auto shading_lamp::fluoresced(const shading_fluorescence body, const float3 radiance) const -> float3 {
    return float3(body.color) * shading_fluorescence_gain<float4>(body, [&](const float4 wavelengths) {
        const Wavelengths at{wavelengths, 0.0F};
        return spectrum == shading_lamp_spectrum_color ? shading_luminous_efficacy * shading_spectrum_daylight_d65(at) * (radiance * primary_spectra(at))
                                                       : safe_div(luminance(radiance), observed(visible(), *this).emitted.y) * (*this)(at);
    });
}

// --- [BANDS]

static inline auto mean_level(const float3 color) -> float { return metal::max(metal::dot(color, float3(1.0F / 3.0F)), 0.0F); }

inline auto Band_spectrum::reflecting(const float3 color, const float4 metamerism) -> Band_spectrum {
    const float4 black = mean_level(color) * metamerism;
    const auto band = [&](const uint index) { return metal::dot(color, float3(shading_band_colors[index])) + metal::dot(black, float4(shading_band_blacks[index])); };
    return {float4(band(0U), band(1U), band(2U), band(3U)), float4(band(4U), band(5U), band(6U), band(7U))};
}

template <typename Spectrum>
inline auto Band_spectrum::sampled(const Spectrum& spectrum) -> Band_spectrum {
    return {
        spectrum(Wavelengths{shading_band_places.x + shading_band_places.y * float4(0.0F, 1.0F, 2.0F, 3.0F), 0.0F}),
        spectrum(Wavelengths{shading_band_places.x + shading_band_places.y * float4(4.0F, 5.0F, 6.0F, 7.0F), 0.0F})
    };
}

inline auto Band_spectrum::operator()(const Wavelengths at) const -> float4 { return spectral_curve(*this, shading_spectral_bands, float2(shading_band_places), at); }

template <int N, typename Row>
static inline auto band_projected(const Band_spectrum spectrum, const constant Row (&rows)[shading_spectral_bands]) -> metal::vec<float, N> {
    const auto part = [&](const uint first) {
        return metal::matrix<float, 4, N>(metal::vec<float, N>(rows[first]), metal::vec<float, N>(rows[first + 1U]), metal::vec<float, N>(rows[first + 2U]), metal::vec<float, N>(rows[first + 3U]));
    };
    return part(0U) * spectrum.shorter + part(4U) * spectrum.longer;
}

inline auto Band_spectrum::color() const -> float3 { return band_projected<3>(*this, shading_band_weights); }

inline auto Band_spectrum::metamerism() const -> float4 {
    const float3 seen = color();
    return safe_div(band_projected<4>(*this - reflecting(seen), shading_band_blacks), float4(mean_level(seen)));
}

// --- [DISPERSION]

inline auto shading_spectrum_dye::spectral_values(const Wavelengths at) const -> float4 { return -metal::log(metal::clamp(float3(color) * primary_spectra(at), FLT_MIN, 1.0F)) / depth; }

static inline auto weighed(const float4 light) -> metal::float2x4 { return {light, float4(1.0F)}; }

static inline auto weighed(const metal::float2x4 light) -> metal::float2x4 { return light; }

template <uint Most = shading_spectral_most_wavelengths, typename Tap>
static inline auto dispersed(const uint count, const Tap& tap, const shading_color_gamut gamut = shading_color_gamut_rec709, const shading_spectrum_samples range = shading_spectrum_samples_visible)
    -> float4 {
    struct Spread {
        float4 seen;
        float3 color;
        metal::float3x3 whole;
        float weight;
    };

    const shading_spectrum_samples samples{range.shortest, range.longest, count, range.offset, range.averaging};
    const metal::float3x3 entering = gamut_conversion(gamut, shading_color_gamut_rec709);
    const auto [seen, color, whole, weight] = fold(Steps<(Most + 3U) / 4U>(samples.bundles()), Spread{}, [&](const uint bundle, const Spread held) {
        const Spectral_sample sample = samples(bundle);
        const metal::float4x3 matching = shading_spectrum_observer_cie_1931(sample.at);
        const metal::float4x3 primaries = primary_spectra(sample.at);
        const float4 power = sample.width * shading_spectrum_daylight_d65(sample.at);
        return unrolled<0, 4>(held, [&](const int lane, const Spread sum) {
            const metal::float2x4 light = weighed(tap(sample.at.length[lane]));
            const float3 shown = matching[lane] * power[lane];
            const float3 share = primaries[lane] * entering;
            return Spread{
                sum.seen + shown.y * light[0],
                sum.color + shown * metal::dot(share, light[0].rgb),
                sum.whole + light[0].a * metal::float3x3(shown * share.x, shown * share.y, shown * share.z),
                sum.weight + shown.y * light[1].a
            };
        });
    });
    const float3 surface = safe_div(seen.rgb, float3(seen.a));
    const metal::float3x3 leaving = transform(gamut.from_xyz);
    const float3 share = metal::saturate(safe_div(float3(seen.a), leaving * (whole * float3(1.0F)), float3(1.0F)));
    return safe_div(float4(seen.rgb + share * (leaving * (color - whole * surface)), seen.a), float4(weight));
}

// --- [REFRACTION]

inline auto shading_optical_index::spectral_values(const Wavelengths at) const -> float4 {
    return lanes_of<4, float>([&](const int lane) { return shading_optical_index_at(*this, at.length[lane]); });
}

static inline auto refractive_index(const float index, const float inverse_abbe = 0.0F) -> shading_optical_index {
    const float3 wavelengths(shading_fraunhofer_wavelengths);
    const float3 wavenumbers = 1.0F / (wavelengths * wavelengths);
    const float slope = (index - 1.0F) * inverse_abbe / (wavenumbers.z - wavenumbers.x);
    const float level = index - slope * wavenumbers.y;
    return {.strengths = packed_float4(level * level - 1.0F, 0.0F, 0.0F, 0.0F), .resonances = packed_float4(0.0F), .cauchy = packed_float2(slope, 0.0F)};
}

static inline auto refraction_cosine(const float cosine, const float index) -> float {
    const float transmitted = metal::fma(cosine, cosine, (index - 1.0F) * (index + 1.0F));
    return metal::sqrt(metal::max(transmitted, 0.0F)) / index;
}

static inline auto refracted(const float3 direction, const float3 normal, const float index) -> float3 {
    const float cosine = metal::dot(direction, normal);
    const float crossed = refraction_cosine(cosine, index);
    const float3 bent = metal::fma(normal, float3(metal::copysign(crossed, cosine) - cosine / index), direction / index);
    return metal::select(bent, float3(0.0F), bool3(index < 1.0F && crossed == 0.0F));
}

static inline auto refracted(const float3 direction, const float3 normal, const float4 index) -> metal::float4x3 {
    return {refracted(direction, normal, index.x), refracted(direction, normal, index.y), refracted(direction, normal, index.z), refracted(direction, normal, index.w)};
}

// --- [INTERFERENCE]

inline auto shading_thin_film::medium(const Wavelengths at) const -> Phasor { return {refractive_index(index, dispersion)(at), float4(extinction)}; }

template <uint Most = 64U, typename Layer>
static inline auto film_light(const float cosine, const Wavelengths at, const Layer& layer, const uint count, const Phasor substrate, const float ambient = 1.0F) {
    struct Layered_light {
        float4 reflected;
        float4 transmitted;
    };

    struct Admittance {
        Phasor across;
        Phasor along;

        static auto of(const Phasor index, const float lateral) -> Admittance {
            const Phasor squared = index * index;
            const Phasor axial = (squared - Phasor(lateral)).root();
            return {axial, squared / axial};
        }
    };

    struct Wave {
        Phasor amplitude;
        float4 passed;
    };

    struct Reflecting_stack {
        Admittance medium;
        Wave across;
        Wave along;
    };

    const float incidence = metal::clamp(cosine, FLT_EPSILON, 1.0F);
    const float lateral = ambient * ambient * (1.0F - incidence * incidence);
    const auto contrast = [](const Phasor above, const Phasor below) { return (above - below) / (above + below); };
    const auto unit = Phasor(1.0F);
    const auto deeper = [&](const uint step, const Reflecting_stack& stack) __attribute__((always_inline)) {
        const auto film = layer(count - 1U - step);
        const Admittance medium = Admittance::of(film.medium(at), lateral);
        const float4 turns = 2.0F * film.thickness / at.length;
        const float4 dimming = metal::exp(-math_tau * medium.across.imaginary * turns);
        const Phasor passage = Phasor::turned(medium.across.real * turns) * dimming;
        const auto seen = [&](const Phasor above, const Phasor below, const Wave& held) {
            const Phasor face = contrast(above, below);
            const Phasor resonance = unit + face * held.amplitude;
            return Wave{(face + held.amplitude) / resonance * passage, held.passed * (unit + face).power() / resonance.power() * dimming};
        };
        return Reflecting_stack{medium, seen(medium.across, stack.medium.across, stack.across), seen(medium.along, stack.medium.along, stack.along)};
    };
    const Admittance base = Admittance::of(substrate, lateral);
    const Admittance air = Admittance::of(Phasor(ambient), lateral);
    const Reflecting_stack stack = fold(Steps<Most>(count), Reflecting_stack{base, {Phasor(), 1.0F}, {Phasor(), 1.0F}}, deeper);
    const float4 cycles = count > 0U ? 2.0F * layer(0U).thickness * stack.medium.across.real * at.spacing / (at.length * at.length) : float4(0.0F);
    const auto fringed = [&](const float order) { return 1.0F - metal::smoothstep(0.5F, 1.0F, order * cycles); };
    const auto averaged = [&](const Phasor& above, const Phasor below, const Wave& held, const Phasor beneath) {
        const Phasor face = contrast(above, below);
        const Phasor swing = -(face * held.amplitude);
        const Phasor harmonics = Phasor(fringed(1.0F)) + swing * fringed(2.0F) + swing * swing / (unit - swing) * fringed(3.0F);
        const Phasor entered = unit - face * face;
        const float4 trapped = 1.0F / metal::max(1.0F - swing.power(), FLT_EPSILON);
        const float4 returned = entered.power() * held.amplitude.power() * trapped;
        const Phasor crossed = harmonics * held.amplitude * (entered * face.conjugate() - face * returned);
        const float4 escaped = (unit + face).power() * held.passed * trapped * (1.0F + 2.0F * (swing * harmonics).real);
        return metal::float2x4(face.power() + returned + 2.0F * crossed.real, escaped * beneath.real / above.real);
    };
    const metal::float2x4 light = 0.5F * (averaged(air.across, stack.medium.across, stack.across, base.across) + averaged(air.along, stack.medium.along, stack.along, base.along));
    return Layered_light{metal::saturate(light[0]), metal::saturate(light[1])};
}

template <typename Layer>
static inline auto film_light(const float cosine, const Wavelengths at, const Layer& film, const Phasor substrate, const float ambient = 1.0F) {
    return film_light(cosine, at, [&](const uint) -> const Layer& { return film; }, 1U, substrate, ambient);
}

#endif
