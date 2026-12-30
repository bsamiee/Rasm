#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/primitives.h"
#include "stocks.h"

#ifdef __METAL_VERSION__
#include "frame.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_film_wavelengths = 109, imaging_film_halation_rays = 128 };

enum {
    imaging_film_table_rows = 5,
    imaging_film_lattice_points = 32,
    imaging_film_table_width = imaging_film_lattice_points * imaging_film_lattice_points,
    imaging_film_table_height = imaging_film_table_rows + 3 * imaging_film_lattice_points
};

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_film_light : uint32_t {
    imaging_film_light_color,
    imaging_film_light_layers,
    imaging_film_light_reflectance,
    imaging_film_light_radiance
} imaging_film_light;

// --- [PROCESSING]

typedef struct SUBJECT(tone) imaging_film_development {
    imaging_film_image_crystals image MEANING("Crystals that take the dye. The other choice than the stock's own is a cross process");
    float push PARAMETER(parameter_unit_one, -2.0F, 4.0F, "Longer development, shorter below 0, in stops") USUAL(-1.0F, 2.0F);
    float seconds PARAMETER(parameter_unit_second, 0.0F, 1.0e+5F, "Time in the developer, 0 for the published one");
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 400.0F, "Temperature of the developer, 0 for the published one") USUAL(283.0F, 318.0F);
    float agitation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Agitation against the published one, 0 for a bath nothing stirs");
    float inhibition PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Separation of colors by inhibitors between layers against the published stock, whose gray scale holds") USUAL(0.0F, 1.5F);
    float retained_silver PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Silver left beside the dye when the bleach is skipped");
    packed_float3 tint COLOR("Light a dyed base passes, 1 for a clear one");
    packed_float3 tone COLOR("Light a unit of image passes beyond its own color, 1 for an image that was not toned");
} imaging_film_development;

typedef struct SUBJECT(tone) imaging_film_stage {
    imaging_film_stock stock MEANING("Stock exposed here, one without layers to leave the stage out");
    float crystal_size PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Size of the crystals against their stock's, as a narrower gauge shows them larger") USUAL(0.5F, 3.0F);
    float halation_size PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Size of the halo against its stock's") USUAL(0.5F, 3.0F);
    shading_lamp lamp MEANING("Light the stock is exposed by, the one it is balanced for where nothing is stated. A temperature alone is a glowing body below 4000 K and daylight above");
    float stops PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Exposure over the metered or timed one") USUAL(-2.0F, 4.0F);
    float seconds PARAMETER(parameter_unit_second, 0.0F, 1.0e+5F, "Duration of the exposure. Film loses effect past one second");
    float flash PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Even light given beside the picture as a share of the exposure for middle gray") USUAL(0.0F, 0.1F);
    float backing PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Antihalation backing against the published stock, 0 once it is removed");
    imaging_film_development development;
} imaging_film_stage;

typedef struct SUBJECT(tone) imaging_film_printing {
    packed_float3 points PARAMETER(parameter_unit_one, -25.0F, 25.0F, "Red, green and blue printer lights over the timed ones, 12 points to a stop");
    float timing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the exposure and color error of a gray card that the printer lights correct");
    float tracking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the drift from gray between shadows and highlights that the printer or scanner corrects");
    float grade PARAMETER(parameter_unit_one, 0.2F, 5.0F, "Contrast of the paper against its published grade, about the exposure that prints a middle gray") USUAL(0.6F, 2.8F);
    float enlargement PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Size of the print over the film it is made from, by which the frame of the print is larger") USUAL(1.0F, 20.0F);
} imaging_film_printing;

typedef struct SUBJECT(light) imaging_film_projection {
    shading_lamp lamp MEANING("Light the last stage is seen by, stated as that of a stage is");
    float adaptation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lamp's color the eye takes for white");
    float stops PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Light over the one that shows a clear base as white");
    float flare PARAMETER(parameter_unit_one, 0.0F, 0.1F, "Stray light as a share of white") USUAL(0.0F, 0.01F);
    float lens PARAMETER(parameter_unit_micrometer, 0.0F, 100.0F, "Deviation of the core of the spot the projector or scanner lens draws on the film") USUAL(2.0F, 12.0F);
    packed_float2 center PARAMETER(parameter_unit_micrometer, -1.0e+5F, 1.0e+5F, "Brightest place of the lamp from the middle of the frame");
    float falloff PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+6F, "Deviation of the lamp's light over the frame, 0 for an even light") USUAL(0.0F, 1.0e+5F);
} imaging_film_projection;

typedef struct SUBJECT(tone) imaging_film_process {
    imaging_film_stage camera MEANING("Film in the camera, its exposure and its development");
    imaging_film_stage print MEANING("Print film, paper or a scanner that inverts, none to look at the camera film itself");
    imaging_film_printing printing;
    imaging_film_projection projection;
    shading_color_gamut working MEANING("Primaries of the picture, those of Rec.709 where none are stated");
} imaging_film_process;

// --- [PASSES]

typedef enum __attribute__((enum_extensibility(closed))) imaging_film_constant : uint32_t {
    imaging_film_constant_moved MEANING("1 where the exposure reads a spectrum at the places of a frame, which then follows its settings")
} imaging_film_constant;

typedef struct imaging_film_spread {
    packed_float4 deviation MEANING("Deviation in pixels over which each layer spreads, 0 for one that stays");
    float halo MEANING("Share of the light a lens throws into a second, wider spread");
    float halo_width MEANING("Width of that spread against the first, 1 where there is none");
    uint32_t vertical;
} imaging_film_spread;

typedef struct imaging_film_halo {
    packed_float4 shares MEANING("Share of its light the base returns to each layer, through the backing and back");
    float thickness MEANING("Thickness of the base in pixels");
    float index MEANING("Refractive index of the base");
} imaging_film_halo;

typedef struct SUBJECT(tone) imaging_film_exposure {
    imaging_film_light light MEANING("What the picture holds: a color, the exposure of each layer, or a slice for each wavelength with the reflectance or the radiant exposure in J/(m2 um)");
    float shortest PARAMETER(parameter_unit_micrometer, 0.3F, 1.0F, "Wavelength of the first slice");
    float interval PARAMETER(parameter_unit_micrometer, 0.0F, 0.1F, "Step between slices");
    float flicker PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Exposure of this frame over the others, in stops") USUAL(-0.1F, 0.1F);
} imaging_film_exposure;

typedef struct SUBJECT(tone) imaging_film_finish {
    float color PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the film's own color and tone, 0 keeps the color of the picture and takes the texture of the film alone");
} imaging_film_finish;

typedef struct imaging_film {
    shading_texture_table table MEANING("Output of imaging_film_table");
} imaging_film;

static_assert(sizeof(imaging_film_development) == 52U && sizeof(imaging_film_stage) == 3340U && sizeof(imaging_film_printing) == 28U && sizeof(imaging_film_projection) == 108U);
static_assert(sizeof(imaging_film_process) == 6888U && alignof(imaging_film_process) == 4U);
static_assert(sizeof(imaging_film_spread) == 28U && sizeof(imaging_film_halo) == 24U && sizeof(imaging_film_exposure) == 16U && sizeof(imaging_film_finish) == 4U && sizeof(imaging_film) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PUBLISHED_LAWS]

MEANING("Development given against the published one, from its time, temperature, agitation and push") static inline float imaging_film_dose(
    const imaging_film_developer published, const imaging_film_development development) {
    const float seconds = development.seconds > 0.0F ? development.seconds / published.seconds : 1.0F;
    const float temperature = development.temperature > 0.0F ? development.temperature : published.temperature;
    const float thermal = __builtin_expf(published.activation * (1.0F / published.temperature - 1.0F / temperature));
    const float stirred = published.still + (1.0F - published.still) * development.agitation;
    const float dose = seconds * thermal * stirred * __builtin_exp2f(development.push * published.push_step);
    return dose > 0x1p-8F ? dose : 0x1p-8F;
}

MEANING("Contrast of a layer against the published one after a dose of development") static inline float imaging_film_vigor(const float completion, const float dose) {
    return completion > 1.0e-3F ? (1.0F - __builtin_expf(-completion * dose)) / (1.0F - __builtin_expf(-completion)) : dose;
}

MEANING("Crystals that take the dye, those of the development where it states them") static inline imaging_film_image_crystals imaging_film_image(
    const imaging_film_image_crystals published, const imaging_film_development development) {
    return development.image == imaging_film_image_crystals_published ? published : development.image;
}

MEANING("Deviation in um of the cloud one crystal leaves") static inline float imaging_film_cloud_radius(const float mass, const float cloud_density) {
    return mass > 0.0F ? __builtin_sqrtf(mass / (6.2831853F * cloud_density)) : 0.0F;
}

MEANING("Radius in um at which the base returns light that spreads evenly over a hemisphere, for the share of that light inside it") static inline float imaging_film_halation_radius(
    const float thickness, const float share) {
    return 2.0F * thickness * __builtin_sqrtf(share / (1.0F - share));
}

MEANING("Distance at which a spread of that deviation ends, wider with the halo of a lens") static inline float imaging_film_spread_end(const float deviation, const float halo_width) {
    return 3.0F * halo_width * deviation;
}

MEANING("Most image a layer forms in the published development") static inline float imaging_film_ceiling(const imaging_film_characteristic curve) {
    return curve.contrast * (curve.shoulder - curve.toe);
}

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint film_response_row = uint(imaging_film_table_rows) - 1U;
constexpr constant uint film_values_row = film_response_row - 1U;
constexpr constant uint film_curve_width = 960U;
constexpr constant float film_lattice_margin = 0.15F;
constexpr constant float decades_per_stop = 0.30103F;

// --- [TYPES] ---------------------------------------------------------------------------

enum Film_curve_row : uint { film_curve_row_developed = 0U, film_curve_row_image = 1U, film_curve_row_count = 2U };

struct Film_lamp {
    float2 center;
    float falloff;
    float flare;
};

struct Film_process_values {
    metal::float3x4 exposing;
    metal::float3x3 transmitting;
    metal::float3x3 casting;
    float4 aim;
    float4 reciprocity;
    Film_lamp lamp;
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
    static constexpr constant uint count = uint((sizeof(Values) + sizeof(float4) - 1U) / sizeof(float4));

    Values values;
    float4 texels[count];
};

template <typename Texels>
struct Film_table {
    Texels texels;

    // --- [VALUES]

    template <typename Value, size_t Offset>
    [[gnu::always_inline]] auto field(const uint base = 0U) const -> Value {
        return [&]<uint... Next>(metal::integer_sequence<uint, Next...>) __attribute__((always_inline)) {
            return Film_texels<Value>{.texels = {texels.read(uint2(film_curve_width + base + uint(Offset / sizeof(float4)) + Next, film_values_row))...}}.values;
        }(metal::make_integer_sequence<uint, Film_texels<Value>::count>{});
    }

    static constexpr auto stage_base(const imaging_film_stage_kind stage) -> uint { return Film_texels<Film_process_values>::count + uint(stage) * Film_texels<Film_stage_values>::count; }

    auto dyes(const imaging_film_stage_kind stage, const float4 image) const -> float3 { return field<metal::float4x3, __builtin_offsetof(Film_stage_values, dyes)>(stage_base(stage)) * image; }

    // --- [EXPOSURE]

    auto exposed(const float3 color) const -> float4 {
        constexpr float most = float(HALF_MAX);
        return metal::max(field<metal::float3x4, __builtin_offsetof(Film_process_values, exposing)>() * metal::clamp(color, -most, most), 0.0F);
    }

    auto spectral(const imaging_film_light light, const float wavelength) const -> float4 {
        const float place = (wavelength - shading_spectrum_observer_cie_1931.shortest) / shading_spectrum_observer_cie_1931.interval;
        const float low = metal::clamp(metal::floor(place), 0.0F, float(imaging_film_wavelengths - 2));
        const uint first = uint(low) + (light == imaging_film_light_radiance ? uint(imaging_film_wavelengths) : 0U);
        const auto read = [&](const uint at) { return texels.read(uint2(at, film_response_row)); };
        return place > -0.5F && place < float(imaging_film_wavelengths) - 0.5F ? metal::mix(read(first), read(first + 1U), metal::saturate(place - low)) : float4(0.0F);
    }

    auto recorded(const float4 exposure, const float flicker = 0.0F, const float4 before = 0.0F) const -> float4 {
        const float4 taken = metal::max(exposure, 0.0F) * metal::exp2(flicker) * field<float4, __builtin_offsetof(Film_process_values, reciprocity)>() + metal::max(before, 0.0F);
        return metal::min(taken, float(HALF_MAX));
    }

    // --- [CURVES]

    auto along(const imaging_film_stage_kind stage, const Film_curve_row kind, const float4 exposure) const -> float4 {
        const uint row = film_curve_row_count * uint(stage) + kind;
        const float2 range = field<float2, __builtin_offsetof(Film_stage_values, span)>(stage_base(stage));
        const float4 place = metal::saturate((metal::log10(metal::max(exposure, FLT_MIN)) - range.x) / (range.y - range.x)) * float(film_curve_width - 1U);
        const uint4 low = uint4(place);
        const uint4 high = metal::min(low + 1U, film_curve_width - 1U);
        const auto read = [&](const uint4 at) { return lanes_of<imaging_film_layer_limit, float>([&](const int layer) { return texels.read(uint2(at[layer], row))[layer]; }); };
        return metal::mix(read(low), read(high), place - float4(low));
    }

    auto inhibitor(const imaging_film_stage_kind stage, const float4 exposure) const -> float4 {
        const uint base = stage_base(stage);
        const float4 flash = field<float4, __builtin_offsetof(Film_stage_values, flash)>(base);
        return field<metal::float4x4, __builtin_offsetof(Film_stage_values, inhibition)>(base) * along(stage, film_curve_row_developed, exposure + flash);
    }

    auto developed(const imaging_film_stage_kind stage, const float4 exposure, const float4 inhibitor) const -> float4 {
        return along(stage, film_curve_row_image, (exposure + field<float4, __builtin_offsetof(Film_stage_values, flash)>(stage_base(stage))) * metal::exp10(-inhibitor));
    }

    // --- [LATTICES]

    auto interpolated(const uint first, const imaging_film_stage_kind stage, const float3 dye) const -> float4 {
        const float3 at = (safe_div(dye, field<float3, __builtin_offsetof(Film_stage_values, fullest)>(stage_base(stage))) + film_lattice_margin) / (1.0F + 2.0F * film_lattice_margin);
        const float3 place = metal::saturate(at) * float(imaging_film_lattice_points - 1);
        const uint3 low = metal::min(uint3(place), uint(imaging_film_lattice_points - 2));
        return tetrahedral(place - float3(low), [&](const uint3 offset) {
            const uint3 node = low + offset;
            return texels.read(uint2(node.x + node.z * uint(imaging_film_lattice_points), uint(imaging_film_table_rows) + first * uint(imaging_film_lattice_points) + node.y));
        });
    }

    auto printed(const float4 dye, const float4 burn = 0.0F) const -> float4 {
        const float4 aim = field<float4, __builtin_offsetof(Film_process_values, aim)>();
        const float4 light = interpolated(0U, imaging_film_stage_kind_camera, dye.xyz) - dye.w + decades_per_stop * float4(burn.xyz, metal::dot(burn.xyz, float3(1.0F / 3.0F)));
        return metal::min(metal::exp10(aim + metal::exp2(burn.w) * (light - aim)), float(HALF_MAX));
    }

    auto transmitted(const imaging_film_stage_kind stage, const float4 dye) const -> float3 {
        return field<metal::float3x3, __builtin_offsetof(Film_process_values, transmitting)>() * metal::exp10(interpolated(1U, stage, dye.xyz).xyz - dye.w);
    }

    auto projected(const float3 light, const float2 place) const -> float3 {
        const Film_lamp lamp = field<Film_lamp, __builtin_offsetof(Film_process_values, lamp)>();
        const float2 apart = place - lamp.center;
        const float share = lamp.falloff > 0.0F ? metal::exp(-0.5F * metal::length_squared(apart) / (lamp.falloff * lamp.falloff)) : 1.0F;
        return share * (field<metal::float3x3, __builtin_offsetof(Film_process_values, casting)>() * light) * (1.0F - lamp.flare) + lamp.flare;
    }

    auto operator()(const float3 color) const -> float3 {
        const float4 light = recorded(exposed(color));
        const float4 image = developed(imaging_film_stage_kind_camera, light, inhibitor(imaging_film_stage_kind_camera, light));
        const float3 root = interpolated(2U, imaging_film_stage_kind_camera, dyes(imaging_film_stage_kind_camera, image)).xyz;
        return root * root * root;
    }
};

template <typename Texels>
Film_table(Texels) -> Film_table<Texels>;

#endif
