#pragma once

#include "frame.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "stocks.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { film_wavelengths = 109, film_halation_rays = 128 };

PRESET float film_lens_halo_width = 2.3F;

enum { film_table_rows = 5, film_lattice_points = 32, film_table_width = film_lattice_points * film_lattice_points, film_table_height = film_table_rows + 3 * film_lattice_points };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) film_spread_code : uint32_t { film_spread_code_light, film_spread_code_inhibitor, film_spread_code_lens } film_spread_code;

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
    float enlargement PARAMETER(parameter_unit_one, 0.1F, 100.0F, "Size of the print over the film it is made from, by which the frame of the print is larger") USUAL(1.0F, 20.0F);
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

typedef struct Film_tables {
    Film_stage camera;
    Film_stage print MEANING("Print film, paper or a scanner that inverts, none to look at the camera film itself");
    Film_printing printing;
    Film_projection projection;
    metal_working_gamut working MEANING("Primaries of the picture");
} Film_tables;

// --- [PASSES]

typedef struct Film_spread {
    Film_frame frame;
    film_spread_code cause;
    uint32_t vertical;
} Film_spread;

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
static_assert(sizeof(Film_tables) == 7660U && alignof(Film_tables) == 4U);
static_assert(sizeof(Film_spread) == 52U && sizeof(Film_exposure) == 16U && sizeof(Film_finish) == 4U && sizeof(Film_parameters) == 8U);

// --- [DEFAULTS]

PRESET Film_development film_development_published = {.image = film_image_code_published, .agitation = 1.0F, .inhibition = 1.0F, .tint = {1.0F, 1.0F, 1.0F}, .tone = {1.0F, 1.0F, 1.0F}};
PRESET Film_stage film_stage_metered = {.crystal_size = 1.0F, .halation_size = 1.0F, .backing = 1.0F, .development = film_development_published};
PRESET Film_printing film_printing_timed = {.timing = 1.0F, .tracking = 0.8F, .grade = 1.0F, .enlargement = 1.0F};
PRESET Film_projection film_projection_xenon = {.lamp = {.temperature = 5400.0F}, .adaptation = 1.0F, .flare = 0.002F, .lens = 3.7F};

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

MEANING("Deviation in um over which by-products of development spread, wider in a bath nothing stirs") static inline float film_inhibitor_reach(
    const float published, const Film_development development) {
    return published * (1.0F + 3.0F * (1.0F - development.agitation));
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

MEANING("Most image each layer of a stock forms in its published development") static inline packed_float4 film_ceilings(const Film_stock stock) {
    const packed_float4 most = {film_ceiling(stock.layers[0].curve), film_ceiling(stock.layers[1].curve), film_ceiling(stock.layers[2].curve), film_ceiling(stock.layers[3].curve)};
    return most;
}

#ifdef __METAL_VERSION__

// --- [SPREAD]

constexpr constant uint spread_taps = 64U;

struct Film_spread_profile {
    float4 deviation;
    float halo_fraction;

    auto stride() const -> float { return metal::max(metal::ceil(reach() / float(spread_taps)), 1.0F); }

    auto reach() const -> float {
        return metal::ceil(film_spread_end(metal::max(metal::max3(deviation.x, deviation.y, deviation.z), deviation.w), halo_fraction > 0.0F ? film_lens_halo_width : 1.0F));
    }

    auto operator()(const uint tap) const -> float4 {
        const float apart = stride() * float(tap + 1U);
        const auto bell = [&](const float4 width) { return metal::exp(-0.5F * apart * apart / (width * width + texel_variance)); };
        return metal::select(float4(0.0F), metal::mix(bell(deviation), bell(film_lens_halo_width * deviation), halo_fraction), deviation > 0.0F);
    }

    static constexpr constant float texel_variance = 1.0F / 12.0F;
};

template <typename Read, typename Weights>
static inline auto convolve_film_line(const Read read, const Film_spread_profile spot, const Weights weights) -> float4 {
    const float stride = spot.stride();
    const metal::float2x4 held = fold(Steps<spread_taps>(spot.reach() / stride), metal::float2x4(read(0), float4(1.0F)), [&](const uint tap, const metal::float2x4 sum) {
        const float4 weight = weights[tap];
        const int apart = int(stride) * int(tap + 1U);
        return sum + metal::float2x4(weight * (read(apart) + read(-apart)), 2.0F * weight);
    });
    return held[0] / held[1];
}

// --- [SPECTRA]

static inline auto spectral_value(const constant Film_spectrum& held, const float wavelength) -> float {
    return held.count > 1U ? spectral_values(&held.values[0], int(held.count), {held.shortest, held.interval}, Wavelengths{wavelength, 0.0F}).x : 0.0F;
}

static inline auto covered_value(const constant Film_spectrum& held, const float wavelength) -> float {
    const float place = (wavelength - held.shortest) / held.interval;
    return place > -0.5F && place < float(held.count) - 0.5F ? spectral_value(held, wavelength) : 0.0F;
}

static inline auto colored_density(const float3 color, const float wavelength) -> float {
    constexpr float darkest = 1.0e-4F;
    const float3 share = spectral_rows(primary_spectra, primary_grid, Wavelengths{wavelength, 0.0F})[0];
    return -metal::log10(metal::max(metal::dot(share, color), darkest));
}

struct Film_response {
    float4 light;
    float4 density;
};

// --- [SENSITOMETRY]

template <typename Below>
static inline auto bisect_exposure(const float4 low, const float4 high, const Below below) -> float4 {
    const metal::float2x4 found = fold(Steps<24U>(), metal::float2x4(low, high), [&](const uint, const metal::float2x4 held) {
        const float4 middle = 0.5F * (held[0] + held[1]);
        const bool4 under = below(middle);
        return metal::float2x4(metal::select(held[0], middle, under), metal::select(middle, held[1], under));
    });
    return 0.5F * (found[0] + found[1]);
}

struct Film_curve {
    const constant Film_stock* stock;
    Film_development development;
    float grade = 1.0F;
    float4 pivot = 0.0F;

    // --- [LAYERS]

    template <auto Member>
    auto term() const -> float4 {
        return lanes_of<film_layer_limit, float>([&](const int layer) { return stock->layers[layer].*Member; });
    }

    template <auto Member>
    auto knee() const -> float4 {
        return lanes_of<film_layer_limit, float>([&](const int layer) { return stock->layers[layer].curve.*Member; });
    }

    auto forming() const -> metal::float4x3 {
        const auto formed = [&](const int layer) { return float3(stock->layers[layer].dyes) * float(stock->layers[layer].curve.contrast > 0.0F); };
        return {formed(0), formed(1), formed(2), formed(3)};
    }

    auto recording() const -> float4 { return float4(float3(1.0F) * forming() > 0.0F); }

    auto dyes(const float4 image) const -> float3 { return forming() * image; }

    auto depths() const -> float3 {
        const metal::float4x3 formed = forming();
        return safe_div(formed * term<&Film_layer::depth>(), formed * float4(1.0F), float3(stock->layers[0].depth));
    }

    auto mean(const float4 image) const -> float { return safe_div(metal::dot(image, recording()), metal::dot(recording(), float4(1.0F))); }

    // --- [DEVELOPMENT]

    auto image() const -> film_image_code { return development.image == film_image_code_published ? stock->image : development.image; }

    auto unexposed() const -> bool { return image() == film_image_code_unexposed; }

    auto dose() const -> float { return film_dose(stock->developer, development); }

    auto vigor() const -> float4 {
        return lanes_of<film_layer_limit, float>([&, given = dose()](const int layer) { return film_vigor(stock->layers[layer].completion, given); });
    }

    auto speed() const -> float { return stock->developer.speed_gain * metal::log2(dose()); }

    auto contrast() const -> float4 { return vigor() * knee<&Film_characteristic::contrast>(); }

    auto shoulder() const -> float4 {
        const float4 toe = knee<&Film_characteristic::toe>();
        const float4 published = knee<&Film_characteristic::shoulder>();
        return unexposed() ? toe + (published - toe) / vigor() : published;
    }

    auto gain() const -> float4 { return unexposed() ? float4(1.0F) : vigor(); }

    auto ceiling() const -> float4 {
        return gain() * lanes_of<film_layer_limit, float>([&](const int layer) { return film_ceiling(stock->layers[layer].curve); });
    }

    auto developed(const float4 exposure) const -> float4 {
        const float4 seen = pivot + grade * (exposure - pivot) + speed();
        const auto bend = [&](const float4 from, const float4 width) {
            const float4 past = seen - from;
            return metal::max(past, 0.0F) + width * metal::log(1.0F + metal::exp(-safe_div(metal::abs(past), width)));
        };
        const float4 rising = bend(knee<&Film_characteristic::toe>(), knee<&Film_characteristic::toe_width>());
        return contrast() * metal::max(rising - bend(shoulder(), knee<&Film_characteristic::shoulder_width>()), 0.0F);
    }

    auto operator()(const float4 exposure) const -> float4 {
        const float4 exposed = developed(exposure);
        return unexposed() ? metal::max(ceiling() - exposed, 0.0F) : exposed;
    }

    auto span() const -> float2 {
        constexpr float tails = 8.0F;
        const bool4 held = knee<&Film_characteristic::contrast>() > 0.0F;
        const auto given = [&](const float4 seen) { return pivot + (seen - speed() - pivot) / grade; };
        const float4 low = metal::select(float4(INFINITY), given(knee<&Film_characteristic::toe>() - tails * knee<&Film_characteristic::toe_width>()), held);
        const float4 high = metal::select(float4(-INFINITY), given(shoulder() + tails * knee<&Film_characteristic::shoulder_width>()), held);
        return float2(metal::min(metal::min3(low.x, low.y, low.z), low.w), metal::max(metal::max3(high.x, high.y, high.z), high.w));
    }

    auto inverse(const float4 image) const -> float4 {
        const float2 range = span();
        const float rising = unexposed() ? -1.0F : 1.0F;
        return bisect_exposure(float4(range.x), float4(range.y), [&](const float4 exposure) { return rising * ((*this)(exposure)-image) < 0.0F; });
    }

    // --- [INHIBITION]

    auto inhibition() const -> metal::float4x4 {
        const auto lost = [&](const int layer) { return development.inhibition * float4(stock->layers[layer].inhibition); };
        return {lost(0), lost(1), lost(2), lost(3)};
    }

    auto released() const -> metal::float4x4 { return inhibition() + metal::float4x4((1.0F - development.agitation) * stock->developer.exhaustion); }

    auto inhibitor_reach() const -> float { return film_inhibitor_reach(stock->inhibitor_reach, development); }

    auto compensated(const float4 target) const -> float4 {
        const metal::float4x4 lost = inhibition();
        const float4 most = lost * ceiling();
        const auto left = [&](const float4 exposure) {
            return lanes_of<film_layer_limit, float>([&](const int layer) { return exposure[layer] - (lost * developed(float4(exposure[layer])))[layer]; });
        };
        const float widest = metal::max(metal::max3(most.x, most.y, most.z), most.w);
        return (*this)(widest > 0.0F ? bisect_exposure(target, target + widest, [&](const float4 exposure) { return left(exposure) < target; }) : target);
    }

    // --- [LIGHT]

    auto sensitivity(const float wavelength) const -> float4 {
        return lanes_of<film_layer_limit, float>([&](const int layer) { return covered_value(stock->layers[layer].sensitivity, wavelength); });
    }

    auto response(const float wavelength, const float4 light) const -> Film_response {
        const float toned = colored_density(development.tone, wavelength);
        const float3 absorbed = lanes_of<film_dye_count, float>([&](const int dye) { return spectral_value(stock->dyes[dye], wavelength); });
        return {light, float4(absorbed + toned, spectral_value(stock->support.density, wavelength) + colored_density(development.tint, wavelength))};
    }

    auto passed(const float4 density) const -> float4 {
        constexpr float returned = 0.6F;
        constexpr float straight = 2.13F;
        constexpr float diffuse = 3.4F;
        const float white = stock->support.reflectance;
        const float body = white / (1.0F - returned + returned * white);
        const auto reflected = [&] { return (1.0F - returned) * body * metal::exp10(-straight * density) / (1.0F - returned * body * metal::exp10(-diffuse * density)); };
        return white > 0.0F ? reflected() : metal::exp10(-density);
    }

    auto silver(const float3 dye) const -> float {
        const float3 taken = float3(forming() * float4(1.0F) > 0.0F);
        const float3 left = unexposed() ? dyes(ceiling()) : dye;
        return development.retained_silver * safe_div(metal::dot(left, taken), metal::dot(taken, float3(1.0F)));
    }
};

// --- [CRYSTALS]

struct Film_crystals {
    metal::float3x4 mass;
    metal::float3x4 share;
    float4 ceiling;
    float4 fog;
    float size_spread;
    float cloud_density;
    bool unexposed;

    [[gnu::always_inline]] static auto of(const Film_curve film) -> Film_crystals { return of(film.stock->grain, film.gain(), film.ceiling(), film.unexposed()); }

    [[gnu::always_inline]] static auto of(const Film_granularity grain, const float4 gain, const float4 ceiling, const bool unexposed) -> Film_crystals {
        const auto mass = [&](const int speed) { return gain * lanes_of<film_layer_limit, float>([&](const int layer) { return grain.layers[layer].speeds[speed].mass; }); };
        const auto part = [&](const int speed) { return lanes_of<film_layer_limit, float>([&](const int layer) { return grain.layers[layer].speeds[speed].share; }); };
        const float4 whole = part(0) + part(1) + part(2);
        const auto share = [&](const int speed) { return safe_div(part(speed), whole); };
        return {
            {mass(0), mass(1), mass(2)},
            {share(0), share(1), share(2)},
            ceiling,
            gain * gain * lanes_of<film_layer_limit, float>([&](const int layer) { return grain.layers[layer].fog; }),
            grain.size_spread,
            grain.cloud_density,
            unexposed
        };
    }

    [[gnu::always_inline]] auto formed(const float4 image) const -> metal::float3x4 {
        const float4 filled = metal::saturate(safe_div(image, ceiling));
        const float4 developed = unexposed ? 1.0F - filled : filled;
        const float4 waiting = 1.0F - metal::saturate(safe_div(developed, 2.0F * share[0], float4(1.0F)));
        const float4 late = metal::saturate(safe_div(developed - 1.0F + 2.0F * share[2], 2.0F * share[2]));
        const float4 fast = 1.0F - waiting * waiting;
        const float4 slow = late * late;
        const float4 medium = metal::saturate(safe_div(developed - share[0] * fast - share[2] * slow, share[1]));
        const auto taken = [&](const float4 exposed) { return unexposed ? 1.0F - exposed : exposed; };
        return {taken(fast), taken(medium), taken(slow)};
    }

    [[gnu::always_inline]] auto size_variance() const -> float { return metal::exp(size_spread * size_spread) - 1.0F; }

    [[gnu::always_inline]] auto clear(const float4 image) const -> float4 { return fog * (1.0F - metal::saturate(safe_div(image, ceiling))); }

    [[gnu::always_inline]] auto cloud(const int speed) const -> float4 {
        return lanes_of<film_layer_limit, float>([&](const int layer) { return film_cloud_radius(mass[speed][layer], cloud_density); });
    }
};

// --- [LOOKUP_TABLES]

enum Film_entry : uint {
    film_entry_exposing = 0U,
    film_entry_transmitting = 3U,
    film_entry_casting = 6U,
    film_entry_lamp = 9U,
    film_entry_aim = 10U,
    film_entry_reciprocity = 11U,
    film_entry_stages = 12U
};

enum Film_stage_entry : uint {
    film_stage_entry_span = 0U,
    film_stage_entry_ceiling = 1U,
    film_stage_entry_mass = 2U,
    film_stage_entry_share = 5U,
    film_stage_entry_fog = 8U,
    film_stage_entry_inhibition = 9U,
    film_stage_entry_spread = 13U,
    film_stage_entry_halation = 16U,
    film_stage_entry_depth = 17U,
    film_stage_entry_support = 18U,
    film_stage_entry_dyes = 19U,
    film_stage_entry_flash = 23U,
    film_stage_entry_fullest = 24U,
    film_stage_entry_count = 25U
};

enum Film_curve_row : uint { film_curve_row_developed = 0U, film_curve_row_image = 1U, film_curve_row_count = 2U };

constexpr constant uint film_entry_row = 3U;
constexpr constant uint film_response_row = 4U;
constexpr constant uint film_curve_width = 960U;
constexpr constant float film_lattice_margin = 0.15F;
constexpr constant float decades_per_stop = 0.30103F;

template <typename Texels>
struct Film_table {
    Texels texels;

    // --- [ENTRIES]

    auto entry(const uint at) const -> float4 { return texels.read(uint2(film_curve_width + at, film_entry_row)); }

    auto entry(const film_stage_code stage, const uint at) const -> float4 { return entry(film_entry_stages + film_stage_entry_count * uint(stage) + at); }

    auto columns(const film_stage_code stage, const uint at) const -> metal::float3x4 { return {entry(stage, at), entry(stage, at + 1U), entry(stage, at + 2U)}; }

    [[gnu::always_inline]] auto crystals(const film_stage_code stage) const -> Film_crystals {
        const float2 law = entry(stage, film_stage_entry_span).zw;
        return {
            columns(stage, film_stage_entry_mass),
            columns(stage, film_stage_entry_share),
            entry(stage, film_stage_entry_ceiling),
            entry(stage, film_stage_entry_fog),
            law.y,
            law.x,
            entry(stage, film_stage_entry_support).z > 0.0F
        };
    }

    auto spread(const film_stage_code stage, const film_spread_code cause) const -> Film_spread_profile {
        constexpr float lens_halo_fraction = 0.25F;
        return {entry(stage, film_stage_entry_spread + uint(cause)), cause == film_spread_code_lens ? lens_halo_fraction : 0.0F};
    }

    auto returned(const film_stage_code stage) const -> float4 { return entry(stage, film_stage_entry_halation); }

    auto support(const film_stage_code stage) const -> float2 { return entry(stage, film_stage_entry_support).xy; }

    auto depths(const film_stage_code stage) const -> float3 { return entry(stage, film_stage_entry_depth).xyz; }

    auto dyes(const film_stage_code stage, const float4 image) const -> float3 {
        const auto formed = [&](const uint layer) { return entry(stage, film_stage_entry_dyes + layer).xyz; };
        return metal::float4x3(formed(0U), formed(1U), formed(2U), formed(3U)) * image;
    }

    // --- [EXPOSURE]

    auto exposed(const float3 color) const -> float4 {
        constexpr float most = float(HALF_MAX);
        const metal::float3x4 layers{entry(film_entry_exposing), entry(film_entry_exposing + 1U), entry(film_entry_exposing + 2U)};
        return metal::max(layers * metal::clamp(color, -most, most), 0.0F);
    }

    auto spectral(const film_light_code light, const float wavelength) const -> float4 {
        const float place = (wavelength - cie_1931_observer.shortest) / cie_1931_observer.interval;
        const float low = metal::clamp(metal::floor(place), 0.0F, float(film_wavelengths - 2));
        const uint first = uint(low) + (light == film_light_code_radiance ? uint(film_wavelengths) : 0U);
        const auto read = [&](const uint at) { return texels.read(uint2(at, film_response_row)); };
        return place > -0.5F && place < float(film_wavelengths) - 0.5F ? metal::mix(read(first), read(first + 1U), metal::saturate(place - low)) : float4(0.0F);
    }

    auto recorded(const float4 exposure, const float flicker = 0.0F, const float4 held = 0.0F) const -> float4 {
        const float4 taken = metal::max(exposure, 0.0F) * metal::exp2(flicker) * entry(film_entry_reciprocity) + metal::max(held, 0.0F);
        return metal::min(taken, float(HALF_MAX));
    }

    // --- [CURVES]

    auto along(const film_stage_code stage, const Film_curve_row kind, const float4 exposure) const -> float4 {
        const uint row = film_curve_row_count * uint(stage) + kind;
        const float2 range = entry(stage, film_stage_entry_span).xy;
        const float4 place = metal::saturate((metal::log10(metal::max(exposure, FLT_MIN)) - range.x) / (range.y - range.x)) * float(film_curve_width - 1U);
        const uint4 low = uint4(place);
        const uint4 high = metal::min(low + 1U, film_curve_width - 1U);
        const auto read = [&](const uint4 at) { return lanes_of<film_layer_limit, float>([&](const int layer) { return texels.read(uint2(at[layer], row))[layer]; }); };
        return metal::mix(read(low), read(high), place - float4(low));
    }

    auto flashed(const film_stage_code stage, const float4 exposure) const -> float4 { return exposure + entry(stage, film_stage_entry_flash); }

    auto inhibitor(const film_stage_code stage, const float4 exposure) const -> float4 {
        const auto lost = [&](const uint layer) { return entry(stage, film_stage_entry_inhibition + layer); };
        return metal::float4x4(lost(0U), lost(1U), lost(2U), lost(3U)) * along(stage, film_curve_row_developed, flashed(stage, exposure));
    }

    auto developed(const film_stage_code stage, const float4 exposure, const float4 inhibitor) const -> float4 {
        return along(stage, film_curve_row_image, flashed(stage, exposure) * metal::exp10(-inhibitor));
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
        const float3 filled = safe_div(dye, entry(stage, film_stage_entry_fullest).xyz);
        return lattice(first, (filled + film_lattice_margin) / (1.0F + 2.0F * film_lattice_margin));
    }

    auto printed(const float4 dye, const float4 burn = 0.0F) const -> float4 {
        const float4 aim = entry(film_entry_aim);
        const float4 light = interpolated(0U, film_stage_code_camera, dye.xyz) - dye.w + decades_per_stop * float4(burn.xyz, metal::dot(burn.xyz, float3(1.0F / 3.0F)));
        return metal::min(metal::exp10(aim + metal::exp2(burn.w) * (light - aim)), float(HALF_MAX));
    }

    auto primaries(const uint first) const -> metal::float3x3 { return {entry(first).xyz, entry(first + 1U).xyz, entry(first + 2U).xyz}; }

    auto transmitted(const film_stage_code stage, const float4 dye) const -> float3 { return primaries(film_entry_transmitting) * metal::exp10(interpolated(1U, stage, dye.xyz).xyz - dye.w); }

    auto projected(const float3 light, const float2 place) const -> float3 {
        const float4 lamp = entry(film_entry_lamp);
        const float2 apart = place - lamp.xy;
        const float share = lamp.z > 0.0F ? metal::exp(-0.5F * metal::length_squared(apart) / (lamp.z * lamp.z)) : 1.0F;
        return share * (primaries(film_entry_casting) * light) * (1.0F - lamp.w) + lamp.w;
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
