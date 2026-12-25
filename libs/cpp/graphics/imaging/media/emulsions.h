#pragma once

#include "../../shading/parameter.h"
#include "../../shading/spectra.h"

// --- [VALUES] --------------------------------------------------------------------------

#define FILM_LATTICE 32
#define FILM_TABLE_WIDTH (FILM_LATTICE * FILM_LATTICE)
#define FILM_TABLE_HEIGHT (4 + 2 * FILM_LATTICE)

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
    float shorter PARAMETER(parameter_unit_micrometer, 0.0F, 1.0E+6F, "Deviation toward shorter wavelengths");
    float longer PARAMETER(parameter_unit_micrometer, 0.0F, 1.0E+6F, "Deviation toward longer wavelengths");
    float height PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Value at the peak");
} Film_band;

typedef struct Film_characteristic {
    float toe MEANING("Log exposure in lux seconds where the straight line starts");
    float shoulder MEANING("Log exposure in lux seconds where it ends");
    float contrast PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Dye formed for a tenfold exposure on the straight line");
    float toe_width PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Log exposure over which the toe bends");
    float shoulder_width PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Log exposure over which the shoulder bends");
} Film_characteristic;

typedef struct Film_layer {
    Film_band dye MEANING("Density of a unit of dye, as the sum of two bands")[2];
    Film_band sensitivity MEANING("Sensitivity to energy, 1 at its peak, as the sum of two bands")[2];
    Film_characteristic curve;
    packed_float3 crystals MEANING("Dye one crystal forms times its area in um2, for the fast, medium and slow crystals");
    packed_float3 inhibition MEANING("Log exposure the red, green and blue layers lose for a unit of dye formed here, negative in a reversal stock");
    float fog MEANING("Variance of the clear layer times its area in um2");
    float scatter PARAMETER(parameter_unit_micrometer, 0.0F, 100.0F, "Deviation of the light spread inside the layer");
    float depth PARAMETER(parameter_unit_micrometer, 0.0F, 200.0F, "Depth of its underside below the surface");
    float halation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its light that a clear base returns to it");
    float push_contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Contrast gained for a stop of longer development");
} Film_layer;

typedef struct Film_stock {
    Film_layer layers MEANING("Layers that record red, green and blue and form cyan, magenta and yellow dye")[3];
    Film_band masks MEANING("Density of the colored couplers left in clear film")[2];
    float floor PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Density of the base and fog at every wavelength");
    float middle_exposure MEANING("Log exposure in lux seconds a meter gives an 18 percent gray");
    float balance PARAMETER(parameter_unit_kelvin, 2000.0F, 25000.0F, "Light under which the layers record gray alike");
    float antihalation PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Density of the backing that light crosses before it returns");
    float size_spread PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Deviation of the logarithm of crystal area among crystals of one speed");
    float cloud_density PARAMETER(parameter_unit_one, 0.01F, 4.0F, "Density at the center of one dye cloud, which sets its radius");
    float inhibitor_reach PARAMETER(parameter_unit_micrometer, 0.0F, 100.0F, "Deviation of the inhibitor that spreads from developing crystals");
    float push_speed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Log exposure of speed gained for a stop of longer development");
    float base PARAMETER(parameter_unit_micrometer, 10.0F, 500.0F, "Thickness of the base");
    float base_index PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Refractive index of the base");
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
    float lens PARAMETER(parameter_unit_micrometer, 0.0F, 100.0F, "Deviation of the spot the projector or scanner lens draws on the film") USUAL(2.0F, 12.0F);
    metal_working_gamut working MEANING("Primaries of the picture");
} Film_tables;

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

static_assert(sizeof(Film_band) == 16U && sizeof(Film_characteristic) == 20U && sizeof(Film_layer) == 128U);
static_assert(sizeof(Film_stock) == 460U && alignof(Film_stock) == 4U);
static_assert(sizeof(Film_development) == 12U && sizeof(Film_tables) == 160U && alignof(Film_tables) == 4U);
static_assert(sizeof(Film_format) == 8U && sizeof(Film_spread) == 16U && sizeof(Film_exposure) == 4U && sizeof(Film_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [SPREAD]

template <typename Read>
static inline auto spread_light(const Read read, const float3 deviation) -> float3 {
    constexpr float extent = 3.0F;
    constexpr uint most = 24U;
    constexpr float sampling = 1.0F / 12.0F;
    const float reach = metal::clamp(metal::ceil(extent * metal::max3(deviation.x, deviation.y, deviation.z)), 0.0F, float(SHRT_MAX));
    const float stride = metal::max(metal::ceil(reach / float(most)), 1.0F);
    const auto share = [&](const float offset) {
        const float3 wide = deviation * deviation + sampling;
        return metal::select(float3(0.0F), metal::exp(-0.5F * offset * offset / wide), deviation > 0.0F || offset == 0.0F);
    };
    const float3 middle = share(0.0F);
    const metal::float2x3 held = fold(1U, metal::min(uint(reach / stride), most) + 1U, 1U, metal::float2x3(middle * read(0), middle), [&](const uint tap, const metal::float2x3 sum) {
        const float3 weight = share(stride * float(tap));
        const int offset = int(stride) * int(tap);
        return sum + metal::float2x3(weight * (read(offset) + read(-offset)), 2.0F * weight);
    });
    return held[0] / held[1];
}

// --- [STOCKS]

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

struct Film_curve {
    const constant Film_stock* stock;
    Film_development development;

    template <auto Member>
    auto term() const -> float3 {
        return layered([&](const int layer) { return stock->layers[layer].curve.*Member; });
    }

    auto contrast() const -> float3 {
        const float3 gain = layered([&](const int layer) { return stock->layers[layer].push_contrast; });
        return metal::max(1.0F + gain * development.push, 0.0F) * term<&Film_characteristic::contrast>();
    }

    auto sense() const -> float { return stock->reversal != 0U ? -1.0F : 1.0F; }

    auto along(const float3 exposure) const -> float3 { return sense() * (exposure + stock->push_speed * development.push); }

    auto operator()(const float3 exposure) const -> float3 {
        const auto bend = [](const float3 past, const float3 width) { return metal::max(past, 0.0F) + width * metal::log(1.0F + metal::exp(-safe_div(metal::abs(past), width))); };
        const float3 at = along(exposure);
        const float3 rising = bend(at - term<&Film_characteristic::toe>(), term<&Film_characteristic::toe_width>());
        return contrast() * metal::max(rising - bend(at - term<&Film_characteristic::shoulder>(), term<&Film_characteristic::shoulder_width>()), 0.0F);
    }

    auto slope(const float3 exposure) const -> float3 {
        const auto passed = [](const float3 past, const float3 width) { return 1.0F / (1.0F + metal::exp(-safe_div(past, width))); };
        const float3 at = along(exposure);
        const float3 rising = passed(at - term<&Film_characteristic::toe>(), term<&Film_characteristic::toe_width>());
        return sense() * contrast() * (rising - passed(at - term<&Film_characteristic::shoulder>(), term<&Film_characteristic::shoulder_width>()));
    }

    auto ceiling() const -> float3 { return contrast() * (term<&Film_characteristic::shoulder>() - term<&Film_characteristic::toe>()); }

    auto span() const -> float2 {
        constexpr float tails = 8.0F;
        const float3 low = term<&Film_characteristic::toe>() - tails * term<&Film_characteristic::toe_width>();
        const float3 high = term<&Film_characteristic::shoulder>() + tails * term<&Film_characteristic::shoulder_width>();
        const float3 used = contrast();
        const float2 ends(metal::min3(used.x > 0.0F ? low.x : INFINITY, used.y > 0.0F ? low.y : INFINITY, used.z > 0.0F ? low.z : INFINITY),
            metal::max3(used.x > 0.0F ? high.x : -INFINITY, used.y > 0.0F ? high.y : -INFINITY, used.z > 0.0F ? high.z : -INFINITY));
        return (sense() < 0.0F ? -ends.yx : ends) - stock->push_speed * development.push;
    }

    auto inverse(const float3 amount) const -> float3 {
        constexpr uint halvings = 24U;
        const metal::float2x3 found = fold(0U, halvings, 1U, metal::float2x3(float3(span().x), float3(span().y)), [&](const uint, const metal::float2x3 range) {
            const float3 middle = 0.5F * (range[0] + range[1]);
            const bool3 below = sense() * ((*this)(middle) - amount) < 0.0F;
            return metal::float2x3(metal::select(range[0], middle, below), metal::select(middle, range[1], below));
        });
        return 0.5F * (found[0] + found[1]);
    }

    auto transmission(const float3 dye, const float wavelength) const -> float {
        const float3 absorbed = layered([&](const int layer) { return band_sum(stock->layers[layer].dye, wavelength); });
        const float silver = development.retained_silver * metal::dot(dye, float3(1.0F / 3.0F));
        return metal::exp10(-(stock->floor + band_sum(stock->masks, wavelength) + metal::dot(absorbed, dye) + silver));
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
        return {{mass(0), mass(1), mass(2)}, film.ceiling(), gain * gain * layered([&](const int layer) { return layers[layer].fog; }), film.stock->size_spread, film.stock->cloud_density};
    }

    static auto developed(const float3 filled) -> metal::float3x3 {
        const float3 u = metal::saturate(filled);
        const float3 fast = metal::select(u - u * u, float3(crystal_shares.x), u > 0.5F);
        const float3 slow = metal::select(float3(0.0F), u * u - u + crystal_shares.z, u > 0.5F);
        return {metal::saturate(fast / crystal_shares.x), metal::saturate((u - fast - slow) / crystal_shares.y), metal::saturate(slow / crystal_shares.z)};
    }

    auto size_variance() const -> float { return metal::exp(size_spread * size_spread) - 1.0F; }

    auto cloud(const int speed) const -> float3 { return metal::sqrt(mass[speed] / (math_tau * cloud_density)); }
};

// --- [TABLES]

constexpr constant uint film_stage_entries = 14U;
constexpr constant uint film_first_stage = 8U;
constexpr constant float film_lattice_margin = 0.15F;

static inline auto film_lattice(const uint2 at) -> float3 {
    const float3 place = float3(float(at.x % FILM_LATTICE), float(at.y), float(at.x / FILM_LATTICE)) / float(FILM_LATTICE - 1);
    return place * (1.0F + 2.0F * film_lattice_margin) - film_lattice_margin;
}

struct Film_texels {
    const device packed_float4* values;

    auto read(const uint2 at) const -> float4 { return values[at.y * FILM_TABLE_WIDTH + at.x]; }
};

template <typename Texels>
struct Film_table {
    Texels texels;

    auto entry(const uint at) const -> float4 { return texels.read(uint2(at, 3U)); }

    auto entry(const film_stage_code stage, const uint at) const -> float4 { return entry(film_first_stage + film_stage_entries * uint(stage) + at); }

    auto matrix(const uint at) const -> metal::float3x3 { return {entry(at).xyz, entry(at + 1U).xyz, entry(at + 2U).xyz}; }

    auto matrix(const film_stage_code stage, const uint at) const -> metal::float3x3 { return matrix(film_first_stage + film_stage_entries * uint(stage) + at); }

    auto printed() const -> bool { return entry(7U).z != 0.0F; }

    auto crystals(const film_stage_code stage) const -> Film_crystals { return {matrix(stage, 2U), entry(stage, 1U).xyz, entry(stage, 5U).xyz, entry(stage, 0U).w, entry(stage, 0U).z}; }

    auto deviation(const film_stage_code stage, const film_spread_code cause) const -> float3 { return entry(stage, 9U + uint(cause)).xyz; }

    auto returned(const film_stage_code stage) const -> float3 { return entry(stage, 12U).xyz; }

    auto base(const film_stage_code stage) const -> float2 { return float2(entry(stage, 12U).w, entry(stage, 13U).w); }

    auto depths(const film_stage_code stage) const -> float3 { return entry(stage, 13U).xyz; }

    auto along(const film_stage_code stage, const uint row, const float3 exposure) const -> float3 {
        const float2 range = entry(stage, 0U).xy;
        const float3 place = metal::saturate((metal::log10(metal::max(exposure, FLT_MIN)) - range.x) / (range.y - range.x)) * float(FILM_TABLE_WIDTH - 1);
        const uint3 low = uint3(place);
        const uint3 high = metal::min(low + 1U, uint(FILM_TABLE_WIDTH - 1));
        const auto read = [&](const uint3 at) { return float3(texels.read(uint2(at.x, row)).x, texels.read(uint2(at.y, row)).y, texels.read(uint2(at.z, row)).z); };
        return metal::mix(read(low), read(high), place - float3(low));
    }

    auto within(const uint first, const film_stage_code stage, const float4 dye) const -> float3 {
        const float3 filled = safe_div(dye.xyz, entry(stage, 1U).xyz);
        const float3 place = metal::saturate((filled + film_lattice_margin) / (1.0F + 2.0F * film_lattice_margin)) * float(FILM_LATTICE - 1);
        const uint3 low = metal::min(uint3(place), uint(FILM_LATTICE - 2));
        const float3 part = place - float3(low);
        const float3 rank = float3(part.yzx < part) + float3(part.zxy <= part);
        const auto read = [&](const uint3 at) { return texels.read(uint2(at.x + at.z * FILM_LATTICE, first + at.y)).xyz; };
        const float most = metal::max3(part.x, part.y, part.z);
        const float least = metal::min3(part.x, part.y, part.z);
        const float middle = part.x + part.y + part.z - most - least;
        const float3 density = (1.0F - most) * read(low) + (most - middle) * read(low + uint3(rank > 1.5F)) + (middle - least) * read(low + uint3(rank > 0.5F)) + least * read(low + 1U);
        return metal::exp10(density - dye.w);
    }

    auto exposed(const float3 color) const -> float3 { return metal::max(matrix(0U) * color + entry(3U).xyz, 0.0F); }

    auto inhibitor(const film_stage_code stage, const float3 exposure) const -> float3 { return matrix(stage, 6U) * along(stage, 2U * uint(stage), exposure); }

    auto developed(const film_stage_code stage, const float3 exposure, const float3 inhibitor) const -> float3 { return along(stage, 1U + uint(stage), exposure * metal::exp10(-inhibitor)); }

    auto printed(const float4 dye) const -> float3 { return within(4U, film_stage_code_camera, dye); }

    auto projected(const film_stage_code stage, const float4 dye) const -> float3 { return matrix(4U) * within(4U + FILM_LATTICE, stage, dye) * entry(7U).y + entry(7U).x; }

    auto operator()(const float3 color) const -> float3 {
        const float3 exposure = exposed(color);
        const float4 camera(developed(film_stage_code_camera, exposure, inhibitor(film_stage_code_camera, exposure)), 0.0F);
        const auto print = [&] { return float4(developed(film_stage_code_print, printed(camera), 0.0F), 0.0F); };
        return printed() ? projected(film_stage_code_print, print()) : projected(film_stage_code_camera, camera);
    }
};

template <typename Texels>
Film_table(Texels) -> Film_table<Texels>;

#endif
