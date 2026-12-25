#include <metal_stdlib>

#include "graphics/imaging/grid.h"
#include "graphics/imaging/media/emulsions.h"
#include "graphics/imaging/media/film_stocks.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/sampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler film_edge(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
constexpr constant float gray_card = 0.18F;
constexpr constant float points_per_stop = 12.0F;
constexpr constant float decades_per_stop = 0.30103F;
constexpr constant uint film_wavelengths = 41U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Film_light {
    float temperature;

    auto operator()(const float wavelength) const -> float {
        constexpr float daylight = 4000.0F;
        const Wavelengths at{wavelength, 0.0F};
        return temperature < daylight ? metal_thermal_emitter{temperature, INFINITY, 0.0F}(at).x : metal_daylight{temperature, 1.0F}(at).x;
    }
};

struct Film_chain {
    Film_tables settings;
    Film_curve negative;
    Film_curve positive;

    static auto of(constant Film_tables& settings) -> Film_chain {
        const constant Film_stock* const measured = reinterpret_cast<const constant Film_stock*>(&settings + 1);
        return {settings, {film_stock(settings.camera, measured), settings.negative},
            {film_stock(settings.print, measured + uint(settings.camera == film_stock_code_measured)), settings.positive}};
    }

    // --- [INTEGRALS]

    template <typename Weight>
    static auto summed(const Weight weight) {
        return fold(0U, film_wavelengths, 1U, decltype(weight(0.0F))(0.0F), [&](const uint row, const auto sum) { return sum + weight(daylight_grid.x + daylight_grid.y * float(row)); });
    }

    static auto seen(const float wavelength) -> float3 {
        return cie_1931_observer(Wavelengths{wavelength, 0.0F})[0];
    }

    auto printed() const -> bool { return settings.print != film_stock_code_none; }

    auto shown_film() const -> Film_curve { return printed() ? positive : negative; }

    auto balance() const -> float { return negative.stock->balance; }

    auto flash() const -> float { return settings.flash * metal::exp10(negative.stock->middle_exposure); }

    // --- [EXPOSURE]

    auto exposing() const -> metal::float3x3 {
        const metal::float3x3 entering = gamut_conversion(settings.working, rec709_gamut);
        const Film_light scene{settings.illuminant > 0.0F ? settings.illuminant : balance()};
        const Film_light balanced{balance()};
        const metal::float3x3 taken = summed([&](const float at) {
            const float3 layers = negative.sensitivity(at) * scene(at);
            const float3 share = spectral_rows(primary_spectra, daylight_grid, Wavelengths{at, 0.0F})[0] * entering;
            return metal::float3x3(layers * share.x, layers * share.y, layers * share.z);
        });
        const float3 gray = summed([&](const float at) { return negative.sensitivity(at) * balanced(at); });
        const float2 light = summed([&](const float at) { return seen(at).y * float2(scene(at), balanced(at)); });
        const float3 scale = metal::exp2(settings.exposure) * metal::exp10(negative.stock->middle_exposure) / gray_card * (light.y / light.x) * safe_div(float3(1.0F), gray);
        return {scale * taken[0], scale * taken[1], scale * taken[2]};
    }

    // --- [PRINTING]

    auto lit(const float3 dye) const -> float3 {
        const Film_light bulb{positive.stock->balance};
        return metal::log10(summed([&](const float at) { return positive.sensitivity(at) * (bulb(at) * negative.transmission(dye, at)); }));
    }

    auto card(const float stops) const -> float3 { return lit(negative(metal::log10(exposing() * float3(gray_card) * metal::exp2(stops) + flash()))); }

    auto printing(const float3 dye) const -> float3 {
        constexpr float reach = 1.5F;
        const float3 pivot = metal::mix(lit(negative(float3(negative.stock->middle_exposure))), card(0.0F), settings.timing);
        const float3 aim = positive.inverse(float3(1.0F));
        const float3 darker = card(-reach) - pivot;
        const float3 lighter = card(reach) - pivot;
        const auto gray = [&](const float3 light) { return positive.inverse(float3(metal::dot(positive(aim + light), float3(1.0F / 3.0F)))); };
        const float3 grade = metal::mix(float3(1.0F), (gray(darker) - gray(lighter)) / (darker - lighter), settings.tracking);
        return grade * (lit(dye) - pivot) + aim + float3(settings.printer_points) * (decades_per_stop / points_per_stop);
    }

    // --- [PROJECTION]

    auto shown(const float3 dye) const -> float3 {
        const Film_curve film = shown_film();
        const Film_light lamp{settings.lamp};
        return summed([&](const float at) { return seen(at) * (lamp(at) * film.transmission(dye, at)); });
    }

    auto showing() const -> metal::float3x3 {
        constexpr metal::float3x3 cones(float3(0.8951F, -0.7502F, 0.0389F), float3(0.2664F, 1.7135F, -0.0685F), float3(-0.1614F, 0.0367F, 1.0296F));
        constexpr metal::float3x3 returned(float3(0.9869929F, 0.4323053F, -0.0085287F), float3(-0.1470543F, 0.5183603F, 0.0400428F), float3(0.1599627F, 0.0492912F, 0.9684867F));
        const Film_light lamp{settings.lamp};
        const float3 bulb = summed([&](const float at) { return seen(at) * lamp(at); });
        const float3 gain = metal::powr((cones * (transform(settings.working.to_xyz) * float3(1.0F))) / (cones * (bulb / bulb.y)), settings.adaptation);
        const metal::float3x3 adapted = returned * metal::float3x3(cones[0] * gain, cones[1] * gain, cones[2] * gain);
        return transform(settings.working.from_xyz) * adapted * (metal::exp2(settings.projection) / shown(0.0F).y);
    }

    // --- [DEVELOPMENT]

    auto tracked(const float3 dye) const -> float3 { return printed() ? dye : metal::mix(dye, float3(metal::dot(dye, float3(1.0F / 3.0F))), settings.tracking); }

    auto inhibition(const Film_curve film) const -> metal::float3x3 {
        const constant Film_layer* const layers = film.stock->layers;
        return film.development.inhibition * metal::float3x3(float3(layers[0].inhibition), float3(layers[1].inhibition), float3(layers[2].inhibition));
    }

    auto formed(const float target) const -> float3 {
        constexpr uint halvings = 24U;
        constexpr float reach = 2.0F;
        const metal::float3x3 lost = inhibition(negative);
        const metal::float2x3 found = fold(0U, halvings, 1U, metal::float2x3(float3(target - reach), float3(target + reach)), [&](const uint, const metal::float2x3 range) {
            const float3 middle = 0.5F * (range[0] + range[1]);
            const auto left = [&](const int layer) { return middle[layer] - (lost * negative(float3(middle[layer])))[layer]; };
            const bool3 below = layered(left) < target;
            return metal::float2x3(metal::select(range[0], middle, below), metal::select(middle, range[1], below));
        });
        return negative(0.5F * (found[0] + found[1]));
    }

    // --- [TABLE]

    auto stage(const Film_curve film, const float backing, const uint at) const -> float4 {
        const constant Film_stock& stock = *film.stock;
        const Film_crystals crystals = Film_crystals::of(film);
        const auto held = [&](const auto member) { return layered([&](const int layer) { return stock.layers[layer].*member; }); };
        return at == 0U ? float4(film.span(), crystals.cloud_density, crystals.size_spread)
            : at == 1U  ? float4(crystals.ceiling, 0.0F)
            : at < 5U   ? float4(crystals.mass[int(at - 2U)], 0.0F)
            : at == 5U  ? float4(crystals.fog, 0.0F)
            : at < 9U   ? float4(inhibition(film)[int(at - 6U)], 0.0F)
            : at == 9U  ? float4(held(&Film_layer::scatter), 0.0F)
            : at == 10U ? float4(float3(stock.inhibitor_reach), 0.0F)
            : at == 11U ? float4(float3(settings.lens), 0.0F)
            : at == 12U ? float4(held(&Film_layer::halation) * metal::exp10(-2.0F * backing * stock.antihalation), stock.base)
                        : float4(held(&Film_layer::depth), stock.base_index);
    }

    auto entry(const uint at) const -> float4 {
        const uint place = at - film_first_stage;
        return at < 3U                       ? float4(exposing()[int(at)], 0.0F)
            : at == 3U                       ? float4(float3(flash()), 0.0F)
            : at < 7U                        ? float4(showing()[int(at - 4U)], 0.0F)
            : at == 7U                       ? float4(settings.flare / (1.0F + settings.flare), 1.0F / (1.0F + settings.flare), float(printed()), 0.0F)
            : place < film_stage_entries     ? stage(negative, settings.backing, place)
            : place < 2U * film_stage_entries ? stage(positive, 1.0F, place - film_stage_entries)
                                             : float4(0.0F);
    }

    auto operator()(const uint2 at) const -> float4 {
        const float share = float(at.x) / float(FILM_TABLE_WIDTH - 1);
        const auto swept = [&](const Film_curve film) { return metal::mix(film.span().x, film.span().y, share); };
        const auto dye = [&](const uint first) { return film_lattice(at - uint2(0U, first)); };
        return at.y == 0U              ? float4(negative(float3(swept(negative))), 0.0F)
            : at.y == 1U               ? float4(tracked(formed(swept(negative))), 0.0F)
            : at.y == 2U               ? float4(positive(float3(swept(positive))), 0.0F)
            : at.y == 3U               ? entry(at.x)
            : at.y < 4U + FILM_LATTICE ? float4(printing(negative.ceiling() * dye(4U)), 0.0F)
                                       : float4(metal::log10(shown(shown_film().ceiling() * dye(4U + FILM_LATTICE))), 0.0F);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto along_line(const metal::texture2d<float, metal::access::read> picture, const uint2 at, const bool vertical) {
    return [=](const int offset) { return clamped(picture, int2(at) + (vertical ? int2(0, offset) : int2(offset, 0))).rgb; };
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void film_tables(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Film_tables& settings [[buffer(0)]]) {
    const uint2 at = grid_position();
    output.write(Film_chain::of(settings)(at), at);
}

[[stitchable]] auto film(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(Film_table{parameters_of<Film_parameters>(step).table}(color.rgb), color.a);
}

[[kernel]] void film_exposure(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    constant Film_exposure& parameters [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float4 color = picture.read(at);
    output.write(float4(metal::exp2(parameters.flicker) * Film_table{table}.exposed(color.rgb), color.a), at);
}

[[kernel]] void film_spread(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    constant Film_spread& parameters [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float3 deviation = Film_table{table}.deviation(parameters.format.stage, parameters.cause) / parameters.format.pixel;
    output.write(float4(spread_light(along_line(light, at, parameters.vertical != 0U), deviation), light.read(at).a), at);
}

[[kernel]] void film_reduction(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> finer [[texture(1)]]) {
    const uint2 at = grid_position();
    const auto [a, b, c, d] = clamped_pair<2, 2>(finer, int2(2U * at));
    output.write(0.25F * (a + b + c + d), at);
}

[[kernel]] void film_halation(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> light [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    constant Film_format& format [[buffer(0)]]) {
    constexpr uint rays = 128U;
    const uint2 at = grid_position();
    const float2 base = Film_table{table}.base(format.stage);
    const metal::float2x2 turn = rotation(math_golden_angle);
    struct Returning {
        float4 light;
        float2 heading;
    };
    const Returning sum = fold(0U, rays, 1U, Returning{0.0F, float2(1.0F, 0.0F)}, [&](const uint ray, const Returning held) {
        const float squared = (float(ray) + 0.5F) / float(rays);
        const float radius = 2.0F * base.x * metal::sqrt(squared / (1.0F - squared));
        const float share = dielectric_fresnel(metal::sqrt(1.0F - squared), 1.0F, base.y);
        const float3 found = light.sample(film_edge, shading::sample_position(at) + held.heading * (radius / format.pixel)).rgb;
        return Returning{held.light + share * float4(found, 1.0F), turn * held.heading};
    });
    output.write(float4(sum.light.rgb / sum.light.a, 0.0F), at);
}

[[kernel]] void film_inhibition(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    constant Film_format& format [[buffer(0)]]) {
    const uint2 at = grid_position();
    output.write(float4(Film_table{table}.inhibitor(format.stage, light.read(at).rgb), 0.0F), at);
}

[[kernel]] void film_dyes(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    metal::texture2d<float, metal::access::sample> returned [[texture(2)]],
    metal::texture2d<float, metal::access::read> inhibitor [[texture(3)]],
    metal::texture2d<float, metal::access::read> table [[texture(4)]],
    constant Film_format& format [[buffer(0)]]) {
    const uint2 at = grid_position();
    const Film_table film{table};
    const float2 scale = float2(texture_extent(returned)) / float2(texture_extent(light));
    const float3 halo = film.returned(format.stage) * returned.sample(film_edge, shading::sample_position(at) * scale).rgb;
    output.write(float4(film.developed(format.stage, light.read(at).rgb + halo, inhibitor.read(at).rgb), 0.0F), at);
}

[[kernel]] void film_clouds(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> medium_output [[texture(1)]],
    metal::texture2d<float, metal::access::write> slow_output [[texture(2)]],
    metal::texture2d<float, metal::access::read> fast [[texture(3)]],
    metal::texture2d<float, metal::access::read> medium [[texture(4)]],
    metal::texture2d<float, metal::access::read> slow [[texture(5)]],
    metal::texture2d<float, metal::access::read> table [[texture(6)]],
    constant Film_format& format [[buffer(0)]]) {
    const uint2 at = grid_position();
    const Film_crystals crystals = Film_table{table}.crystals(format.stage);
    const auto spread = [&](const metal::texture2d<float, metal::access::read> grain, const int speed) { return float4(spread_light(along_line(grain, at, false), crystals.cloud(speed) / format.pixel), 0.0F); };
    output.write(spread(fast, 0), at);
    medium_output.write(spread(medium, 1), at);
    slow_output.write(spread(slow, 2), at);
}

[[kernel]] void film_image(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> dyes [[texture(1)]],
    metal::texture2d<float, metal::access::read> fast [[texture(2)]],
    metal::texture2d<float, metal::access::read> medium [[texture(3)]],
    metal::texture2d<float, metal::access::read> slow [[texture(4)]],
    metal::texture2d<float, metal::access::read> table [[texture(5)]],
    constant Film_format& format [[buffer(0)]]) {
    const uint2 at = grid_position();
    const Film_crystals crystals = Film_table{table}.crystals(format.stage);
    const auto spread = [&](const metal::texture2d<float, metal::access::read> grain, const int speed) { return spread_light(along_line(grain, at, true), crystals.cloud(speed) / format.pixel); };
    output.write(dyes.read(at) + float4(spread(fast, 0) + spread(medium, 1) + spread(slow, 2), 0.0F), at);
}

[[kernel]] void film_printing(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> dyes [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]]) {
    const uint2 at = grid_position();
    output.write(float4(Film_table{table}.printed(dyes.read(at)), 0.0F), at);
}

[[kernel]] void film_projection(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> dyes [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    constant Film_format& format [[buffer(0)]]) {
    const uint2 at = grid_position();
    output.write(float4(Film_table{table}.projected(format.stage, dyes.read(at)), 1.0F), at);
}
