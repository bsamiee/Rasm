#include <metal_stdlib>

#include "emulsions.h"
#include "grain.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "stocks.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
constexpr metal::sampler level_clamp(metal::coord::normalized, metal::filter::linear, metal::mip_filter::nearest, metal::address::clamp_to_edge);
constexpr constant uint spread_taps = 64U;
constexpr constant float gray_card = 0.18F;
constexpr constant float points_per_stop = 12.0F;

constant bool moved_stated [[function_constant(imaging_film_constant_moved)]];
constant bool spectrum_moved = is_function_constant_defined(moved_stated) && moved_stated;

// --- [TYPES] ---------------------------------------------------------------------------

struct Film_quadrature {
    static auto wavelength(const uint sample) -> float { return cie_1931_observer.shortest + cie_1931_observer.interval * float(sample); }

    static auto weight(const uint sample) -> float { return cie_1931_observer.interval * (sample == 0U || sample + 1U == uint(film_wavelengths) ? 0.5F : 1.0F); }

    static auto observer(const float wavelength) -> float3 {
        constexpr float rows = float(sizeof(cie_1931_observer.matching) / sizeof(packed_float3));
        return wavelength < cie_1931_observer.shortest + cie_1931_observer.interval * rows ? cie_1931_observer(Wavelengths{wavelength, 0.0F})[0] : float3(0.0F);
    }

    static auto value(const constant Film_spectrum& held, const float wavelength) -> float {
        return held.count > 1U ? spectral_values(&held.values[0], int(held.count), {held.shortest, held.interval}, Wavelengths{wavelength, 0.0F}).x : 0.0F;
    }

    static auto covered(const constant Film_spectrum& held, const float wavelength) -> float {
        const float place = (wavelength - held.shortest) / held.interval;
        return place > -0.5F && place < float(held.count) - 0.5F ? value(held, wavelength) : 0.0F;
    }

    static auto density(const float3 color, const float wavelength) -> float {
        constexpr float darkest = 1.0e-4F;
        const float3 share = spectral_rows(primary_spectra, primary_grid, Wavelengths{wavelength, 0.0F})[0];
        return -metal::log10(metal::max(metal::dot(share, color), darkest));
    }

    template <typename State, typename Weight>
    static auto integrate(const State none, const Weight draw) -> State {
        return fold(Steps<film_wavelengths>(), none, [&](const uint sample, const State sum) { return sum + weight(sample) * draw(sample); });
    }
};

struct Film_light {
    float temperature;
    const constant Film_spectrum* measured = nullptr;

    static auto of(const constant Film_lamp& lamp, const float balance) -> Film_light {
        return {lamp.temperature > 0.0F ? lamp.temperature : balance, lamp.spectrum.count > 0U ? &lamp.spectrum : nullptr};
    }

    auto operator()(const float wavelength) const -> float {
        constexpr float daylight = 4000.0F;
        const Wavelengths at{wavelength, 0.0F};
        return measured != nullptr      ? metal::max(Film_quadrature::covered(*measured, wavelength), 0.0F)
               : temperature < daylight ? metal_thermal_emitter{temperature, INFINITY, 0.0F}(at).x
                                        : metal_daylight{temperature, 1.0F}(at).x;
    }
};

struct Film_metering {
    float4 gray;
    float scene;
    float balanced;
};

struct Film_calibration {
    metal::float3x4 exposing;
    metal::float3x3 transmitting;
    metal::float3x3 casting;
    float4 pivot;
    float4 aim;
    float4 lights;
    float4 grade;
};

struct Film_response {
    float4 light;
    float4 density;
};

struct Film_curve {
    const constant Film_stock* stock;
    Film_development development;
    float grade = 1.0F;
    float4 pivot = 0.0F;

    template <typename Below>
    static auto bisected(const float4 low, const float4 high, const Below below) -> float4 {
        const metal::float2x4 found = fold(Steps<24U>(), metal::float2x4(low, high), [&](const uint, const metal::float2x4 held) {
            const float4 middle = 0.5F * (held[0] + held[1]);
            const bool4 under = below(middle);
            return metal::float2x4(metal::select(held[0], middle, under), metal::select(middle, held[1], under));
        });
        return 0.5F * (found[0] + found[1]);
    }

    // --- [LAYERS]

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

    auto mean(const float4 image) const -> float { return safe_div(metal::dot(image, recording()), metal::dot(recording(), float4(1.0F))); }

    // --- [DEVELOPMENT]

    auto unexposed() const -> bool { return film_image(stock->image, development) == film_image_code_unexposed; }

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
        return bisected(float4(range.x), float4(range.y), [&](const float4 exposure) { return rising * ((*this)(exposure)-image) < 0.0F; });
    }

    // --- [INHIBITION]

    auto inhibition() const -> metal::float4x4 {
        const auto lost = [&](const int layer) { return development.inhibition * float4(stock->layers[layer].inhibition); };
        return {lost(0), lost(1), lost(2), lost(3)};
    }

    auto released() const -> metal::float4x4 { return inhibition() + metal::float4x4((1.0F - development.agitation) * stock->developer.exhaustion); }

    auto compensated(const float4 target) const -> float4 {
        const metal::float4x4 lost = inhibition();
        const float4 most = lost * ceiling();
        const auto left = [&](const float4 exposure) {
            return lanes_of<film_layer_limit, float>([&](const int layer) { return exposure[layer] - (lost * developed(float4(exposure[layer])))[layer]; });
        };
        const float widest = metal::max(metal::max3(most.x, most.y, most.z), most.w);
        return (*this)(widest > 0.0F ? bisected(target, target + widest, [&](const float4 exposure) { return left(exposure) < target; }) : target);
    }

    // --- [LIGHT]

    auto sensitivity(const float wavelength) const -> float4 {
        return lanes_of<film_layer_limit, float>([&](const int layer) { return Film_quadrature::covered(stock->layers[layer].sensitivity, wavelength); });
    }

    auto response(const float wavelength, const float4 light) const -> Film_response {
        const float toned = Film_quadrature::density(development.tone, wavelength);
        const float3 absorbed = lanes_of<film_dye_count, float>([&](const int dye) { return Film_quadrature::value(stock->dyes[dye], wavelength); });
        return {light, float4(absorbed + toned, Film_quadrature::value(stock->support.density, wavelength) + Film_quadrature::density(development.tint, wavelength))};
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

struct Film_basis {
    float4 reflectance[film_wavelengths];
    float4 radiance[film_wavelengths];
    Film_response printer[film_wavelengths];
    Film_response projector[film_wavelengths];
    Film_metering metering[1];
    Film_calibration calibration[1];
};

struct Film_pipeline {
    const constant Film_process* settings;
    Film_curve negative;
    Film_curve positive;
    const threadgroup Film_basis* basis;

    [[gnu::always_inline]] static auto of(constant Film_process& settings, const threadgroup Film_basis* basis) -> Film_pipeline {
        const Film_curve published{&settings.print.stock, settings.print.development};
        return {&settings, {&settings.camera.stock, settings.camera.development}, {published.stock, published.development, settings.printing.grade, published.inverse(middle_image(published))}, basis};
    }

    // --- [SETTINGS]

    static auto middle_image(const Film_curve film) -> float4 {
        constexpr float most = 0.9F;
        const metal::float4x3 formed = film.forming();
        const float4 shared = safe_div((formed * float4(1.0F)) * formed, float3(1.0F) * formed, float4(1.0F));
        const float density = film.stock->middle_image > 0.0F ? film.stock->middle_image : 1.0F;
        return metal::min(density / metal::max(shared, FLT_MIN), most * film.ceiling());
    }

    static auto reciprocity(const Film_curve film, const float seconds) -> float4 {
        const float4 lost = lanes_of<film_layer_limit, float>([&](const int layer) { return film.stock->layers[layer].reciprocity; });
        return metal::exp2(-lost * metal::log2(metal::max(seconds, 1.0F)));
    }

    auto working() const -> metal_working_gamut { return settings->working.to_xyz.c1.y > 0.0F ? metal_working_gamut(settings->working) : metal_working_gamut(rec709_gamut); }

    auto prints() const -> bool { return settings->print.stock.layers[0].curve.contrast > 0.0F; }

    auto shown() const -> Film_curve { return prints() ? positive : negative; }

    auto scene() const -> Film_light { return Film_light::of(settings->camera.lamp, negative.stock->balance); }

    auto bulb() const -> Film_light { return Film_light::of(settings->print.lamp, positive.stock->balance); }

    auto lamp() const -> Film_light { return Film_light::of(settings->projection.lamp, shown().stock->balance); }

    auto flare_fraction() const -> float { return settings->projection.flare / (1.0F + settings->projection.flare); }

    // --- [EXPOSURE]

    [[gnu::always_inline]] auto metered() const -> Film_metering {
        const Film_light balanced{negative.stock->balance};
        const Film_light given = scene();
        const float4 gray = Film_quadrature::integrate(float4(0.0F), [&](const uint sample) {
            const float at = Film_quadrature::wavelength(sample);
            return negative.sensitivity(at) * balanced(at);
        });
        const float2 light = Film_quadrature::integrate(float2(0.0F), [&](const uint sample) {
            const float at = Film_quadrature::wavelength(sample);
            return Film_quadrature::observer(at).y * float2(given(at), balanced(at));
        });
        return {gray, light.x, light.y};
    }

    [[gnu::always_inline]] auto layer_response(const float wavelength) const -> float4 {
        return metal::exp2(settings->camera.stops) * safe_div(negative.sensitivity(wavelength), basis->metering[0].gray);
    }

    [[gnu::always_inline]] auto reflectance(const uint sample) const -> float4 {
        const float at = Film_quadrature::wavelength(sample);
        const Film_metering meter = basis->metering[0];
        return layer_response(at) * scene()(at) * safe_div(meter.balanced, meter.scene) / gray_card;
    }

    [[gnu::always_inline]] auto radiance(const uint sample) const -> float4 {
        return layer_response(Film_quadrature::wavelength(sample)) * luminous_efficacy * basis->metering[0].balanced * metal::exp10(-negative.stock->middle_exposure);
    }

    [[gnu::always_inline]] auto exposing() const -> metal::float3x4 {
        const metal::float3x3 entering = gamut_conversion(working(), rec709_gamut);
        return Film_quadrature::integrate(metal::float3x4(0.0F), [&](const uint sample) {
            const float3 share = spectral_rows(primary_spectra, primary_grid, Wavelengths{Film_quadrature::wavelength(sample), 0.0F})[0] * entering;
            const float4 layers = basis->reflectance[sample];
            return metal::float3x4(layers * share.x, layers * share.y, layers * share.z);
        });
    }

    // --- [PRINTING]

    [[gnu::always_inline]] auto printer(const uint sample) const -> Film_response {
        const float at = Film_quadrature::wavelength(sample);
        return negative.response(at, positive.sensitivity(at) * (Film_quadrature::weight(sample) * bulb()(at)));
    }

    [[gnu::always_inline]] static auto transmitted(const threadgroup Film_response* bands, const Film_curve film, const float3 dye) -> float4 {
        const float silver = film.silver(dye);
        const bool apart = film.stock->separate != 0U;
        return fold(Steps<film_wavelengths>(), float4(0.0F), [&](const uint sample, const float4 held) {
            const Film_response band = bands[sample];
            const float3 own = band.density.xyz * dye;
            const float whole = metal::dot(own, float3(1.0F));
            const float4 image = apart ? float4(own, whole) : float4(whole);
            return held + band.light * film.passed(image + band.density.w + silver);
        });
    }

    [[gnu::always_inline]] auto printer_log_exposure(const float3 dye) const -> float4 { return metal::log10(metal::max(transmitted(basis->printer, negative, dye), FLT_MIN)); }

    [[gnu::always_inline]] auto light_shares() const -> metal::float3x4 {
        const metal::float3x4 lit = Film_quadrature::integrate(metal::float3x4(0.0F), [&](const uint sample) {
            const float at = Film_quadrature::wavelength(sample);
            const float4 layers = positive.sensitivity(at) * bulb()(at);
            const float3 share = spectral_rows(primary_spectra, primary_grid, Wavelengths{at, 0.0F})[0];
            return metal::float3x4(layers * share.x, layers * share.y, layers * share.z);
        });
        const float4 whole = lit[0] + lit[1] + lit[2];
        return {safe_div(lit[0], whole), safe_div(lit[1], whole), safe_div(lit[2], whole)};
    }

    [[gnu::always_inline]] auto calibrated() const -> Film_calibration {
        constexpr float reach = 1.5F;
        const metal::float3x4 taken = exposing();
        const float4 kept = reciprocity(negative, settings->camera.seconds);
        const auto printed_from = [&](const float4 light) { return printer_log_exposure(negative.dyes(negative(light))); };
        const auto card = [&](const float stops) {
            const float4 exposure = kept * (taken * float3(gray_card * metal::exp2(stops))) + settings->camera.flash;
            return printed_from(metal::log10(metal::max(exposure, FLT_MIN)) + negative.stock->middle_exposure);
        };
        const float4 pivot = metal::mix(printed_from(float4(negative.stock->middle_exposure)), card(0.0F), settings->printing.timing);
        const float4 darker = card(-reach) - pivot;
        const float4 lighter = card(reach) - pivot;
        const auto gray = [&](const float4 light) { return positive.inverse(float4(positive.mean(positive(positive.pivot + light)))); };
        const float4 even = safe_div(gray(darker) - gray(lighter), darker - lighter, float4(1.0F));
        const float4 lights = light_shares() * metal::exp10(float3(settings->printing.points) * (decades_per_stop / points_per_stop));
        return projecting(
            {taken,
                {},
                {},
                pivot,
                positive.pivot,
                metal::log10(metal::max(lights * reciprocity(positive, settings->print.seconds), FLT_MIN)) + settings->print.stops * decades_per_stop,
                metal::mix(float4(1.0F), even, settings->printing.tracking)});
    }

    [[gnu::always_inline]] auto printing(const float3 dye) const -> float4 {
        const Film_calibration held = basis->calibration[0];
        return held.grade * (printer_log_exposure(dye) - held.pivot) + held.aim + held.lights;
    }

    // --- [PROJECTION]

    [[gnu::always_inline]] auto projector(const uint sample) const -> Film_response {
        const float at = Film_quadrature::wavelength(sample);
        return shown().response(at, float4(Film_quadrature::observer(at) * (Film_quadrature::weight(sample) * lamp()(at)), 0.0F));
    }

    [[gnu::always_inline]] auto projected_xyz(const float3 dye) const -> float3 {
        const Film_curve film = shown();
        return fold(Steps<film_wavelengths>(), float3(0.0F), [&, silver = film.silver(dye)](const uint sample, const float3 held) {
            const Film_response band = basis->projector[sample];
            return held + band.light.xyz * film.passed(float4(metal::dot(band.density.xyz, dye) + band.density.w + silver)).x;
        });
    }

    [[gnu::always_inline]] auto projecting(const Film_calibration printed) const -> Film_calibration {
        constexpr metal::float3x3 cones(float3(0.8951F, -0.7502F, 0.0389F), float3(0.2664F, 1.7135F, -0.0685F), float3(-0.1614F, 0.0367F, 1.0296F));
        constexpr metal::float3x3 returned(float3(0.9869929F, 0.4323053F, -0.0085287F), float3(-0.1470543F, 0.5183603F, 0.0400428F), float3(0.1599627F, 0.0492912F, 0.9684867F));
        const Film_light given = lamp();
        const Film_curve film = shown();
        const metal::float2x3 bare = Film_quadrature::integrate(metal::float2x3(0.0F), [&](const uint sample) {
            const float at = Film_quadrature::wavelength(sample);
            const float3 light = Film_quadrature::observer(at) * given(at);
            return metal::float2x3(light, light * film.passed(float4(Film_quadrature::value(film.stock->support.density, at))).x);
        });
        const metal::float3x3 entering = cones * transform(working().to_xyz);
        const metal::float3x3 leaving = transform(working().from_xyz) * returned;
        const float3 gain = safe_div(entering * float3(1.0F), cones * safe_div(bare[0], float3(bare[0].y)), float3(1.0F));
        const float3 unadapted = metal::powr(metal::max(gain, FLT_MIN), settings->projection.adaptation - 1.0F);
        const auto scaled = [](const float3 scale, const metal::float3x3 matrix) { return metal::float3x3(scale * matrix[0], scale * matrix[1], scale * matrix[2]); };
        return {
            printed.exposing,
            leaving * scaled(gain, cones) * safe_div(1.0F, bare[0].y),
            leaving * scaled(unadapted, entering) * (metal::exp2(settings->projection.stops) * safe_div(bare[0].y, bare[1].y)),
            printed.pivot,
            printed.aim,
            printed.lights,
            printed.grade
        };
    }

    // --- [DEVELOPMENT]

    [[gnu::always_inline]] auto tracked(const Film_curve film, const float4 exposure) const -> float4 {
        const auto gray = [&](const int layer) {
            const float4 image = film.compensated(float4(exposure[layer]));
            return metal::mix(image, film.recording() * film.mean(image), settings->printing.tracking)[layer];
        };
        return prints() ? film.compensated(exposure) : lanes_of<film_layer_limit, float>(gray);
    }

    // --- [TABLE]

    [[gnu::always_inline]] static auto developing(const Film_curve film, const float4 flash, const float unit) -> Film_stage_values {
        return {.inhibition = film.released(), .dyes = film.forming(), .flash = flash, .fullest = film.dyes(film.ceiling()), .span = film.span() - unit};
    }

    [[gnu::always_inline]] auto values() const -> Film_process_values {
        const Film_calibration held = basis->calibration[0];
        return {
            .exposing = held.exposing,
            .transmitting = held.transmitting,
            .casting = held.casting,
            .aim = held.aim,
            .reciprocity = reciprocity(negative, settings->camera.seconds),
            .center = float2(settings->projection.center),
            .falloff = settings->projection.falloff,
            .flare = flare_fraction()
        };
    }

    [[gnu::always_inline]] auto value(const uint at) const -> float4 {
        constexpr uint shared = Film_texels<Film_process_values>::count;
        constexpr uint own = Film_texels<Film_stage_values>::count;
        const auto camera = [&] { return Film_texels<Film_stage_values>{developing(negative, float4(settings->camera.flash), negative.stock->middle_exposure)}.texels[at - shared]; };
        const auto print = [&] { return Film_texels<Film_stage_values>{developing(positive, settings->print.flash * metal::exp10(positive.pivot), 0.0F)}.texels[at - shared - own]; };
        return at < shared ? Film_texels<Film_process_values>{values()}.texels[at] : at < shared + own ? camera() : at < shared + 2U * own ? print() : float4(0.0F);
    }

    [[gnu::always_inline]] auto curve(const uint2 at) const -> float4 {
        const Film_curve film = at.y / film_curve_row_count == film_stage_code_camera ? negative : positive;
        const float2 span = film.span();
        const float4 exposure = float4(metal::mix(span.x, span.y, float(at.x) / float(film_curve_width - 1U)));
        return at.y % film_curve_row_count == film_curve_row_image ? tracked(film, exposure) : film.developed(exposure);
    }

    [[gnu::always_inline]] auto response(const uint at) const -> float4 {
        return at < uint(film_wavelengths) ? basis->reflectance[at] : at < 2U * uint(film_wavelengths) ? basis->radiance[at - uint(film_wavelengths)] : float4(0.0F);
    }

    [[gnu::always_inline]] auto seen(const float3 dye) const -> float3 {
        const auto printed = [&] {
            const float4 light = metal::log10(metal::exp10(printing(dye)) + settings->print.flash * metal::exp10(positive.pivot));
            return positive.dyes(tracked(positive, light - positive.released() * positive.developed(light)));
        };
        const Film_calibration held = basis->calibration[0];
        const float3 light = held.casting * (held.transmitting * projected_xyz(prints() ? printed() : dye)) * (1.0F - flare_fraction()) + flare_fraction();
        return metal::copysign(metal::powr(metal::abs(light), 1.0F / 3.0F), light);
    }

    [[gnu::always_inline]] auto lattice(const uint kind, const float3 filled) const -> float4 {
        const auto shown_log = [&] { return metal::log10(metal::max(projected_xyz(shown().dyes(shown().ceiling()) * filled), FLT_MIN)); };
        const float3 dye = negative.dyes(negative.ceiling()) * filled;
        return kind == 0U ? printing(dye) : kind == 1U ? float4(shown_log(), 0.0F) : float4(seen(dye), 0.0F);
    }

    [[gnu::always_inline]] auto operator()(const uint2 at) const -> float4 {
        const uint points = uint(film_lattice_points);
        const uint row = at.y - uint(film_table_rows);
        const float3 place = float3(float(at.x % points), float(row % points), float(at.x / points)) / float(points - 1U);
        return at.y >= uint(film_table_rows) ? lattice(row / points, place * (1.0F + 2.0F * film_lattice_margin) - film_lattice_margin)
               : at.y == film_response_row   ? response(at.x)
               : at.x < film_curve_width     ? curve(at)
               : at.y == film_values_row     ? value(at.x - film_curve_width)
                                             : float4(0.0F);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <uint Count, typename Value, typename Make>
[[gnu::always_inline]] static inline auto fill_threadgroup_table(threadgroup Value (&table)[Count], const Worker worker, const Make make, const uint used = Count) -> void {
    each_share<Count>(used, worker, [&](const uint index) { table[index] = make(index); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
}

// --- [SPREAD]

static inline auto spread_reach(const Film_spread spread) -> float {
    const float4 deviation = spread.deviation;
    return metal::ceil(film_spread_end(metal::max(metal::max3(deviation.x, deviation.y, deviation.z), deviation.w), spread.halo_width));
}

static inline auto spread_stride(const Film_spread spread) -> float { return metal::max(metal::ceil(spread_reach(spread) / float(spread_taps)), 1.0F); }

static inline auto spread_weight(const Film_spread spread, const uint tap) -> float4 {
    constexpr float texel_variance = 1.0F / 12.0F;
    const float4 deviation = spread.deviation;
    const float apart = spread_stride(spread) * float(tap + 1U);
    const auto bell = [&](const float4 width) { return metal::exp(-0.5F * apart * apart / (width * width + texel_variance)); };
    return metal::select(float4(0.0F), metal::mix(bell(deviation), bell(spread.halo_width * deviation), spread.halo), deviation > 0.0F);
}

template <typename Weights>
static inline auto convolve_film_line(const metal::texture2d<float, metal::access::read> picture, const uint2 at, const Film_spread spread, const Weights weights) -> float4 {
    const float stride = spread_stride(spread);
    const auto read = [&](const int offset) { return clamped(picture, int2(at) + (spread.vertical != 0U ? int2(0, offset) : int2(offset, 0))); };
    const metal::float2x4 held = fold(Steps<spread_taps>(spread_reach(spread) / stride), metal::float2x4(read(0), float4(1.0F)), [&](const uint tap, const metal::float2x4 sum) {
        const float4 weight = weights[tap];
        const int apart = int(stride) * int(tap + 1U);
        return sum + metal::float2x4(weight * (read(apart) + read(-apart)), 2.0F * weight);
    });
    return held[0] / held[1];
}

[[gnu::always_inline]] static inline auto prepare_crystal_convolution(threadgroup float4 (&weights)[3U * spread_taps], const Worker worker, const Film_grain grain, const uint vertical) {
    const auto spread = [=](const int speed) { return Film_spread{packed_float4(grain.crystals.cloud(speed) / grain.frame.pixel), 0.0F, 1.0F, vertical}; };
    fill_threadgroup_table(weights, worker, [&](const uint place) { return spread_weight(spread(int(place / spread_taps)), place % spread_taps); });
    return [=, &weights](const metal::texture2d<float, metal::access::read> crystals, const int speed) {
        return convolve_film_line(crystals, grid_position(), spread(speed), &weights[uint(speed) * spread_taps]);
    };
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [TABLE]

[[kernel]] void imaging_film_table(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant Film_process& settings [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    threadgroup Film_basis basis;
    const Worker worker{lane, lanes.x * lanes.y};
    const Film_pipeline chain = Film_pipeline::of(settings, &basis);
    fill_threadgroup_table(basis.metering, worker, [&](const uint) __attribute__((always_inline)) { return chain.metered(); });
    each_share<film_wavelengths>(film_wavelengths, worker, [&](const uint sample) {
        basis.reflectance[sample] = chain.reflectance(sample);
        basis.radiance[sample] = chain.radiance(sample);
        basis.printer[sample] = chain.printer(sample);
        basis.projector[sample] = chain.projector(sample);
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    fill_threadgroup_table(basis.calibration, worker, [&](const uint) __attribute__((always_inline)) { return chain.calibrated(); });
    const uint2 at = grid_position();
    output.write(chain(at), at);
}

// --- [EXPOSURE]

[[kernel]] void imaging_film_exposure(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> slices [[texture(2)]],
    metal::texture2d<float, metal::access::read> held [[texture(3)]],
    metal::texture2d<float, metal::access::read> table [[texture(4)]],
    constant Film_exposure& settings [[buffer(0)]],
    constant Film_frame& lens [[buffer(1), function_constant(spectrum_moved)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    constexpr uint most_slices = 256U;
    const Film_table film{table};
    const Film_exposure exposure = settings;
    const bool spectral = exposure.light == film_light_code_reflectance || exposure.light == film_light_code_radiance;
    const uint count = spectral ? metal::min(slices.get_array_size(), most_slices) : 0U;
    threadgroup float4 responses[most_slices];
    fill_threadgroup_table(
        responses,
        {lane, lanes.x * lanes.y},
        [&](const uint slice) {
            const float weight = exposure.interval * (count > 1U && (slice == 0U || slice + 1U == count) ? 0.5F : 1.0F);
            return weight * film.spectral(exposure.light, exposure.shortest + exposure.interval * float(slice));
        },
        count);
    const uint2 at = grid_position();
    const auto passing = [&] {
        const Film_frame frame = lens;
        return frame.straight().picture(rotation(frame.gauge.travel) * frame.point(shading::sample_position(at)));
    };
    const Film_picture seen = spectrum_moved ? passing() : Film_picture{float2(0.0F), 1.0F};
    const auto light = [&](const uint slice) { return spectrum_moved ? slices.sample(linear_clamp, seen.texel, slice).r : slices.read(at, slice).r; };
    const auto integrated = [&] {
        return seen.share * fold(Steps<most_slices>(count), float4(0.0F), [&](const uint slice, const float4 sum) { return sum + metal::max(light(slice), 0.0F) * responses[slice]; });
    };
    const auto colored = [&] {
        const float4 color = picture.read(at);
        return exposure.light == film_light_code_layers ? color : film.exposed(unpremultiply(color).rgb);
    };
    output.write(film.recorded(spectral ? integrated() : colored(), exposure.flicker, read_or(held, at, float4(0.0F))), at);
}

// --- [DIFFUSION]

[[kernel]] void imaging_film_spread(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    constant Film_spread& settings [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const uint2 at = grid_position();
    const Film_spread spread = settings;
    threadgroup float4 weights[spread_taps];
    fill_threadgroup_table(weights, {lane, lanes.x * lanes.y}, [&](const uint tap) { return spread_weight(spread, tap); });
    output.write(convolve_film_line(light, at, spread, weights), at);
}

[[kernel]] void imaging_film_halation(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> light [[texture(1)]],
    constant Film_halo& settings [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const uint2 at = grid_position();
    const Film_halo base = settings;
    threadgroup packed_float3 paths[film_halation_rays];
    fill_threadgroup_table(paths, {lane, lanes.x * lanes.y}, [&](const uint ray) {
        const Sample_point point = fibonacci_point(ray, uint(film_halation_rays));
        const float squared = point.scalar();
        return packed_float3(float3(point.around(film_halation_radius(base.thickness, squared)), dielectric_fresnel(metal::sqrt(1.0F - squared), 1.0F, base.index)));
    });
    const uint coarsest = light.get_num_mip_levels() - 1U;
    const float2 extent = float2(texture_extent(light, coarsest));
    const float2 place = shading::sample_position(at);
    const metal::float2x4 sum = fold(Steps<film_halation_rays>(), metal::float2x4(0.0F), [&](const uint ray, const metal::float2x4 held) {
        const float3 path = paths[ray];
        return held + metal::float2x4(path.z * light.sample(level_clamp, (place + path.xy) / extent, metal::level(float(coarsest))), float4(path.z));
    });
    output.write(float4(base.shares) * sum[0] / sum[1], at);
}

// --- [DEVELOPMENT]

[[kernel]] void imaging_film_inhibition(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    constant Film_frame& frame [[buffer(0)]]) {
    const uint2 at = grid_position();
    output.write(Film_table{table}.inhibitor(frame.stage, light.read(at)), at);
}

[[kernel]] void imaging_film_development(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    metal::texture2d<float, metal::access::sample> returned [[texture(2)]],
    metal::texture2d<float, metal::access::read> inhibitor [[texture(3)]],
    metal::texture2d<float, metal::access::read> table [[texture(4)]],
    constant Film_frame& frame [[buffer(0)]],
    constant metal_grid_origin (&spanned)[2] [[buffer(1)]]) {
    const uint2 at = grid_position();
    const Film_table film{table};
    const auto pixels = [&](const uint index) { return float2(float(spanned[index].x), float(spanned[index].y)); };
    const auto halo = [&] { return returned.sample(linear_clamp, (pixels(0U) + shading::sample_position(at)) * (float2(texture_extent(returned)) / pixels(1U))); };
    output.write(film.developed(frame.stage, light.read(at) + (metal::is_null_texture(returned) ? float4(0.0F) : halo()), inhibitor.read(at)), at);
}

// --- [IMAGE]

[[kernel]] void imaging_film_grain(metal::texture2d<float, metal::access::write> fast [[texture(0)]],
    metal::texture2d<float, metal::access::write> medium [[texture(1)]],
    metal::texture2d<float, metal::access::write> slow [[texture(2)]],
    metal::texture2d<float, metal::access::read> image [[texture(3)]],
    constant Film_grain& settings [[buffer(0)]]) {
    const uint2 at = grid_position();
    const metal::float3x4 grain = sample_grain_density(settings, image.read(at), float2(at));
    fast.write(grain[0], at);
    medium.write(grain[1], at);
    slow.write(grain[2], at);
}

[[kernel]] void imaging_film_clouds(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> medium_output [[texture(1)]],
    metal::texture2d<float, metal::access::write> slow_output [[texture(2)]],
    metal::texture2d<float, metal::access::read> fast [[texture(3)]],
    metal::texture2d<float, metal::access::read> medium [[texture(4)]],
    metal::texture2d<float, metal::access::read> slow [[texture(5)]],
    constant Film_grain& settings [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const uint2 at = grid_position();
    threadgroup float4 weights[3U * spread_taps];
    const auto spread = prepare_crystal_convolution(weights, {lane, lanes.x * lanes.y}, settings, 0U);
    output.write(spread(fast, 0), at);
    medium_output.write(spread(medium, 1), at);
    slow_output.write(spread(slow, 2), at);
}

[[kernel]] void imaging_film_dyes(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> image [[texture(1)]],
    metal::texture2d<float, metal::access::read> fast [[texture(2)]],
    metal::texture2d<float, metal::access::read> medium [[texture(3)]],
    metal::texture2d<float, metal::access::read> slow [[texture(4)]],
    metal::texture2d<float, metal::access::read> table [[texture(5)]],
    constant Film_grain& settings [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const uint2 at = grid_position();
    threadgroup float4 weights[3U * spread_taps];
    const auto spread = prepare_crystal_convolution(weights, {lane, lanes.x * lanes.y}, settings, 1U);
    const auto grained = [&] { return spread(fast, 0) + spread(medium, 1) + spread(slow, 2); };
    output.write(float4(Film_table{table}.dyes(settings.frame.stage, image.read(at) + (metal::is_null_texture(fast) ? float4(0.0F) : grained())), 0.0F), at);
}

[[stitchable]] auto imaging_picture_grain(const float4 color, const uint2 position, const uint4 part, const device uchar* const step) -> float4 {
    const auto picture = parameters_of<Picture_grain>(step);
    return apply_picture_grain(color, float2(position + part.xy), picture.grain, picture.chroma, picture.scan);
}

// --- [PRINTING_AND_PROJECTION]

[[kernel]] void imaging_film_printing(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> dyes [[texture(1)]],
    metal::texture2d<float, metal::access::read> burn [[texture(2)]],
    metal::texture2d<float, metal::access::read> table [[texture(3)]]) {
    const uint2 at = grid_position();
    output.write(Film_table{table}.printed(dyes.read(at), read_or(burn, at, float4(0.0F))), at);
}

[[kernel]] void imaging_film_transmission(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> dyes [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    constant Film_frame& frame [[buffer(0)]]) {
    const uint2 at = grid_position();
    output.write(float4(Film_table{table}.transmitted(frame.stage, dyes.read(at)), 1.0F), at);
}

[[kernel]] void imaging_film_projection(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    constant Film_frame& settings [[buffer(0)]]) {
    const uint2 at = grid_position();
    const Film_frame frame = settings;
    output.write(float4(Film_table{table}.projected(light.read(at).rgb, frame.point(shading::sample_position(at))), 1.0F), at);
}

[[kernel]] void imaging_film_finish(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> focused [[texture(1)]],
    metal::texture2d<float, metal::access::read> source [[texture(2)]],
    metal::texture2d<float, metal::access::read> table [[texture(3)]],
    constant Film_finish& settings [[buffer(0)]]) {
    constexpr float darkest = 0x1p-10F;
    const uint2 at = grid_position();
    const float3 shown = focused.read(at).rgb;
    const float4 given = read_or(source, at, float4(0.0F, 0.0F, 0.0F, 1.0F));
    const auto textured = [&] {
        const float3 own = metal::max(unpremultiply(given).rgb, 0.0F);
        return shown * metal::powr((own + darkest) / (metal::max(Film_table{table}(own), 0.0F) + darkest), 1.0F - settings.color);
    };
    output.write(premultiply(float4(settings.color < 1.0F ? textured() : shown, given.a)), at);
}
