#include <metal_stdlib>

#include "data/parameters/parameter.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"

#include "damage.h"
#include "emulsions.h"
#include "grain.h"
#include "stocks.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler level_clamp(metal::coord::normalized, metal::filter::linear, metal::mip_filter::nearest, metal::address::clamp_to_edge);
constexpr constant uint spread_taps = 64U;
constexpr constant float gray_card = 0.18F;
constexpr constant float points_per_stop = 12.0F;

constant bool moved_stated [[function_constant(imaging_film_constant_moved)]];
constant bool spectral_marks [[function_constant(imaging_film_gate_constant_marked)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Film_quadrature {
    static auto wavelength(const uint sample) -> float { return shading_spectrum_observer_cie_1931.shortest + shading_spectrum_observer_cie_1931.interval * float(sample); }

    static auto weight(const uint sample) -> float { return shading_spectrum_observer_cie_1931.interval * (sample == 0U || sample + 1U == uint(imaging_film_wavelengths) ? 0.5F : 1.0F); }

    static auto observer(const uint sample) -> float3 {
        constexpr uint rows = sizeof(shading_spectrum_observer_cie_1931.matching) / sizeof(packed_float3);
        return sample < rows ? float3(shading_spectrum_observer_cie_1931.matching[sample]) : float3(0.0F);
    }

    static auto value(const constant imaging_film_spectrum& held, const float wavelength) -> float {
        return held.count > 1U ? metal::max(spectral_curve(&held.values[0], int(held.count), {held.shortest, held.interval}, Wavelengths{wavelength, 0.0F}).x, 0.0F) : 0.0F;
    }

    static auto covered(const constant imaging_film_spectrum& held, const float wavelength) -> float {
        const float place = (wavelength - held.shortest) / held.interval;
        return place > -0.5F && place < float(held.count) - 0.5F ? value(held, wavelength) : 0.0F;
    }

    template <typename State, typename Weight>
    [[gnu::always_inline]] static auto integrate(const State none, const Weight draw) -> State {
        return fold(Steps<imaging_film_wavelengths>(), none, [&](const uint sample, const State sum) { return sum + weight(sample) * draw(sample); });
    }
};

struct Film_light {
    shading_lamp lamp;

    static auto of(const shading_lamp stated, const float balance) -> Film_light {
        constexpr float hottest_body = 4000.0F;
        const float temperature = stated.temperature > 0.0F ? stated.temperature : balance;
        const auto body = temperature < hottest_body ? shading_lamp_spectrum_thermal : shading_lamp_spectrum_daylight;
        return {with<&shading_lamp::spectrum, &shading_lamp::temperature>(stated, stated.spectrum == shading_lamp_spectrum_color ? body : stated.spectrum, temperature)};
    }

    auto operator()(const float wavelength) const -> float {
        constexpr float4 places(-0.375F, -0.125F, 0.125F, 0.375F);
        return metal::dot(lamp(Wavelengths{wavelength + shading_spectrum_observer_cie_1931.interval * places, 0.0F}), float4(0.25F));
    }
};

struct Film_metering {
    float4 sensitivity;
    float scene;
    float balanced;
};

struct Film_calibration {
    Film_process_values values;
    Film_metering meter;
    float4 pivot;
    float4 lights;
    float4 grade;
};

struct Film_response {
    float4 light;
    float4 density;
};

struct Film_curve {
    static constexpr constant uint halvings = FLT_MANT_DIG;
    const constant imaging_film_stock* stock;
    imaging_film_development development;
    float grade = 1.0F;
    float4 pivot = 0.0F;

    // --- [LAYERS]

    template <auto Member>
    auto knee() const -> float4 {
        return lanes_of<imaging_film_layer_limit, float>([&](const int layer) { return stock->layers[layer].curve.*Member; });
    }

    auto forming() const -> metal::float4x3 {
        const auto formed = [&](const int layer) { return float3(stock->layers[layer].dyes) * float(stock->layers[layer].curve.contrast > 0.0F); };
        return {formed(0), formed(1), formed(2), formed(3)};
    }

    auto recording() const -> float4 { return float4(float3(1.0F) * forming() > 0.0F); }

    auto dyes(const float4 image) const -> float3 { return forming() * image; }

    auto mean(const float4 image) const -> float { return safe_div(metal::dot(image, recording()), metal::dot(recording(), float4(1.0F))); }

    // --- [DEVELOPMENT]

    auto unexposed() const -> bool { return imaging_film_image(stock->image, development) == imaging_film_image_crystals_unexposed; }

    auto dose() const -> float { return imaging_film_dose(stock->developer, development); }

    auto vigor() const -> float4 {
        return lanes_of<imaging_film_layer_limit, float>([&, given = dose()](const int layer) { return imaging_film_vigor(stock->layers[layer].completion, given); });
    }

    auto speed() const -> float { return stock->developer.speed_gain * metal::log2(dose()); }

    auto contrast() const -> float4 { return vigor() * knee<&imaging_film_characteristic::contrast>(); }

    auto shoulder() const -> float4 {
        const float4 toe = knee<&imaging_film_characteristic::toe>();
        const float4 published = knee<&imaging_film_characteristic::shoulder>();
        return unexposed() ? toe + (published - toe) / vigor() : published;
    }

    auto gain() const -> float4 { return unexposed() ? float4(1.0F) : vigor(); }

    auto ceiling() const -> float4 {
        return gain() * lanes_of<imaging_film_layer_limit, float>([&](const int layer) { return imaging_film_ceiling(stock->layers[layer].curve); });
    }

    auto developed(const float4 exposure) const -> float4 {
        const float4 seen = pivot + grade * (exposure - pivot) + speed();
        const auto bend = [&](const float4 from, const float4 width) __attribute__((always_inline)) {
            const float4 past = seen - from;
            return metal::max(past, 0.0F) + width * metal::log(1.0F + metal::exp(-safe_div(metal::abs(past), width)));
        };
        const float4 rising = bend(knee<&imaging_film_characteristic::toe>(), knee<&imaging_film_characteristic::toe_width>());
        return contrast() * metal::max(rising - bend(shoulder(), knee<&imaging_film_characteristic::shoulder_width>()), 0.0F);
    }

    auto operator()(const float4 exposure) const -> float4 {
        const float4 exposed = developed(exposure);
        return unexposed() ? metal::max(ceiling() - exposed, 0.0F) : exposed;
    }

    auto span() const -> float2 {
        constexpr float tails = 8.0F;
        const bool4 held = knee<&imaging_film_characteristic::contrast>() > 0.0F;
        const auto given = [&](const float4 seen) { return pivot + (seen - speed() - pivot) / grade; };
        const float4 low = metal::select(float4(INFINITY), given(knee<&imaging_film_characteristic::toe>() - tails * knee<&imaging_film_characteristic::toe_width>()), held);
        const float4 high = metal::select(float4(-INFINITY), given(shoulder() + tails * knee<&imaging_film_characteristic::shoulder_width>()), held);
        return float2(metal::min(metal::min3(low.x, low.y, low.z), low.w), metal::max(metal::max3(high.x, high.y, high.z), high.w));
    }

    auto inverse(const float4 image) const -> float4 {
        const float2 range = span();
        const float rising = unexposed() ? -1.0F : 1.0F;
        return bisected<halvings>(Bisection<float4>{float4(range.x), float4(range.y)}, [&](const float4 exposure) { return rising * ((*this)(exposure)-image) < 0.0F; }).middle();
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
            return lanes_of<imaging_film_layer_limit, float>([&](const int layer) { return exposure[layer] - (lost * developed(float4(exposure[layer])))[layer]; });
        };
        const float widest = metal::max(metal::max3(most.x, most.y, most.z), most.w);
        return (*this)(widest > 0.0F ? bisected<halvings>(Bisection<float4>{target, target + widest}, [&](const float4 exposure) { return left(exposure) < target; }).middle() : target);
    }

    // --- [LIGHT]

    auto sensitivity(const float wavelength) const -> float4 {
        return lanes_of<imaging_film_layer_limit, float>([&](const int layer) { return Film_quadrature::covered(stock->layers[layer].sensitivity, wavelength); });
    }

    auto response(const float wavelength, const float4 light) const -> Film_response {
        constexpr float darkest = 1.0e-4F;
        const float3 share = primary_spectra(Wavelengths{wavelength, 0.0F})[0];
        const auto density = [&](const float3 color) { return -metal::log10(metal::max(metal::dot(share, color), darkest)); };
        const float3 absorbed = lanes_of<imaging_film_dye_count, float>([&](const int dye) { return Film_quadrature::value(stock->dyes[dye], wavelength); });
        return {light, float4(absorbed + density(development.tone), Film_quadrature::value(stock->support.density, wavelength) + density(development.tint))};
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
    Film_metering camera[imaging_film_wavelengths];
    Film_response printer[imaging_film_wavelengths];
    Film_response projector[imaging_film_wavelengths];
    Film_calibration calibration[1];
};

struct Film_pipeline {
    const constant imaging_film_process* settings;
    Film_curve negative;
    Film_curve positive;
    const threadgroup Film_basis* basis;

    [[gnu::always_inline]] static auto of(constant imaging_film_process& settings, const threadgroup Film_basis* basis) -> Film_pipeline {
        const Film_curve published{&settings.print.stock, settings.print.development};
        return {&settings, {&settings.camera.stock, settings.camera.development}, {published.stock, published.development, settings.printing.grade, published.inverse(middle_image(published))}, basis};
    }

    // --- [SETTINGS]

    static auto middle_image(const Film_curve& film) -> float4 {
        constexpr float most = 0.9F;
        const metal::float4x3 formed = film.forming();
        const float4 shared = safe_div((formed * float4(1.0F)) * formed, float3(1.0F) * formed, float4(1.0F));
        const float density = film.stock->middle_image > 0.0F ? film.stock->middle_image : 1.0F;
        return metal::min(density / metal::max(shared, FLT_MIN), most * film.ceiling());
    }

    static auto reciprocity(const Film_curve& film, const float seconds) -> float4 {
        const float4 lost = lanes_of<imaging_film_layer_limit, float>([&](const int layer) { return film.stock->layers[layer].reciprocity; });
        return metal::exp2(-lost * metal::log2(metal::max(seconds, 1.0F)));
    }

    auto working() const -> shading_color_gamut { return settings->working.to_xyz.c1.y > 0.0F ? shading_color_gamut(settings->working) : shading_color_gamut(shading_color_gamut_rec709); }

    auto prints() const -> bool { return settings->print.stock.layers[0].curve.contrast > 0.0F; }

    auto shown() const -> const Film_curve& { return prints() ? positive : negative; }

    auto bulb() const -> Film_light { return Film_light::of(settings->print.lamp, positive.stock->balance); }

    // --- [EXPOSURE]

    auto metered() const -> Film_metering {
        const metal::float2x4 meter = Film_quadrature::integrate(metal::float2x4(0.0F), [&](const uint sample) {
            const Film_metering band = basis->camera[sample];
            const float2 light = Film_quadrature::observer(sample).y * float2(band.scene, band.balanced);
            return metal::float2x4(band.sensitivity * band.balanced, float4(light, 0.0F, 0.0F));
        });
        return {meter[0], meter[1].x, meter[1].y};
    }

    auto response(const uint index, const Film_metering meter) const -> float4 {
        const Film_metering band = basis->camera[index % uint(imaging_film_wavelengths)];
        const float4 layers = metal::exp2(settings->camera.stops) * safe_div(band.sensitivity, meter.sensitivity);
        return index < uint(imaging_film_wavelengths) ? layers * band.scene * safe_div(meter.balanced, meter.scene) / gray_card
                                                      : layers * shading_luminous_efficacy * meter.balanced * metal::exp10(-settings->camera.stock.middle_exposure);
    }

    auto exposing(const Film_metering meter) const -> metal::float3x4 {
        const metal::float3x3 entering = gamut_conversion(working(), shading_color_gamut_rec709);
        return Film_quadrature::integrate(metal::float3x4(0.0F), [&](const uint sample) {
            const float3 share = primary_spectra(Wavelengths{Film_quadrature::wavelength(sample), 0.0F})[0] * entering;
            const float4 layers = response(sample, meter);
            return metal::float3x4(layers * share.x, layers * share.y, layers * share.z);
        });
    }

    // --- [PRINTING]

    static auto transmitted(const threadgroup Film_response* bands, const Film_curve& film, const float3 dye) -> float4 {
        const float silver = film.silver(dye);
        const bool apart = film.stock->separate != 0U;
        return fold(Steps<imaging_film_wavelengths>(), float4(0.0F), [&](const uint sample, const float4 held) {
            const Film_response band = bands[sample];
            const float3 own = band.density.xyz * dye;
            const float whole = metal::dot(own, float3(1.0F));
            const float4 image = apart ? float4(own, whole) : float4(whole);
            return held + band.light * film.passed(image + band.density.w + silver);
        });
    }

    auto printer_log_exposure(const float3 dye) const -> float4 { return metal::log10(metal::max(transmitted(basis->printer, negative, dye), FLT_MIN)); }

    auto light_shares() const -> metal::float3x4 {
        const metal::float3x4 lit = Film_quadrature::integrate(metal::float3x4(0.0F), [&](const uint sample) {
            const float at = Film_quadrature::wavelength(sample);
            const float4 layers = positive.sensitivity(at) * bulb()(at);
            const float3 share = primary_spectra(Wavelengths{at, 0.0F})[0];
            return metal::float3x4(layers * share.x, layers * share.y, layers * share.z);
        });
        const float4 whole = lit[0] + lit[1] + lit[2];
        return {safe_div(lit[0], whole), safe_div(lit[1], whole), safe_div(lit[2], whole)};
    }

    [[gnu::always_inline]] auto calibrated() const -> Film_calibration {
        constexpr float reach = 1.5F;
        const Film_metering meter = metered();
        const metal::float3x4 taken = exposing(meter);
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
        return {
            projected(taken, kept),
            meter,
            pivot,
            metal::log10(metal::max(lights * reciprocity(positive, settings->print.seconds), FLT_MIN)) + settings->print.stops * decades_per_stop,
            metal::mix(float4(1.0F), even, settings->printing.tracking)
        };
    }

    auto printing(const float3 dye) const -> float4 {
        const Film_calibration held = basis->calibration[0];
        return held.grade * (printer_log_exposure(dye) - held.pivot) + held.values.aim + held.lights;
    }

    // --- [PROJECTION]

    auto projected_xyz(const float3 dye) const -> float3 {
        const Film_curve& film = shown();
        return fold(Steps<imaging_film_wavelengths>(), float3(0.0F), [&, silver = film.silver(dye)](const uint sample, const float3 held) {
            const Film_response band = basis->projector[sample];
            return held + band.light.xyz * film.passed(float4(metal::dot(band.density.xyz, dye) + band.density.w + silver)).x;
        });
    }

    [[gnu::always_inline]] auto projected(const metal::float3x4 exposing, const float4 kept) const -> Film_process_values {
        const Film_curve& film = shown();
        const metal::float2x3 bare = Film_quadrature::integrate(metal::float2x3(0.0F), [&](const uint sample) {
            const float at = Film_quadrature::wavelength(sample);
            const float3 light = Film_quadrature::observer(sample) * basis->projector[sample].light.w;
            return metal::float2x3(light, light * film.passed(float4(Film_quadrature::value(film.stock->support.density, at))).x);
        });
        const shading_color_gamut gamut = working();
        const metal::float3x3 leaving = transform(gamut.from_xyz);
        const float3 white = bare[0].y > 0.0F ? leaving * bare[0] / bare[0].y : float3(1.0F);
        return {
            .exposing = exposing,
            .transmitting = white_conversion(white, float3(1.0F), 1.0F, gamut) * leaving * safe_div(1.0F, bare[0].y),
            .casting = white_conversion(float3(1.0F), white, 1.0F - settings->projection.adaptation, gamut) * (metal::exp2(settings->projection.stops) * safe_div(bare[0].y, bare[1].y)),
            .aim = positive.pivot,
            .reciprocity = kept,
            .lamp = {float2(settings->projection.center), settings->projection.falloff, settings->projection.flare / (1.0F + settings->projection.flare)}
        };
    }

    // --- [DEVELOPMENT]

    auto tracked(const Film_curve& film, const float4 exposure) const -> float4 {
        const auto gray = [&](const int layer) {
            const float4 image = film.compensated(float4(exposure[layer]));
            return metal::mix(image, film.recording() * film.mean(image), settings->printing.tracking)[layer];
        };
        return prints() ? film.compensated(exposure) : lanes_of<imaging_film_layer_limit, float>(gray);
    }

    // --- [TABLE]

    [[gnu::always_inline]] static auto developing(const Film_curve& film, const float4 flash, const float unit) -> Film_stage_values {
        return {.inhibition = film.released(), .dyes = film.forming(), .flash = flash, .fullest = film.dyes(film.ceiling()), .span = film.span() - unit};
    }

    auto value(const uint at) const -> float4 {
        constexpr uint shared = Film_texels<Film_process_values>::count;
        constexpr uint own = Film_texels<Film_stage_values>::count;
        const auto process = [&] {
            const Film_process_values held = basis->calibration[0].values;
            return Film_texels<Film_process_values>{held}.texels[at];
        };
        const auto camera = [&] { return Film_texels<Film_stage_values>{developing(negative, float4(settings->camera.flash), negative.stock->middle_exposure)}.texels[at - shared]; };
        const auto print = [&] { return Film_texels<Film_stage_values>{developing(positive, settings->print.flash * metal::exp10(positive.pivot), 0.0F)}.texels[at - shared - own]; };
        return at < shared ? process() : at < shared + own ? camera() : at < shared + 2U * own ? print() : float4(0.0F);
    }

    auto curve(const uint2 at) const -> float4 {
        const Film_curve& film = at.y / film_curve_row_count == imaging_film_stage_kind_camera ? negative : positive;
        const float2 span = film.span();
        const float4 exposure = float4(metal::mix(span.x, span.y, float(at.x) / float(film_curve_width - 1U)));
        return at.y % film_curve_row_count == film_curve_row_image ? tracked(film, exposure) : film.developed(exposure);
    }

    auto seen(const float3 dye) const -> float3 {
        const auto printed = [&] {
            const float4 light = metal::log10(metal::exp10(printing(dye)) + settings->print.flash * metal::exp10(positive.pivot));
            return positive.dyes(tracked(positive, light - positive.released() * positive.developed(light)));
        };
        const Film_process_values held = basis->calibration[0].values;
        const float3 light = held.casting * (held.transmitting * projected_xyz(prints() ? printed() : dye)) * (1.0F - held.lamp.flare) + held.lamp.flare;
        return metal::copysign(metal::powr(metal::abs(light), 1.0F / 3.0F), light);
    }

    auto lattice(const uint kind, const float3 filled) const -> float4 {
        const auto shown_log = [&] { return metal::log10(metal::max(projected_xyz(shown().dyes(shown().ceiling()) * filled), FLT_MIN)); };
        const float3 dye = negative.dyes(negative.ceiling()) * filled;
        return kind == 0U ? printing(dye) : kind == 1U ? float4(shown_log(), 0.0F) : float4(seen(dye), 0.0F);
    }

    auto operator()(const uint2 at) const -> float4 {
        const uint points = uint(imaging_film_lattice_points);
        const uint row = at.y - uint(imaging_film_table_rows);
        const float3 place = float3(float(at.x % points), float(row % points), float(at.x / points)) / float(points - 1U);
        const bool spectrum = at.y == film_response_row && at.x < 2U * uint(imaging_film_wavelengths);
        const bool characteristic = at.y < film_response_row && at.x < film_curve_width;
        return at.y >= uint(imaging_film_table_rows) ? lattice(row / points, place * (1.0F + 2.0F * film_lattice_margin) - film_lattice_margin)
               : spectrum                            ? response(at.x, basis->calibration[0].meter)
               : characteristic                      ? curve(at)
               : at.y == film_values_row             ? value(at.x - film_curve_width)
                                                     : float4(0.0F);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <uint Count, typename Value, typename Make>
[[gnu::always_inline]] static inline auto fill_threadgroup_table(threadgroup Value (&table)[Count], const Worker worker, const Make make, const uint used = Count) -> void {
    each_share<Count>(used, worker, [&](const uint index) { table[index] = make(index); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
}

template <uint Count, typename Profile>
[[gnu::always_inline]] static inline auto film_convolution(threadgroup float4 (&weights)[Count], const Worker worker, const Profile profile) {
    constexpr float texel_variance = 1.0F / 12.0F;
    const auto support = [](const imaging_film_spread spread) {
        const float4 deviation = spread.deviation;
        const float reach = metal::ceil(imaging_film_spread_end(metal::max(metal::max3(deviation.x, deviation.y, deviation.z), deviation.w), spread.halo_width));
        const float stride = metal::max(metal::ceil(reach / float(spread_taps)), 1.0F);
        return float2(reach / stride, stride);
    };
    fill_threadgroup_table(weights, worker, [&](const uint index) {
        const imaging_film_spread spread = profile(int(index / spread_taps));
        const float2 taps = support(spread);
        const float tap = float(index % spread_taps + 1U);
        const float apart = tap * taps.y;
        const float4 deviation = spread.deviation;
        const auto bell = [&](const float4 width) { return metal::exp(-0.5F * apart * apart / (width * width + texel_variance)); };
        const auto weight = [&] { return metal::select(float4(0.0F), metal::mix(bell(deviation), bell(spread.halo_width * deviation), spread.halo), deviation > 0.0F); };
        return tap <= taps.x ? weight() : float4(0.0F);
    });
    return [=, &weights](const metal::texture2d<float, metal::access::read> picture, const int plane) {
        const imaging_film_spread spread = profile(plane);
        const float2 taps = support(spread);
        const float extent = float(spread.vertical == 0U ? picture.get_width() : picture.get_height());
        const int2 step = int(metal::min(taps.y, extent)) * int2(spread.vertical == 0U, spread.vertical != 0U);
        const int2 at = int2(grid_position());
        const metal::float2x4 held = fold(Steps<spread_taps>(taps.x), metal::float2x4(clamped(picture, at), float4(1.0F)), [&](const uint tap, const metal::float2x4 sum) {
            const float4 weight = weights[uint(plane) * spread_taps + tap];
            const int2 apart = step * int(tap + 1U);
            return sum + metal::float2x4(weight * (clamped(picture, at + apart) + clamped(picture, at - apart)), 2.0F * weight);
        });
        return held[0] / held[1];
    };
}

[[gnu::always_inline]] static inline auto cloud_profile(constant imaging_film_grain& grain, const uint vertical) {
    const imaging_film_granularity developed = grain.crystals.developed;
    const Dye_clouds clouds = Dye_clouds::of(developed);
    return [clouds, pixel = grain.frame.pixel, vertical](const int plane) { return imaging_film_spread{packed_float4(clouds.radius(plane) / pixel), 0.0F, 1.0F, vertical}; };
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [TABLE]

[[kernel]] void imaging_film_table(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant imaging_film_process& settings [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    threadgroup Film_basis basis;
    const Worker worker{lane, lanes.x * lanes.y};
    const Film_pipeline chain = Film_pipeline::of(settings, &basis);
    each_share<imaging_film_wavelengths>(imaging_film_wavelengths, worker, [&](const uint sample) {
        const float at = Film_quadrature::wavelength(sample);
        const float weight = Film_quadrature::weight(sample);
        const float balance = chain.negative.stock->balance;
        const float lamp = Film_light::of(settings.projection.lamp, chain.shown().stock->balance)(at);
        basis.camera[sample] = Film_metering{chain.negative.sensitivity(at), Film_light::of(settings.camera.lamp, balance)(at), Film_light::of({}, balance)(at)};
        basis.printer[sample] = chain.negative.response(at, chain.positive.sensitivity(at) * (weight * chain.bulb()(at)));
        basis.projector[sample] = chain.shown().response(at, float4(Film_quadrature::observer(sample) * (weight * lamp), lamp));
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    fill_threadgroup_table(basis.calibration, worker, [&](const uint) __attribute__((always_inline)) { return chain.calibrated(); });
    const uint2 at = grid_position();
    output.write(chain(at), at);
}

// --- [EXPOSURE]

[[host_name("imaging_film_exposure")]] [[kernel]] void film_exposure(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> slices [[texture(2)]],
    metal::texture2d<float, metal::access::read> held [[texture(3)]],
    metal::texture2d<float, metal::access::read> table [[texture(4)]],
    metal::texture2d_array<float, metal::access::sample> drawings [[texture(5), function_constant(spectral_marks)]],
    metal::texture2d<float, metal::access::sample> guide [[texture(6), function_constant(spectral_marks)]],
    constant imaging_film_exposure& settings [[buffer(0)]],
    const device imaging_film_gate* const lens [[buffer(1), function_constant(moved_stated)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    constexpr uint most_slices = 256U;
    const Film_table film{table};
    const imaging_film_exposure exposure = settings;
    const bool spectral = exposure.light == imaging_film_light_reflectance || exposure.light == imaging_film_light_radiance;
    threadgroup float4 responses[most_slices];
    const uint2 at = grid_position();
    const bool spectrum_moved = is_function_constant_defined(moved_stated) && moved_stated;
    const bool worn = is_function_constant_defined(spectral_marks) && spectral_marks;
    const auto integrated = [&] {
        const uint count = metal::is_null_texture(slices) ? 0U : metal::min(slices.get_array_size(), most_slices);
        const auto response = [&](const uint slice) {
            const float weight = exposure.interval * (count > 1U && (slice == 0U || slice + 1U == count) ? 0.5F : 1.0F);
            return weight * film.spectral(exposure.light, exposure.shortest + exposure.interval * float(slice));
        };
        fill_threadgroup_table(responses, {lane, lanes.x * lanes.y}, response, count);
        const auto placed = [&](const float2 place, const float3 transmission) {
            return fold(Steps<most_slices>(count), float4(0.0F), [&](const uint slice, const float4 sum) {
                const float light = spectrum_moved ? slices.sample(edge_linear, place, slice).r : slices.read(at, slice).r;
                const auto tint = [&] { return (transmission * primary_spectra(Wavelengths{exposure.shortest + exposure.interval * float(slice), 0.0F})).x; };
                return sum + metal::max(light, 0.0F) * (worn ? tint() : 1.0F) * responses[slice];
            });
        };
        const auto passing = [&] {
            const imaging_film_gate gate = *lens;
            const auto marks = [&](const float2 point, const Film_layers layers) {
                const auto seen = [&] {
                    const Film_marked marked{gate.marking, imaging_film_place_gate, Film_rows::after(lens + 1, gate.marking), {drawings, guide}};
                    return marked.worn(point, layers);
                };
                return worn ? seen() : float4(0.0F);
            };
            const float2 center = graphics::shading::sample_position(at);
            const Film_aperture aperture = aperture_at(center, gate, marks, 1.0F);
            const auto picture_at = [&](const float2 place, const bool) { return placed(place, aperture.transmission); };
            const float4 light = aperture.sampled(picture_at, aperture.under.texel, center, gate.marking.frame);
            return aperture.flicker * (light * aperture.under.share * aperture.opened + film.exposed(aperture.transmission * aperture.reflected));
        };
        return spectrum_moved ? passing() : placed(float2(0.0F), float3(1.0F));
    };
    const auto colored = [&] {
        const float4 color = picture.read(at);
        return exposure.light == imaging_film_light_layers ? color : film.exposed(unpremultiply(color).rgb);
    };
    output.write(film.recorded(spectral ? integrated() : colored(), exposure.flicker, read_or(held, at, float4(0.0F))), at);
}

// --- [DIFFUSION]

[[host_name("imaging_film_spread")]] [[kernel]] void film_spread(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    constant imaging_film_spread& settings [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const uint2 at = grid_position();
    threadgroup float4 weights[spread_taps];
    const auto spread = film_convolution(weights, {lane, lanes.x * lanes.y}, [profile = imaging_film_spread(settings)](const int) { return profile; });
    output.write(spread(light, 0), at);
}

[[host_name("imaging_film_halation")]] [[kernel]] void film_halation(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> light [[texture(1)]],
    constant imaging_film_halo& settings [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const uint2 at = grid_position();
    const imaging_film_halo base = settings;
    threadgroup packed_float3 paths[imaging_film_halation_rays];
    fill_threadgroup_table(paths, {lane, lanes.x * lanes.y}, [&](const uint ray) {
        const Sample_point point = fibonacci_point(ray, uint(imaging_film_halation_rays));
        const float squared = point.scalar();
        return packed_float3(float3(point.around(imaging_film_halation_radius(base.thickness, squared)), dielectric_fresnel(metal::sqrt(1.0F - squared), 1.0F, base.index)));
    });
    const uint coarsest = light.get_num_mip_levels() - 1U;
    const float2 extent = float2(texture_extent(light, coarsest));
    const float2 place = graphics::shading::sample_position(at);
    const metal::float2x4 sum = fold(Steps<imaging_film_halation_rays>(), metal::float2x4(0.0F), [&](const uint ray, const metal::float2x4 held) {
        const float3 path = paths[ray];
        return held + metal::float2x4(path.z * light.sample(level_clamp, (place + path.xy) / extent, metal::level(float(coarsest))), float4(path.z));
    });
    output.write(float4(base.shares) * sum[0] / sum[1], at);
}

// --- [DEVELOPMENT]

[[kernel]] void imaging_film_inhibition(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    constant imaging_film_frame& frame [[buffer(0)]]) {
    const uint2 at = grid_position();
    output.write(Film_table{table}.inhibitor(frame.stage, light.read(at)), at);
}

[[host_name("imaging_film_development")]] [[kernel]] void film_development(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    metal::texture2d<float, metal::access::sample> returned [[texture(2)]],
    metal::texture2d<float, metal::access::read> inhibitor [[texture(3)]],
    metal::texture2d<float, metal::access::read> table [[texture(4)]],
    constant imaging_film_frame& frame [[buffer(0)]],
    constant metal::array<shading_kernel_origin, 2>& spanned [[buffer(1)]]) {
    const uint2 at = grid_position();
    const Film_table film{table};
    const auto pixels = [&](const uint index) { return float2(float(spanned[index].x), float(spanned[index].y)); };
    const auto halo = [&] { return returned.sample(edge_linear, (pixels(0U) + graphics::shading::sample_position(at)) * (float2(texture_extent(returned)) / pixels(1U))); };
    output.write(film.developed(frame.stage, light.read(at) + (metal::is_null_texture(returned) ? float4(0.0F) : halo()), inhibitor.read(at)), at);
}

// --- [IMAGE]

[[host_name("imaging_film_grain")]] [[kernel]] void film_grain(metal::texture2d<float, metal::access::write> fast [[texture(0)]],
    metal::texture2d<float, metal::access::write> medium [[texture(1)]],
    metal::texture2d<float, metal::access::write> slow [[texture(2)]],
    metal::texture2d<float, metal::access::read> image [[texture(3)]],
    constant imaging_film_grain& settings [[buffer(0)]]) {
    const uint2 at = grid_position();
    const imaging_film_grain film = settings;
    const metal::float3x4 drawn = sample_grain_density(film, image.read(at), float2(at));
    const auto& developed = film.crystals.developed;
    const metal::float3x4 grain = developed.cloud_spread > 0.0F ? Dye_clouds::of(developed).mixed(film.crystals, drawn) : drawn;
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
    constant imaging_film_grain& settings [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const uint2 at = grid_position();
    threadgroup float4 weights[imaging_film_population_count * spread_taps];
    const auto spread = film_convolution(weights, {lane, lanes.x * lanes.y}, cloud_profile(settings, 0U));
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
    constant imaging_film_grain& settings [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const uint2 at = grid_position();
    threadgroup float4 weights[imaging_film_population_count * spread_taps];
    const auto grained = [&] {
        const auto spread = film_convolution(weights, {lane, lanes.x * lanes.y}, cloud_profile(settings, 1U));
        return spread(fast, 0) + spread(medium, 1) + spread(slow, 2);
    };
    output.write(float4(Film_table{table}.dyes(settings.frame.stage, image.read(at) + (metal::is_null_texture(fast) ? float4(0.0F) : grained())), 0.0F), at);
}

[[host_name("imaging_picture_grain")]] [[stitchable]] auto picture_grain(const float4 color, const uint2 position, const uint4 part, const device uchar* const step) -> float4 {
    const auto picture = parameters_of<imaging_picture_grain>(step);
    return apply_picture_grain(color, float2(position + part.xy), picture.grain, picture.chroma, picture.scan);
}

// --- [PRINTING]

[[host_name("imaging_film_printing")]] [[kernel]] void film_printing(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> dyes [[texture(1)]],
    metal::texture2d<float, metal::access::read> burn [[texture(2)]],
    metal::texture2d<float, metal::access::read> table [[texture(3)]]) {
    const uint2 at = grid_position();
    output.write(Film_table{table}.printed(dyes.read(at), read_or(burn, at, float4(0.0F))), at);
}

[[kernel]] void imaging_film_transmission(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> dyes [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    constant imaging_film_frame& frame [[buffer(0)]]) {
    const uint2 at = grid_position();
    output.write(float4(Film_table{table}.transmitted(frame.stage, dyes.read(at)), 1.0F), at);
}

// --- [PROJECTION]

[[host_name("imaging_film_projection")]] [[kernel]] void film_projection(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    constant imaging_film_frame& settings [[buffer(0)]]) {
    const uint2 at = grid_position();
    const imaging_film_frame frame = settings;
    output.write(float4(Film_table{table}.projected(light.read(at).rgb, frame.point(graphics::shading::sample_position(at))), 1.0F), at);
}

[[host_name("imaging_film_finish")]] [[kernel]] void film_finish(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> focused [[texture(1)]],
    metal::texture2d<float, metal::access::read> source [[texture(2)]],
    metal::texture2d<float, metal::access::read> table [[texture(3)]],
    constant imaging_film_finish& settings [[buffer(0)]]) {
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
