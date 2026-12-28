#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/color/spectra.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { film_lattice_points = 32, film_table_width = film_lattice_points * film_lattice_points, film_table_height = 4 + 3 * film_lattice_points };

enum { film_illuminant_samples = 81 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum film_stock_code : uint32_t {
    film_stock_code_none,
    film_stock_code_vision3_500t,
    film_stock_code_vision3_250d,
    film_stock_code_ektachrome_100d,
    film_stock_code_portra_400,
    film_stock_code_ektar_100,
    film_stock_code_tri_x_400,
    film_stock_code_vision_2383,
    film_stock_code_measured
} film_stock_code;

typedef enum film_stage_code : uint32_t { film_stage_code_camera, film_stage_code_print } film_stage_code;

typedef enum film_spread_code : uint32_t { film_spread_code_light, film_spread_code_inhibitor, film_spread_code_lens } film_spread_code;

typedef struct Film_band {
    float peak PARAMETER(parameter_unit_micrometer, 0.3F, 0.8F, "Wavelength of the peak");
    float shorter PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+6F, "Deviation toward shorter wavelengths");
    float longer PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+6F, "Deviation toward longer wavelengths");
    float height PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Value at the peak");
} Film_band;

typedef struct Film_characteristic {
    float toe MEANING("Log exposure in lux seconds where the straight line starts");
    float shoulder MEANING("Log exposure in lux seconds where it ends");
    float contrast PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Dye formed for a tenfold exposure on the straight line");
    float toe_width PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Log exposure over which the toe bends");
    float shoulder_width PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Log exposure over which the shoulder bends");
} Film_characteristic;

typedef struct Film_coating {
    Film_band dye MEANING("Density of a unit of dye, as the sum of two bands")[2];
    packed_float3 inhibition MEANING("Log exposure the red, green and blue layers lose for a unit of dye formed here, negative in a reversal stock");
    float depth PARAMETER(parameter_unit_micrometer, 0.0F, 200.0F, "Depth of its underside below the surface");
    float halation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its light that a clear base returns to it");
    float push_contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Contrast gained for a stop of longer development");
} Film_coating;

typedef struct Film_layer {
    Film_coating coating MEANING("Dye and place of the layer, alike in the stocks of one family");
    Film_band sensitivity MEANING("Sensitivity to energy, 1 at its peak, as the sum of two bands")[2];
    Film_characteristic curve;
    packed_float3 crystals MEANING("Dye one crystal forms times its area in um2, for the fast, medium and slow crystals");
    float fog MEANING("Variance of the clear layer times its area in um2, which fades as the layer fills");
    float scatter PARAMETER(parameter_unit_micrometer, 0.0F, 100.0F, "Deviation of the light spread inside the layer");
} Film_layer;

typedef struct Film_family {
    float size_spread PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Deviation of the logarithm of crystal area among crystals of one speed");
    float cloud_density PARAMETER(parameter_unit_one, 0.01F, 4.0F, "Density at the center of one dye cloud, which sets its radius");
    float inhibitor_reach PARAMETER(parameter_unit_micrometer, 0.0F, 100.0F, "Deviation of the inhibitor that spreads from developing crystals");
    float push_speed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Log exposure of speed gained for a stop of longer development");
    float base PARAMETER(parameter_unit_micrometer, 10.0F, 500.0F, "Thickness of the base");
    float base_index PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Refractive index of the base");
} Film_family;

typedef struct Film_stock {
    Film_layer layers MEANING("Layers that record red, green and blue and form cyan, magenta and yellow dye")[3];
    Film_band masks MEANING("Density of the colored couplers left in clear film")[2];
    float floor PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Density of the base and fog at every wavelength");
    float middle_exposure MEANING("Log exposure in lux seconds a meter gives an 18 percent gray");
    float balance PARAMETER(parameter_unit_kelvin, 2000.0F, 25000.0F, "Light under which the layers record gray alike");
    float antihalation PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Density of the backing that light crosses before it returns");
    Film_family family MEANING("Crystals, developer and base the stocks of one family share");
    uint32_t reversal MEANING("1 for a stock whose dye falls as exposure rises, its curves stated over the negative of log exposure");
} Film_stock;

typedef struct Film_development {
    float push PARAMETER(parameter_unit_one, -2.0F, 4.0F, "Longer development, shorter below 0, in stops") USUAL(-1.0F, 2.0F);
    float retained_silver PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Silver left beside the dye when the bleach is skipped");
    float inhibition PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Separation of colors by inhibitors between layers against the published stock, whose gray scale holds") USUAL(0.0F, 1.5F);
} Film_development;

typedef struct Film_tables {
    film_stock_code camera MEANING("Stock in the camera. A measured stock follows the record");
    film_stock_code print MEANING("Stock the camera film is printed on, none to look through the camera film itself");
    float exposure PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Exposure over the metered one, in stops") USUAL(-2.0F, 4.0F);
    float illuminant PARAMETER(parameter_unit_kelvin, 0.0F, 25000.0F, "Light of the scene, 0 for the light the stock is balanced for") USUAL(2000.0F, 10000.0F);
    float flash PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Even light given to the camera film as a share of middle gray") USUAL(0.0F, 0.1F);
    float backing PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Antihalation backing of the camera film against the published stock, 0 once it is removed");
    Film_development negative;
    Film_development positive;
    packed_float3 printer_points PARAMETER(parameter_unit_one, -25.0F, 25.0F, "Red, green and blue printer lights over the timed ones, 12 points to a stop");
    float timing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the exposure and color error of a gray card that the printer lights correct");
    float tracking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the drift from gray between shadows and highlights that the printer or scanner corrects");
    float lamp PARAMETER(parameter_unit_kelvin, 2000.0F, 10000.0F, "Light of the projector") USUAL(3200.0F, 6500.0F);
    float adaptation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lamp's color the eye takes for white");
    float projection PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Light of the projector over the one that shows clear film as white, in stops");
    float flare PARAMETER(parameter_unit_one, 0.0F, 0.1F, "Stray light on the screen as a share of white") USUAL(0.0F, 0.01F);
    float lens PARAMETER(parameter_unit_micrometer, 0.0F, 100.0F, "Deviation of the core of the spot the projector or scanner lens draws on the film") USUAL(2.0F, 12.0F);
    metal_working_gamut working MEANING("Primaries of the picture");
} Film_tables;

typedef struct Film_illuminant {
    uint32_t measured MEANING("Use the sampled spectrum in place of the lamp temperature");
    float power MEANING("Relative spectral power every 5 nm from 380 through 780 nm")[film_illuminant_samples];
} Film_illuminant;

typedef struct Film_lab_stage {
    float exposure_seconds PARAMETER(parameter_unit_second, 0.0F, 1.0e+5F, "Duration of the exposure");
    float exposure_reference PARAMETER(parameter_unit_second, 0.0F, 1.0e+5F, "Duration at which the sensitometric curve was measured, zero to omit reciprocity correction");
    packed_float3 reciprocity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Loss exponent for red, green, and blue layers, zero for ideal reciprocity");
    float development_seconds PARAMETER(parameter_unit_second, 0.0F, 1.0e+5F, "Time the film spends in the developer");
    float development_reference PARAMETER(parameter_unit_second, 0.0F, 1.0e+5F, "Development time of the sensitometric curve, zero to use the published development");
    float temperature PARAMETER(parameter_unit_kelvin, 250.0F, 400.0F, "Temperature of the developer");
    float temperature_reference PARAMETER(parameter_unit_kelvin, 250.0F, 400.0F, "Developer temperature of the sensitometric curve");
    float activation_over_gas_constant PARAMETER(parameter_unit_kelvin, 0.0F, 2.0e+4F, "Activation energy per mole divided by the gas constant");
    float agitation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Relative replenishment at the emulsion surface, one for a continuously renewed bath");
} Film_lab_stage;

typedef struct Film_lab {
    Film_illuminant scene;
    Film_illuminant printer;
    Film_illuminant projector;
    Film_lab_stage camera;
    Film_lab_stage print;
} Film_lab;

typedef struct Film_format {
    float pixel PARAMETER(parameter_unit_micrometer, 0.05F, 500.0F, "Width of a pixel on the film, the width of the frame over the pixels across it") USUAL(1.0F, 25.0F);
    film_stage_code stage;
} Film_format;

typedef struct Film_spread {
    Film_format format;
    film_spread_code cause;
    uint32_t vertical;
} Film_spread;

typedef struct Film_exposure {
    float flicker PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Exposure of this frame over the others, in stops") USUAL(-0.1F, 0.1F);
} Film_exposure;

typedef struct Film_parameters {
    metal_table_texture table MEANING("Output of film_tables");
} Film_parameters;

static_assert(sizeof(Film_band) == 16U && sizeof(Film_characteristic) == 20U && sizeof(Film_coating) == 56U && sizeof(Film_layer) == 128U && sizeof(Film_family) == 24U);
static_assert(sizeof(Film_stock) == 460U && alignof(Film_stock) == 4U);
static_assert(sizeof(Film_development) == 12U && sizeof(Film_tables) == 160U && alignof(Film_tables) == 4U);
static_assert(sizeof(Film_illuminant) == 328U && sizeof(Film_lab_stage) == 44U && sizeof(Film_lab) == 1072U);
static_assert(sizeof(Film_format) == 8U && sizeof(Film_spread) == 16U && sizeof(Film_exposure) == 4U && sizeof(Film_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [SPREAD]

constexpr constant uint spread_taps = 64U;

struct Film_spread_profile {
    float3 deviation;
    float halo_fraction;

    auto stride() const -> float { return metal::max(metal::ceil(reach() / float(spread_taps)), 1.0F); }

    auto reach() const -> float {
        constexpr float extent = 3.0F;
        return metal::ceil(extent * (halo_fraction > 0.0F ? halo_width_scale : 1.0F) * metal::max3(deviation.x, deviation.y, deviation.z));
    }

    auto operator()(const uint tap) const -> packed_float3 {
        const float apart = stride() * float(tap + 1U);
        const auto bell = [&](const float3 width) { return metal::exp(-0.5F * apart * apart / (width * width + texel_variance)); };
        return metal::select(float3(0.0F), metal::mix(bell(deviation), bell(halo_width_scale * deviation), halo_fraction), deviation > 0.0F);
    }

    static constexpr constant float halo_width_scale = 2.3F;
    static constexpr constant float texel_variance = 1.0F / 12.0F;
};

template <typename Read, typename Weights>
static inline auto convolve_film_line(const Read read, const Film_spread_profile spot, const Weights weights) -> float3 {
    const float stride = spot.stride();
    const metal::float2x3 held = fold(Steps<spread_taps>(spot.reach() / stride), metal::float2x3(read(0), float3(1.0F)), [&](const uint tap, const metal::float2x3 sum) {
        const float3 weight = weights[tap];
        const int apart = int(stride) * int(tap + 1U);
        return sum + metal::float2x3(weight * (read(apart) + read(-apart)), 2.0F * weight);
    });
    return held[0] / held[1];
}

// --- [SENSITOMETRY]

template <typename Bands>
static inline auto band_sum(const Bands bands, const float wavelength) -> float {
    const auto band = [&](const Film_band held) {
        const float apart = wavelength - held.peak;
        const float turns = safe_div(apart, apart < 0.0F ? held.shorter : held.longer);
        return held.height * metal::exp(-0.5F * turns * turns);
    };
    return band(bands[0]) + band(bands[1]);
}

template <typename Read>
static inline auto layered(const Read read) -> float3 {
    return float3(read(0), read(1), read(2));
}

template <typename Below>
static inline auto bisect_exposure(const float3 low, const float3 high, const Below below) -> float3 {
    const metal::float2x3 found = fold(Steps<24U>(), metal::float2x3(low, high), [&](const uint, const metal::float2x3 held) {
        const float3 middle = 0.5F * (held[0] + held[1]);
        const bool3 under = below(middle);
        return metal::float2x3(metal::select(held[0], middle, under), metal::select(middle, held[1], under));
    });
    return 0.5F * (found[0] + found[1]);
}

struct Film_response {
    float3 light;
    float3 absorption;

    auto operator()(const float3 dye) const -> float3 { return light * metal::exp10(-metal::dot(absorption, dye)); }
};

struct Film_curve {
    const constant Film_stock* stock;
    Film_development development;
    float activity = 1.0F;

    template <auto Member>
    auto term() const -> float3 {
        return layered([&](const int layer) { return stock->layers[layer].curve.*Member; });
    }

    auto used() const -> float3 { return float3(term<&Film_characteristic::contrast>() > 0.0F); }

    auto depths() const -> float3 {
        const float3 states = used();
        return layered([&](const int channel) { return stock->layers[states[channel] > 0.0F ? channel : 0].coating.depth; });
    }

    auto mean(const float3 dye) const -> float3 { return metal::dot(dye, used()) / metal::max(metal::dot(used(), float3(1.0F)), 1.0F); }

    auto contrast() const -> float3 {
        const float3 gain = layered([&](const int layer) { return stock->layers[layer].coating.push_contrast; });
        return activity * metal::max(1.0F + gain * development.push, 0.0F) * term<&Film_characteristic::contrast>();
    }

    auto ceiling() const -> float3 { return contrast() * (term<&Film_characteristic::shoulder>() - term<&Film_characteristic::toe>()); }

    auto speed() const -> float { return stock->family.push_speed * development.push; }

    auto sense() const -> float { return stock->reversal != 0U ? -1.0F : 1.0F; }

    auto operator()(const float3 exposure) const -> float3 {
        const auto bend = [&](const float3 knee, const float3 width) {
            const float3 past = sense() * (exposure + speed()) - knee;
            return metal::max(past, 0.0F) + width * metal::log(1.0F + metal::exp(-safe_div(metal::abs(past), width)));
        };
        const float3 rising = bend(term<&Film_characteristic::toe>(), term<&Film_characteristic::toe_width>());
        return contrast() * metal::max(rising - bend(term<&Film_characteristic::shoulder>(), term<&Film_characteristic::shoulder_width>()), 0.0F);
    }

    auto span() const -> float2 {
        constexpr float tails = 8.0F;
        const bool3 held = used() > 0.0F;
        const float3 low = metal::select(float3(INFINITY), term<&Film_characteristic::toe>() - tails * term<&Film_characteristic::toe_width>(), held);
        const float3 high = metal::select(float3(-INFINITY), term<&Film_characteristic::shoulder>() + tails * term<&Film_characteristic::shoulder_width>(), held);
        const float2 ends(metal::min3(low.x, low.y, low.z), metal::max3(high.x, high.y, high.z));
        return (sense() < 0.0F ? -ends.yx : ends) - speed();
    }

    auto inverse(const float3 dye) const -> float3 {
        const float2 range = span();
        return bisect_exposure(float3(range.x), float3(range.y), [&](const float3 exposure) { return sense() * ((*this)(exposure)-dye) < 0.0F; });
    }

    // --- [INHIBITION]

    auto inhibition() const -> metal::float3x3 {
        const auto lost = [&](const int layer) { return development.inhibition * float3(stock->layers[layer].coating.inhibition); };
        return {lost(0), lost(1), lost(2)};
    }

    auto compensated(const float3 target) const -> float3 {
        const metal::float3x3 lost = inhibition();
        const float3 most = metal::float3x3(metal::abs(lost[0]), metal::abs(lost[1]), metal::abs(lost[2])) * ceiling();
        const auto left = [&](const float3 exposure) { return layered([&](const int layer) { return exposure[layer] - (lost * (*this)(float3(exposure[layer])))[layer]; }); };
        const float span = metal::max3(most.x, most.y, most.z);
        return (*this)(span > 0.0F ? bisect_exposure(target - span, target + span, [&](const float3 exposure) { return left(exposure) < target; }) : target);
    }

    // --- [SPECTRA]

    auto response(const float wavelength, const float3 illumination) const -> Film_response {
        const float base = metal::exp10(-stock->floor - band_sum(stock->masks, wavelength));
        return {illumination * base, layered([&](const int layer) { return band_sum(stock->layers[layer].coating.dye, wavelength); })};
    }

    auto sensitivity(const float wavelength) const -> float3 {
        return layered([&](const int layer) { return band_sum(stock->layers[layer].sensitivity, wavelength); });
    }
};

// --- [CRYSTALS]

constexpr constant float3 crystal_shares(0.25F, 0.5F, 0.25F);

struct Film_crystals {
    metal::float3x3 mass;
    float3 ceiling;
    float3 fog;
    float size_spread;
    float cloud_density;

    static auto of(const Film_curve film) -> Film_crystals {
        const constant Film_layer* const layers = film.stock->layers;
        const float3 gain = safe_div(film.contrast(), film.term<&Film_characteristic::contrast>());
        const auto mass = [&](const int speed) { return gain * layered([&](const int layer) { return layers[layer].crystals[speed]; }); };
        return {
            {mass(0), mass(1), mass(2)}, film.ceiling(), gain * gain * layered([&](const int layer) { return layers[layer].fog; }), film.stock->family.size_spread, film.stock->family.cloud_density
        };
    }

    static auto developed(const float3 filled) -> metal::float3x3 {
        const float3 fast = metal::select(filled - filled * filled, float3(crystal_shares.x), filled > 0.5F);
        const float3 slow = metal::select(float3(0.0F), filled * filled - filled + crystal_shares.z, filled > 0.5F);
        return {metal::saturate(fast / crystal_shares.x), metal::saturate((filled - fast - slow) / crystal_shares.y), metal::saturate(slow / crystal_shares.z)};
    }

    auto filled(const float3 dye) const -> float3 { return metal::saturate(safe_div(dye, ceiling)); }

    auto size_variance() const -> float { return metal::exp(size_spread * size_spread) - 1.0F; }

    auto cloud(const int speed) const -> float3 { return metal::sqrt(mass[speed] / (math_tau * cloud_density)); }
};

// --- [LOOKUP_TABLES]

enum Film_entry : uint { film_entry_exposing = 0U, film_entry_showing = 3U, film_entry_reciprocity = 6U, film_entry_stages = 7U };

enum Film_stage_entry : uint {
    film_stage_entry_span = 0U,
    film_stage_entry_ceiling = 1U,
    film_stage_entry_crystals = 2U,
    film_stage_entry_fog = 5U,
    film_stage_entry_inhibition = 6U,
    film_stage_entry_spread = 9U,
    film_stage_entry_halation = 12U,
    film_stage_entry_depth = 13U,
    film_stage_entry_count = 14U
};

constexpr constant uint film_curve_rows = 4U;
constexpr constant uint film_curve_width = 960U;
constexpr constant float film_lattice_margin = 0.15F;

template <typename Texels>
struct Film_table {
    Texels texels;

    auto entry(const uint at) const -> float4 { return texels.read(uint2(film_curve_width + at, film_curve_rows - 1U)); }

    auto entry(const film_stage_code stage, const uint at) const -> float4 { return entry(film_entry_stages + film_stage_entry_count * uint(stage) + at); }

    auto matrix(const uint at) const -> metal::float3x3 { return {entry(at).xyz, entry(at + 1U).xyz, entry(at + 2U).xyz}; }

    auto matrix(const film_stage_code stage, const uint at) const -> metal::float3x3 { return {entry(stage, at).xyz, entry(stage, at + 1U).xyz, entry(stage, at + 2U).xyz}; }

    auto crystals(const film_stage_code stage) const -> Film_crystals {
        const float2 law = entry(stage, film_stage_entry_span).zw;
        return {matrix(stage, film_stage_entry_crystals), entry(stage, film_stage_entry_ceiling).xyz, entry(stage, film_stage_entry_fog).xyz, law.y, law.x};
    }

    auto spread(const film_stage_code stage, const film_spread_code cause) const -> float4 { return entry(stage, film_stage_entry_spread + uint(cause)); }

    auto returned(const film_stage_code stage) const -> float3 { return entry(stage, film_stage_entry_halation).xyz; }

    auto base(const film_stage_code stage) const -> float2 { return float2(entry(stage, film_stage_entry_halation).w, entry(stage, film_stage_entry_depth).w); }

    auto depths(const film_stage_code stage) const -> float3 { return entry(stage, film_stage_entry_depth).xyz; }

    // --- [CURVES]

    auto along(const film_stage_code stage, const bool compensated, const float3 exposure) const -> float3 {
        const uint row = 2U * uint(stage) + uint(compensated);
        const float2 range = entry(stage, film_stage_entry_span).xy;
        const float3 place = metal::saturate((metal::log10(metal::max(exposure, FLT_MIN)) - range.x) / (range.y - range.x)) * float(film_curve_width - 1U);
        const uint3 low = uint3(place);
        const uint3 high = metal::min(low + 1U, film_curve_width - 1U);
        const auto read = [&](const uint3 at) { return float3(texels.read(uint2(at.x, row)).x, texels.read(uint2(at.y, row)).y, texels.read(uint2(at.z, row)).z); };
        return metal::mix(read(low), read(high), place - float3(low));
    }

    auto exposed(const float3 color) const -> float3 {
        constexpr float most = float(HALF_MAX);
        return metal::clamp(matrix(film_entry_exposing) * metal::clamp(color, -most, most), 0.0F, most);
    }

    auto recorded(const float3 exposure, const float flicker = 0.0F, const float3 leak = 0.0F) const -> float3 {
        const float3 given = metal::max(exposure, 0.0F) * metal::exp2(flicker) + metal::max(leak, 0.0F) + entry(film_entry_exposing).w;
        return given * entry(film_entry_reciprocity).xyz;
    }

    auto inhibitor(const film_stage_code stage, const float3 exposure) const -> float3 { return matrix(stage, film_stage_entry_inhibition) * along(stage, false, exposure); }

    auto developed(const film_stage_code stage, const float3 exposure, const float3 inhibitor) const -> float3 { return along(stage, true, exposure * metal::exp10(-inhibitor)); }

    // --- [LATTICES]

    auto lattice(const uint first, const float3 at) const -> float3 {
        const float3 place = metal::saturate(at) * float(film_lattice_points - 1);
        const uint3 low = metal::min(uint3(place), uint(film_lattice_points - 2));
        const float3 part = place - float3(low);
        const float3 rank = float3(part.yzx < part) + float3(part.zxy <= part);
        const auto read = [&](const uint3 node) { return texels.read(uint2(node.x + node.z * uint(film_lattice_points), film_curve_rows + first * uint(film_lattice_points) + node.y)).xyz; };
        const float most = metal::max3(part.x, part.y, part.z);
        const float least = metal::min3(part.x, part.y, part.z);
        const float middle = part.x + part.y + part.z - most - least;
        return (1.0F - most) * read(low) + (most - middle) * read(low + uint3(rank > 1.5F)) + (middle - least) * read(low + uint3(rank > 0.5F)) + least * read(low + 1U);
    }

    auto filled(const film_stage_code stage, const float3 dye) const -> float3 { return safe_div(dye, entry(stage, film_stage_entry_ceiling).xyz); }

    auto passed(const uint first, const film_stage_code stage, const float4 dye) const -> float3 {
        return metal::exp10(lattice(first, (filled(stage, dye.xyz) + film_lattice_margin) / (1.0F + 2.0F * film_lattice_margin)) - dye.w);
    }

    auto printed(const float4 dye) const -> float3 { return passed(0U, film_stage_code_camera, dye); }

    auto projected(const film_stage_code stage, const float4 dye) const -> float3 {
        const float4 stray = entry(film_entry_showing);
        return matrix(film_entry_showing) * passed(1U, stage, dye) * (1.0F - stray.w) + stray.w;
    }

    auto operator()(const float3 color) const -> float3 {
        const float3 root = lattice(2U, filled(film_stage_code_camera, along(film_stage_code_camera, false, recorded(exposed(color)))));
        return root * root * root;
    }
};

template <typename Texels>
Film_table(Texels) -> Film_table<Texels>;

#endif
