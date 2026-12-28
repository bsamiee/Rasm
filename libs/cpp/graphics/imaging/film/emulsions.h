#pragma once

#include "frame.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "stocks.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { film_wavelengths = 109, film_halation_rays = 128 };

enum { film_table_rows = 5, film_lattice_points = 32, film_table_width = film_lattice_points * film_lattice_points, film_table_height = film_table_rows + 3 * film_lattice_points };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) film_light_code : uint32_t {
    film_light_code_color,
    film_light_code_layers,
    film_light_code_reflectance,
    film_light_code_radiance
} film_light_code;

// --- [PROCESSING]

typedef struct SUBJECT(tone) Film_development {
    film_image_code image MEANING("Crystals that take the dye. The other choice than the stock's own is a cross process");
    float push PARAMETER(parameter_unit_one, -2.0F, 4.0F, "Longer development, shorter below 0, in stops") USUAL(-1.0F, 2.0F);
    float seconds PARAMETER(parameter_unit_second, 0.0F, 1.0e+5F, "Time in the developer, 0 for the published one");
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 400.0F, "Temperature of the developer, 0 for the published one") USUAL(283.0F, 318.0F);
    float agitation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Agitation against the published one, 0 for a bath nothing stirs");
    float inhibition PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Separation of colors by inhibitors between layers against the published stock, whose gray scale holds") USUAL(0.0F, 1.5F);
    float retained_silver PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Silver left beside the dye when the bleach is skipped");
    packed_float3 tint COLOR("Light a dyed base passes, 1 for a clear one");
    packed_float3 tone COLOR("Light a unit of image passes beyond its own color, 1 for an image that was not toned");
} Film_development;

typedef struct SUBJECT(light) Film_lamp {
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 25000.0F, "Color temperature, 0 for the light the stock is balanced for") USUAL(2000.0F, 10000.0F);
    Film_spectrum spectrum MEANING("Measured relative power, used in place of the temperature where it holds values");
} Film_lamp;

typedef struct SUBJECT(tone) Film_stage {
    Film_stock stock MEANING("Stock exposed here, one without layers to leave the stage out");
    float crystal_size PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Size of the crystals against their stock's, as a narrower gauge shows them larger") USUAL(0.5F, 3.0F);
    float halation_size PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Size of the halo against its stock's") USUAL(0.5F, 3.0F);
    Film_lamp lamp MEANING("Light the stock is exposed by");
    float stops PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Exposure over the metered or timed one") USUAL(-2.0F, 4.0F);
    float seconds PARAMETER(parameter_unit_second, 0.0F, 1.0e+5F, "Duration of the exposure. Film loses effect past one second");
    float flash PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Even light given beside the picture as a share of the exposure for middle gray") USUAL(0.0F, 0.1F);
    float backing PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Antihalation backing against the published stock, 0 once it is removed");
    Film_development development;
} Film_stage;

typedef struct SUBJECT(tone) Film_printing {
    packed_float3 points PARAMETER(parameter_unit_one, -25.0F, 25.0F, "Red, green and blue printer lights over the timed ones, 12 points to a stop");
    float timing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the exposure and color error of a gray card that the printer lights correct");
    float tracking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the drift from gray between shadows and highlights that the printer or scanner corrects");
    float grade PARAMETER(parameter_unit_one, 0.2F, 5.0F, "Contrast of the paper against its published grade, about the exposure that prints a middle gray") USUAL(0.6F, 2.8F);
    float enlargement PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Size of the print over the film it is made from, by which the frame of the print is larger") USUAL(1.0F, 20.0F);
} Film_printing;

typedef struct SUBJECT(light) Film_projection {
    Film_lamp lamp MEANING("Light the last stage is seen by");
    float adaptation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lamp's color the eye takes for white");
    float stops PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Light over the one that shows a clear base as white");
    float flare PARAMETER(parameter_unit_one, 0.0F, 0.1F, "Stray light as a share of white") USUAL(0.0F, 0.01F);
    float lens PARAMETER(parameter_unit_micrometer, 0.0F, 100.0F, "Deviation of the core of the spot the projector or scanner lens draws on the film") USUAL(2.0F, 12.0F);
    packed_float2 center PARAMETER(parameter_unit_micrometer, -1.0e+5F, 1.0e+5F, "Brightest place of the lamp from the middle of the frame");
    float falloff PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+6F, "Deviation of the lamp's light over the frame, 0 for an even light") USUAL(0.0F, 1.0e+5F);
} Film_projection;

typedef struct SUBJECT(tone) Film_process {
    Film_stage camera MEANING("Film in the camera, its exposure and its development");
    Film_stage print MEANING("Print film, paper or a scanner that inverts, none to look at the camera film itself");
    Film_printing printing;
    Film_projection projection;
    metal_working_gamut working MEANING("Primaries of the picture, those of Rec.709 where none are stated");
} Film_process;

// --- [PASSES]

typedef enum __attribute__((enum_extensibility(closed))) imaging_film_constant : uint32_t {
    imaging_film_constant_moved MEANING("1 where the exposure reads a spectrum at the places of a frame, which then follows its settings")
} imaging_film_constant;

typedef struct Film_spread {
    packed_float4 deviation MEANING("Deviation in pixels over which each layer spreads, 0 for one that stays");
    float halo MEANING("Share of the light a lens throws into a second, wider spread");
    float halo_width MEANING("Width of that spread against the first, 1 where there is none");
    uint32_t vertical;
} Film_spread;

typedef struct Film_halo {
    packed_float4 shares MEANING("Share of its light the base returns to each layer, through the backing and back");
    float thickness MEANING("Thickness of the base in pixels");
    float index MEANING("Refractive index of the base");
} Film_halo;

typedef struct SUBJECT(tone) Film_exposure {
    film_light_code light MEANING("What the picture holds: a color, the exposure of each layer, or a slice for each wavelength with the reflectance or the radiant exposure in J/(m2 um)");
    float shortest PARAMETER(parameter_unit_micrometer, 0.3F, 1.0F, "Wavelength of the first slice");
    float interval PARAMETER(parameter_unit_micrometer, 0.0F, 0.1F, "Step between slices");
    float flicker PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Exposure of this frame over the others, in stops") USUAL(-0.1F, 0.1F);
} Film_exposure;

typedef struct SUBJECT(tone) Film_finish {
    float color PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the film's own color and tone, 0 keeps the color of the picture and takes the texture of the film alone");
} Film_finish;

typedef struct Film_parameters {
    metal_table_texture table MEANING("Output of imaging_film_table");
} Film_parameters;

static_assert(sizeof(Film_development) == 52U && sizeof(Film_lamp) == 340U && sizeof(Film_stage) == 3596U && sizeof(Film_printing) == 28U && sizeof(Film_projection) == 368U);
static_assert(sizeof(Film_process) == 7660U && alignof(Film_process) == 4U);
static_assert(sizeof(Film_spread) == 28U && sizeof(Film_halo) == 24U && sizeof(Film_exposure) == 16U && sizeof(Film_finish) == 4U && sizeof(Film_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PUBLISHED_LAWS]

MEANING("Development given against the published one, from its time, temperature, agitation and push") static inline float film_dose(
    const Film_developer published, const Film_development development) {
    const float seconds = development.seconds > 0.0F ? development.seconds / published.seconds : 1.0F;
    const float temperature = development.temperature > 0.0F ? development.temperature : published.temperature;
    const float thermal = __builtin_expf(published.activation * (1.0F / published.temperature - 1.0F / temperature));
    const float stirred = published.still + (1.0F - published.still) * development.agitation;
    const float dose = seconds * thermal * stirred * __builtin_exp2f(development.push * published.push_step);
    return dose > 0x1p-8F ? dose : 0x1p-8F;
}

MEANING("Contrast of a layer against the published one after a dose of development") static inline float film_vigor(const float completion, const float dose) {
    return completion > 1.0e-3F ? (1.0F - __builtin_expf(-completion * dose)) / (1.0F - __builtin_expf(-completion)) : dose;
}

MEANING("Crystals that take the dye, those of the development where it states them") static inline film_image_code film_image(const film_image_code published, const Film_development development) {
    return development.image == film_image_code_published ? published : development.image;
}

MEANING("Deviation in um of the cloud one crystal leaves") static inline float film_cloud_radius(const float mass, const float cloud_density) {
    return __builtin_sqrtf(mass / (6.2831853F * cloud_density));
}

MEANING("Radius in um at which the base returns light that spreads evenly over a hemisphere, for the share of that light inside it") static inline float film_halation_radius(
    const float thickness, const float share) {
    return 2.0F * thickness * __builtin_sqrtf(share / (1.0F - share));
}

MEANING("Distance at which a spread of that deviation ends, wider with the halo of a lens") static inline float film_spread_end(const float deviation, const float halo_width) {
    return 3.0F * halo_width * deviation;
}

MEANING("Most image a layer forms in the published development") static inline float film_ceiling(const Film_characteristic curve) { return curve.contrast * (curve.shoulder - curve.toe); }

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint film_values_row = 3U;
constexpr constant uint film_response_row = 4U;
constexpr constant uint film_curve_width = 960U;
constexpr constant float film_lattice_margin = 0.15F;
constexpr constant float decades_per_stop = 0.30103F;

// --- [TYPES] ---------------------------------------------------------------------------

enum Film_curve_row : uint { film_curve_row_developed = 0U, film_curve_row_image = 1U, film_curve_row_count = 2U };

struct Film_process_values {
    metal::float3x4 exposing;
    metal::float3x3 transmitting;
    metal::float3x3 casting;
    float4 aim;
    float4 reciprocity;
    float2 center;
    float falloff;
    float flare;
};

struct Film_stage_values {
    metal::float4x4 inhibition;
    metal::float4x3 dyes;
    float4 flash;
    float3 fullest;
    float2 span;
};

template <typename Values>
union Film_texels {
    static constexpr constant uint count = uint(sizeof(Values) / sizeof(float4));

    Values values;
    float4 texels[count];
};

template <typename Texels>
struct Film_table {
    Texels texels;

    // --- [VALUES]

    template <typename Values>
    [[gnu::always_inline]] auto values(const uint first) const -> Values {
        return [&]<uint... Next>(metal::integer_sequence<uint, Next...>) __attribute__((always_inline)) {
            return Film_texels<Values>{.texels = {texels.read(uint2(film_curve_width + first + Next, film_values_row))...}}.values;
        }(metal::make_integer_sequence<uint, Film_texels<Values>::count>{});
    }

    [[gnu::always_inline]] auto process() const -> Film_process_values { return values<Film_process_values>(0U); }

    [[gnu::always_inline]] auto developing(const film_stage_code stage) const -> Film_stage_values {
        return values<Film_stage_values>(Film_texels<Film_process_values>::count + uint(stage) * Film_texels<Film_stage_values>::count);
    }

    auto dyes(const film_stage_code stage, const float4 image) const -> float3 { return developing(stage).dyes * image; }

    // --- [EXPOSURE]

    auto exposed(const float3 color) const -> float4 {
        constexpr float most = float(HALF_MAX);
        return metal::max(process().exposing * metal::clamp(color, -most, most), 0.0F);
    }

    auto spectral(const film_light_code light, const float wavelength) const -> float4 {
        const float place = (wavelength - cie_1931_observer.shortest) / cie_1931_observer.interval;
        const float low = metal::clamp(metal::floor(place), 0.0F, float(film_wavelengths - 2));
        const uint first = uint(low) + (light == film_light_code_radiance ? uint(film_wavelengths) : 0U);
        const auto read = [&](const uint at) { return texels.read(uint2(at, film_response_row)); };
        return place > -0.5F && place < float(film_wavelengths) - 0.5F ? metal::mix(read(first), read(first + 1U), metal::saturate(place - low)) : float4(0.0F);
    }

    auto recorded(const float4 exposure, const float flicker = 0.0F, const float4 before = 0.0F) const -> float4 {
        const float4 taken = metal::max(exposure, 0.0F) * metal::exp2(flicker) * process().reciprocity + metal::max(before, 0.0F);
        return metal::min(taken, float(HALF_MAX));
    }

    // --- [CURVES]

    auto along(const film_stage_code stage, const Film_curve_row kind, const float4 exposure) const -> float4 {
        const uint row = film_curve_row_count * uint(stage) + kind;
        const float2 range = developing(stage).span;
        const float4 place = metal::saturate((metal::log10(metal::max(exposure, FLT_MIN)) - range.x) / (range.y - range.x)) * float(film_curve_width - 1U);
        const uint4 low = uint4(place);
        const uint4 high = metal::min(low + 1U, film_curve_width - 1U);
        const auto read = [&](const uint4 at) { return lanes_of<film_layer_limit, float>([&](const int layer) { return texels.read(uint2(at[layer], row))[layer]; }); };
        return metal::mix(read(low), read(high), place - float4(low));
    }

    auto inhibitor(const film_stage_code stage, const float4 exposure) const -> float4 {
        const Film_stage_values film = developing(stage);
        return film.inhibition * along(stage, film_curve_row_developed, exposure + film.flash);
    }

    auto developed(const film_stage_code stage, const float4 exposure, const float4 inhibitor) const -> float4 {
        return along(stage, film_curve_row_image, (exposure + developing(stage).flash) * metal::exp10(-inhibitor));
    }

    // --- [LATTICES]

    auto lattice(const uint first, const float3 at) const -> float4 {
        const float3 place = metal::saturate(at) * float(film_lattice_points - 1);
        const uint3 low = metal::min(uint3(place), uint(film_lattice_points - 2));
        const float3 part = place - float3(low);
        const float3 rank = float3(part.yzx < part) + float3(part.zxy <= part);
        const auto read = [&](const uint3 node) { return texels.read(uint2(node.x + node.z * uint(film_lattice_points), uint(film_table_rows) + first * uint(film_lattice_points) + node.y)); };
        const float most = metal::max3(part.x, part.y, part.z);
        const float least = metal::min3(part.x, part.y, part.z);
        const float middle = part.x + part.y + part.z - most - least;
        return (1.0F - most) * read(low) + (most - middle) * read(low + uint3(rank > 1.5F)) + (middle - least) * read(low + uint3(rank > 0.5F)) + least * read(low + 1U);
    }

    auto interpolated(const uint first, const film_stage_code stage, const float3 dye) const -> float4 {
        return lattice(first, (safe_div(dye, developing(stage).fullest) + film_lattice_margin) / (1.0F + 2.0F * film_lattice_margin));
    }

    auto printed(const float4 dye, const float4 burn = 0.0F) const -> float4 {
        const float4 aim = process().aim;
        const float4 light = interpolated(0U, film_stage_code_camera, dye.xyz) - dye.w + decades_per_stop * float4(burn.xyz, metal::dot(burn.xyz, float3(1.0F / 3.0F)));
        return metal::min(metal::exp10(aim + metal::exp2(burn.w) * (light - aim)), float(HALF_MAX));
    }

    auto transmitted(const film_stage_code stage, const float4 dye) const -> float3 { return process().transmitting * metal::exp10(interpolated(1U, stage, dye.xyz).xyz - dye.w); }

    auto projected(const float3 light, const float2 place) const -> float3 {
        const Film_process_values lamp = process();
        const float2 apart = place - lamp.center;
        const float share = lamp.falloff > 0.0F ? metal::exp(-0.5F * metal::length_squared(apart) / (lamp.falloff * lamp.falloff)) : 1.0F;
        return share * (lamp.casting * light) * (1.0F - lamp.flare) + lamp.flare;
    }

    auto operator()(const float3 color) const -> float3 {
        const float4 light = recorded(exposed(color));
        const float4 image = developed(film_stage_code_camera, light, inhibitor(film_stage_code_camera, light));
        const float3 root = interpolated(2U, film_stage_code_camera, dyes(film_stage_code_camera, image)).xyz;
        return root * root * root;
    }
};

template <typename Texels>
Film_table(Texels) -> Film_table<Texels>;

#endif
