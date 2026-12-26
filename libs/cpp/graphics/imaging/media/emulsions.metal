#include <metal_stdlib>

#include "graphics/imaging/media/emulsions.h"
#include "graphics/imaging/media/film_stocks.h"
#include "graphics/shading/color.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/sampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
constexpr constant float gray_card = 0.18F;
constexpr constant float points_per_stop = 12.0F;
constexpr constant float decades_per_stop = 0.30103F;
constexpr constant float lens_halo_fraction = 0.25F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Film_lamp {
    float temperature;
    const constant Film_illuminant* spectrum = nullptr;

    auto operator()(const float wavelength, const uint sample) const -> float {
        constexpr float daylight = 4000.0F;
        const Wavelengths at{wavelength, 0.0F};
        return spectrum != nullptr && spectrum->measured != 0U ? metal::max(spectrum->power[sample], 0.0F)
               : temperature < daylight                        ? metal_thermal_emitter{temperature, INFINITY, 0.0F}(at).x
                                                               : metal_daylight{temperature, 1.0F}(at).x;
    }
};

struct Film_timing {
    metal::float3x3 exposure_matrix;
    metal::float3x3 projection_matrix;
    float3 pivot;
    float3 aim;
    float3 grade;
};

struct Film_table_binding {
    Film_tables settings;
    Film_stock measured[2];
};

struct Film_spectral_tables {
    Film_response printer[film_illuminant_samples];
    Film_response projector[film_illuminant_samples];
    Film_timing timing[1];
};

struct Film_quadrature {
    static auto wavelength(const uint sample) -> float { return cie_1931_observer.shortest + cie_1931_observer.interval * float(sample); }

    static auto weight(const uint sample) -> float { return cie_1931_observer.interval * (sample == 0U || sample + 1U == film_illuminant_samples ? 0.5F : 1.0F); }

    template <typename Weight>
    static auto integrate(const Weight draw) {
        return fold(Steps<film_illuminant_samples>(), decltype(draw(0.0F, 0U))(0.0F), [&](const uint sample, const auto sum) { return sum + weight(sample) * draw(wavelength(sample), sample); });
    }
};

struct Film_pipeline {
    Film_tables settings;
    Film_curve negative;
    Film_curve positive;
    const constant Film_lab* lab;
    float3 camera_reciprocity;
    float3 print_reciprocity;
    const threadgroup Film_spectral_tables* spectral;

    static auto reciprocity_scale(const Film_lab_stage stage) -> float3 {
        const float share = safe_div(stage.exposure_seconds, stage.exposure_reference, 1.0F);
        return share > 0.0F ? metal::exp2(-float3(stage.reciprocity) * metal::log2(share)) : float3(0.0F);
    }

    static auto adjusted_development(const constant Film_stock* stock, const Film_development development, const Film_lab_stage stage) -> Film_curve {
        const float thermal = metal::exp(stage.activation_over_gas_constant * (1.0F / metal::max(stage.temperature_reference, 1.0F) - 1.0F / metal::max(stage.temperature, 1.0F)));
        const float active = stage.development_reference > 0.0F ? (stage.development_seconds / stage.development_reference) * thermal * stage.agitation : 1.0F;
        const float push = development.push + metal::log2(metal::max(active, 0x1p-8F));
        const float activity = shading::removed_share(metal::saturate(active)) / shading::removed_share(1.0F);
        return {stock, {push, development.retained_silver, development.inhibition}, activity};
    }

    [[gnu::always_inline]] static auto of(constant Film_tables& settings, const threadgroup Film_spectral_tables* basis, const constant Film_lab* lab = nullptr) -> Film_pipeline {
        const constant auto& measured = reinterpret_cast<constant Film_table_binding&>(settings).measured;
        const Film_lab_stage camera = lab != nullptr ? lab->camera : Film_lab_stage{};
        const Film_lab_stage print = lab != nullptr ? lab->print : Film_lab_stage{};
        return {
            settings,
            adjusted_development(film_stock(settings.camera, &measured[0]), settings.negative, camera),
            adjusted_development(film_stock(settings.print, &measured[uint(settings.camera == film_stock_code_measured)]), settings.positive, print),
            lab,
            reciprocity_scale(camera),
            reciprocity_scale(print),
            basis
        };
    }

    // --- [INTEGRALS]

    static auto observer_response(const float wavelength) -> float3 { return cie_1931_observer(Wavelengths{wavelength, 0.0F})[0]; }

    auto has_print_stock() const -> bool { return settings.print != film_stock_code_none; }

    auto projection_stock() const -> Film_curve { return has_print_stock() ? positive : negative; }

    auto balance() const -> float { return negative.stock->balance; }

    auto flash() const -> float { return settings.flash * metal::exp10(negative.stock->middle_exposure); }

    auto flare_fraction() const -> float { return settings.flare / (1.0F + settings.flare); }

    // --- [EXPOSURE]

    [[gnu::always_inline]] auto exposure_matrix() const -> metal::float3x3 {
        const metal::float3x3 entering = gamut_conversion(settings.working, rec709_gamut);
        const Film_lamp scene{settings.illuminant > 0.0F ? settings.illuminant : balance(), lab != nullptr ? &lab->scene : nullptr};
        const Film_lamp balanced{balance()};
        const metal::float3x3 taken = Film_quadrature::integrate([&](const float at, const uint index) {
            const float3 layers = negative.sensitivity(at) * scene(at, index);
            const float3 share = spectral_rows(primary_spectra, daylight_grid, Wavelengths{at, 0.0F})[0] * entering;
            return metal::float3x3(layers * share.x, layers * share.y, layers * share.z);
        });
        const float3 gray = Film_quadrature::integrate([&](const float at, const uint index) { return negative.sensitivity(at) * balanced(at, index); });
        const float2 light = Film_quadrature::integrate([&](const float at, const uint index) { return observer_response(at).y * float2(scene(at, index), balanced(at, index)); });
        const float3 scale = metal::exp2(settings.exposure) * metal::exp10(negative.stock->middle_exposure) / gray_card * safe_div(light.y, light.x) * safe_div(float3(1.0F), gray);
        return {scale * taken[0], scale * taken[1], scale * taken[2]};
    }

    // --- [PRINTING]

    [[gnu::always_inline]] auto printer(const uint index) const -> Film_response {
        const float at = Film_quadrature::wavelength(index);
        const Film_lamp bulb{positive.stock->balance, lab != nullptr ? &lab->printer : nullptr};
        return negative.response(at, positive.sensitivity(at) * (Film_quadrature::weight(index) * bulb(at, index)));
    }

    static auto transmitted(const threadgroup Film_response* bands, const Film_curve film, const float3 dye) -> float3 {
        const float3 light = fold(Steps<film_illuminant_samples>(), float3(0.0F), [&](const uint index, const float3 held) {
            const Film_response response = bands[index];
            return held + response(dye);
        });
        return light * metal::exp10(-film.development.retained_silver * film.mean(dye).x);
    }

    [[gnu::always_inline]] auto printer_log_exposure(const float3 dye) const -> float3 { return metal::log10(metal::max(transmitted(spectral->printer, negative, dye), FLT_MIN)); }

    [[gnu::always_inline]] auto calibrate_printer() const -> Film_timing {
        constexpr float reach = 1.5F;
        const metal::float3x3 taken = exposure_matrix();
        const auto card = [&](const float stops) {
            return printer_log_exposure(negative(metal::log10(metal::max(camera_reciprocity * (taken * float3(gray_card * metal::exp2(stops)) + flash()), FLT_MIN))));
        };
        const float3 pivot = metal::mix(printer_log_exposure(negative(float3(negative.stock->middle_exposure))), card(0.0F), settings.timing);
        const float3 aim = positive.inverse(float3(1.0F));
        const float3 darker = card(-reach) - pivot;
        const float3 lighter = card(reach) - pivot;
        const auto gray = [&](const float3 light) { return positive.inverse(positive.mean(positive(aim + light))); };
        return {taken, projection_matrix(), pivot, aim, metal::mix(float3(1.0F), safe_div(gray(darker) - gray(lighter), darker - lighter, float3(1.0F)), settings.tracking)};
    }

    [[gnu::always_inline]] auto printing(const float3 dye) const -> float3 {
        const Film_timing timing = spectral->timing[0];
        return timing.grade * (printer_log_exposure(dye) - timing.pivot) + timing.aim + float3(settings.printer_points) * (decades_per_stop / points_per_stop)
               + metal::log10(metal::max(print_reciprocity, FLT_MIN));
    }

    // --- [PROJECTION]

    [[gnu::always_inline]] auto projector(const uint index) const -> Film_response {
        const float at = Film_quadrature::wavelength(index);
        const Film_lamp lamp{settings.lamp, lab != nullptr ? &lab->projector : nullptr};
        return projection_stock().response(at, observer_response(at) * (Film_quadrature::weight(index) * lamp(at, index)));
    }

    [[gnu::always_inline]] auto projected_xyz(const float3 dye) const -> float3 { return transmitted(spectral->projector, projection_stock(), dye); }

    [[gnu::always_inline]] auto projection_matrix() const -> metal::float3x3 {
        constexpr metal::float3x3 cones(float3(0.8951F, -0.7502F, 0.0389F), float3(0.2664F, 1.7135F, -0.0685F), float3(-0.1614F, 0.0367F, 1.0296F));
        constexpr metal::float3x3 returned(float3(0.9869929F, 0.4323053F, -0.0085287F), float3(-0.1470543F, 0.5183603F, 0.0400428F), float3(0.1599627F, 0.0492912F, 0.9684867F));
        const Film_lamp lamp{settings.lamp, lab != nullptr ? &lab->projector : nullptr};
        const float3 bulb = Film_quadrature::integrate([&](const float at, const uint index) { return observer_response(at) * lamp(at, index); });
        const float3 wanted = cones * (transform(settings.working.to_xyz) * float3(1.0F));
        const float3 measured = cones * safe_div(bulb, float3(bulb.y));
        const float3 gain = metal::powr(metal::max(safe_div(wanted, measured, float3(1.0F)), 0.0F), settings.adaptation);
        const metal::float3x3 adapted = returned * metal::float3x3(cones[0] * gain, cones[1] * gain, cones[2] * gain);
        return transform(settings.working.from_xyz) * adapted * safe_div(metal::exp2(settings.projection), projected_xyz(0.0F).y);
    }

    // --- [DEVELOPMENT]

    [[gnu::always_inline]] auto developed(const Film_curve film, const float3 exposure) const -> float3 {
        const auto tracked = [&](const int layer) {
            const float3 dye = film.compensated(exposure[layer]);
            return metal::mix(dye, film.used() * film.mean(dye), settings.tracking)[layer];
        };
        return has_print_stock() ? film.compensated(exposure) : layered(tracked);
    }

    // --- [TABLE]

    [[gnu::always_inline]] auto stage_table_row(const Film_curve film, const float backing, const uint at) const -> float4 {
        const constant Film_stock& stock = *film.stock;
        const Film_crystals crystals = Film_crystals::of(film);
        const metal::float3x3 lost = film.inhibition();
        const float4 rows[film_stage_entry_count] = {
            float4(film.span(), crystals.cloud_density, crystals.size_spread),
            float4(crystals.ceiling, 0.0F),
            float4(crystals.mass[0], 0.0F),
            float4(crystals.mass[1], 0.0F),
            float4(crystals.mass[2], 0.0F),
            float4(crystals.fog, 0.0F),
            float4(lost[0], 0.0F),
            float4(lost[1], 0.0F),
            float4(lost[2], 0.0F),
            float4(layered([&](const int layer) { return stock.layers[layer].scatter; }), 0.0F),
            float4(float3(stock.family.inhibitor_reach), 0.0F),
            float4(float3(settings.lens), lens_halo_fraction),
            float4(layered([&](const int layer) { return stock.layers[layer].coating.halation; }) * metal::exp10(-2.0F * backing * stock.antihalation), stock.family.base),
            float4(film.depths(), stock.family.base_index)
        };
        return rows[at];
    }

    [[gnu::always_inline]] auto process_table_row(const uint at) const -> float4 {
        const Film_timing timing = spectral->timing[0];
        const float4 rows[film_entry_stages] = {
            float4(timing.exposure_matrix[0], flash()),
            float4(timing.exposure_matrix[1], 0.0F),
            float4(timing.exposure_matrix[2], 0.0F),
            float4(timing.projection_matrix[0], flare_fraction()),
            float4(timing.projection_matrix[1], 0.0F),
            float4(timing.projection_matrix[2], 0.0F),
            float4(camera_reciprocity, 0.0F)
        };
        return rows[at];
    }

    [[gnu::always_inline]] auto metadata_texel(const uint at) const -> float4 {
        const uint place = at - film_entry_stages;
        const bool camera = place < film_stage_entry_count;
        return at < film_entry_stages                ? process_table_row(at)
               : place < 2U * film_stage_entry_count ? stage_table_row(camera ? negative : positive, camera ? settings.backing : 1.0F, place % film_stage_entry_count)
                                                     : float4(0.0F);
    }

    [[gnu::always_inline]] auto curve(const uint2 at) const -> float4 {
        const Film_curve film = at.y / 2U == film_stage_code_camera ? negative : positive;
        const float2 span = film.span();
        const float3 exposure = metal::mix(span.x, span.y, float(at.x) / float(film_curve_width - 1U));
        return float4(at.y % 2U != 0U ? developed(film, exposure) : film(exposure), 0.0F);
    }

    [[gnu::always_inline]] auto projected_dye_response(const float3 filled) const -> float3 {
        const auto formed = [&](const Film_curve film, const float3 light) { return developed(film, light - film.inhibition() * film(light)); };
        const float3 camera = formed(negative, negative.inverse(negative.ceiling() * filled));
        const float3 light = projected_xyz(has_print_stock() ? formed(positive, printing(camera)) : camera);
        const float3 seen_as = spectral->timing[0].projection_matrix * light * (1.0F - flare_fraction()) + flare_fraction();
        return metal::copysign(metal::powr(metal::abs(seen_as), 1.0F / 3.0F), seen_as);
    }

    [[gnu::always_inline]] auto operator()(const uint2 at) const -> float4 {
        const uint points = uint(film_lattice_points);
        const uint row = at.y - film_curve_rows;
        const float3 place = float3(float(at.x % points), float(row % points), float(at.x / points)) / float(points - 1U);
        const float3 filled = place * (1.0F + 2.0F * film_lattice_margin) - film_lattice_margin;
        return at.y < film_curve_rows ? at.x < film_curve_width        ? curve(at)
                                        : at.y == film_curve_rows - 1U ? metadata_texel(at.x - film_curve_width)
                                                                       : float4(0.0F)
               : row < points         ? float4(printing(negative.ceiling() * filled), 0.0F)
               : row < 2U * points    ? float4(metal::log10(metal::max(projected_xyz(projection_stock().ceiling() * filled), FLT_MIN)), 0.0F)
                                      : float4(projected_dye_response(place), 0.0F);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto read_film_line(const metal::texture2d<float, metal::access::read> picture, const uint2 at, const bool vertical) {
    return [=](const int offset) { return clamped(picture, int2(at) + (vertical ? int2(0, offset) : int2(offset, 0))).rgb; };
}

template <uint Count, typename Value, typename Make>
[[gnu::always_inline]] static inline auto fill_threadgroup_table(threadgroup Value (&table)[Count], const Worker worker, const Make make) -> void {
    each_share<Count>(Count, worker, [&](const uint index) { table[index] = make(index); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
}

static inline auto film_table_texel(constant Film_tables& settings, const constant Film_lab* lab, threadgroup Film_spectral_tables& basis, const Worker worker, const uint2 at) -> float4 {
    const Film_pipeline chain = Film_pipeline::of(settings, &basis, lab);
    each_share<film_illuminant_samples>(film_illuminant_samples, worker, [&](const uint index) {
        basis.printer[index] = chain.printer(index);
        basis.projector[index] = chain.projector(index);
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    fill_threadgroup_table(basis.timing, worker, [&](const uint) __attribute__((always_inline)) { return chain.calibrate_printer(); });
    return chain(at);
}

[[gnu::always_inline]] static inline auto prepare_crystal_convolution(
    threadgroup packed_float3 (&weights)[3U * spread_taps], const Worker worker, const Film_crystals crystals, const float pixel, const bool vertical) {
    const auto spot = [=](const int speed) { return Film_spread_profile{crystals.cloud(speed) / pixel, 0.0F}; };
    fill_threadgroup_table(weights, worker, [&](const uint place) { return spot(int(place / spread_taps))(place % spread_taps); });
    return [=, &weights](const metal::texture2d<float, metal::access::read> grain, const int speed) {
        return convolve_film_line(read_film_line(grain, grid_position(), vertical), spot(speed), &weights[uint(speed) * spread_taps]);
    };
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [TABLE_GENERATION]

[[kernel]] void film_tables(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant Film_tables& settings [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    threadgroup Film_spectral_tables basis;
    const uint2 at = grid_position();
    output.write(film_table_texel(settings, nullptr, basis, {lane, lanes.x * lanes.y}, at), at);
}

[[kernel]] void film_lab_tables(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant Film_tables& settings [[buffer(0)]],
    constant Film_lab& lab [[buffer(1)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    threadgroup Film_spectral_tables basis;
    const uint2 at = grid_position();
    output.write(film_table_texel(settings, &lab, basis, {lane, lanes.x * lanes.y}, at), at);
}

// --- [COLOR_TRANSFORM]

[[stitchable]] auto film(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(Film_table{parameters_of<Film_parameters>(step).table}(color.rgb), color.a);
}

// --- [EXPOSURE]

[[kernel]] void film_exposure(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    constant Film_exposure& parameters [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float4 color = picture.read(at);
    const Film_table film{table};
    output.write(float4(film.recorded(film.exposed(unpremultiply_translucent(color).rgb), parameters.flicker), color.a), at);
}

[[kernel]] void film_layer_exposure(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> layers [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    constant Film_exposure& parameters [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float4 light = layers.read(at);
    const Film_table film{table};
    output.write(float4(film.recorded(light.rgb, parameters.flicker), light.a), at);
}

[[kernel]] void film_spectral_capture(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> spectral_exposure [[texture(1)]],
    constant Film_tables& settings [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const Film_curve camera = Film_pipeline::of(settings, nullptr).negative;
    const Film_lamp balanced{camera.stock->balance};
    const Worker worker{lane, lanes.x * lanes.y};
    threadgroup packed_float3 calibration[1];
    fill_threadgroup_table(calibration, worker, [&](const uint) {
        const float4 meter =
            Film_quadrature::integrate([&](const float at, const uint sample) { return balanced(at, sample) * float4(camera.sensitivity(at), Film_pipeline::observer_response(at).y); });
        return packed_float3(safe_div(float3(luminous_efficacy * meter.w), meter.rgb));
    });
    threadgroup packed_float3 channels[film_illuminant_samples];
    fill_threadgroup_table(channels, worker, [&](const uint sample) { return packed_float3(Film_quadrature::weight(sample) * camera.sensitivity(Film_quadrature::wavelength(sample))); });
    const uint2 at = grid_position();
    const uint2 source = metal::min(at, texture_extent(spectral_exposure) - 1U);
    const float3 captured = fold(Steps<film_illuminant_samples>(spectral_exposure.get_array_size()), float3(0.0F), [&](const uint sample, const float3 held) {
        return held + metal::max(spectral_exposure.read(source, sample).r, 0.0F) * float3(channels[sample]);
    });
    const float3 exposure = metal::exp2(settings.exposure) * captured * float3(calibration[0]);
    output.write(float4(exposure, spectral_exposure.read(source, 0U).a), at);
}

[[kernel]] void film_exposure_with_leak(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> leak [[texture(2)]],
    metal::texture2d<float, metal::access::read> table [[texture(3)]],
    constant Film_exposure& parameters [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float4 color = picture.read(at);
    const Film_table film{table};
    const float3 exposed = film.exposed(unpremultiply_translucent(color).rgb);
    output.write(float4(film.recorded(exposed, parameters.flicker, leak.read(at).rgb), color.a), at);
}

// --- [DIFFUSION]

[[kernel]] void film_spread(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> light [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    constant Film_spread& parameters [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const uint2 at = grid_position();
    const float4 cause = Film_table{table}.spread(parameters.format.stage, parameters.cause);
    const Film_spread_profile spot{cause.xyz / parameters.format.pixel, cause.w};
    threadgroup packed_float3 weights[spread_taps];
    fill_threadgroup_table(weights, {lane, lanes.x * lanes.y}, spot);
    output.write(float4(convolve_film_line(read_film_line(light, at, parameters.vertical != 0U), spot, weights), light.read(at).a), at);
}

[[kernel]] void film_reduction(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> finer [[texture(1)]]) {
    const uint2 at = grid_position();
    const float2 step = float2(texture_extent(finer)) / float2(texture_extent(output));
    output.write(area_average(finer, shading::sample_position(at) * step, step), at);
}

[[kernel]] void film_halation(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> light [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    constant Film_format& format [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    constexpr uint rays = 128U;
    const uint2 at = grid_position();
    const float2 base = Film_table{table}.base(format.stage);
    threadgroup packed_float3 paths[rays];
    fill_threadgroup_table(paths, {lane, lanes.x * lanes.y}, [&](const uint ray) {
        const float squared = (float(ray) + 0.5F) / float(rays);
        const float radius = 2.0F * base.x * metal::sqrt(squared / (1.0F - squared)) / format.pixel;
        return packed_float3(float3(radius * bearing(math_golden_angle * float(ray)), dielectric_fresnel(metal::sqrt(1.0F - squared), 1.0F, base.y)));
    });
    const float2 place = shading::sample_position(at);
    const float4 sum = fold(Steps<rays>(), float4(0.0F), [&](const uint ray, const float4 held) {
        const float3 path = paths[ray];
        return held + path.z * float4(light.sample(linear_clamp, place + path.xy).rgb, 1.0F);
    });
    output.write(float4(sum.rgb / sum.a, 0.0F), at);
}

// --- [DEVELOPMENT]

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
    const float3 halo = film.returned(format.stage) * returned.sample(linear_clamp, shading::sample_position(at) * scale).rgb;
    output.write(float4(film.developed(format.stage, light.read(at).rgb + halo, inhibitor.read(at).rgb), 0.0F), at);
}

// --- [GRAIN]

[[kernel]] void film_clouds(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> medium_output [[texture(1)]],
    metal::texture2d<float, metal::access::write> slow_output [[texture(2)]],
    metal::texture2d<float, metal::access::read> fast [[texture(3)]],
    metal::texture2d<float, metal::access::read> medium [[texture(4)]],
    metal::texture2d<float, metal::access::read> slow [[texture(5)]],
    metal::texture2d<float, metal::access::read> table [[texture(6)]],
    constant Film_format& format [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const uint2 at = grid_position();
    threadgroup packed_float3 weights[3U * spread_taps];
    const auto spread = prepare_crystal_convolution(weights, {lane, lanes.x * lanes.y}, Film_table{table}.crystals(format.stage), format.pixel, false);
    output.write(float4(spread(fast, 0), 0.0F), at);
    medium_output.write(float4(spread(medium, 1), 0.0F), at);
    slow_output.write(float4(spread(slow, 2), 0.0F), at);
}

[[kernel]] void film_image(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> dyes [[texture(1)]],
    metal::texture2d<float, metal::access::read> fast [[texture(2)]],
    metal::texture2d<float, metal::access::read> medium [[texture(3)]],
    metal::texture2d<float, metal::access::read> slow [[texture(4)]],
    metal::texture2d<float, metal::access::read> table [[texture(5)]],
    constant Film_format& format [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const uint2 at = grid_position();
    threadgroup packed_float3 weights[3U * spread_taps];
    const auto spread = prepare_crystal_convolution(weights, {lane, lanes.x * lanes.y}, Film_table{table}.crystals(format.stage), format.pixel, true);
    output.write(dyes.read(at) + float4(spread(fast, 0) + spread(medium, 1) + spread(slow, 2), 0.0F), at);
}

// --- [PRINTING_AND_PROJECTION]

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

[[kernel]] void film_coverage(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> focused [[texture(1)]],
    metal::texture2d<float, metal::access::read> source [[texture(2)]]) {
    const uint2 at = grid_position();
    output.write(premultiply(float4(focused.read(at).rgb, source.read(at).a)), at);
}
