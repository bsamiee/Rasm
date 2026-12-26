#include <metal_stdlib>

#include "graphics/imaging/media/emulsions.h"
#include "graphics/imaging/media/film_stocks.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/sampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler film_edge(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
constexpr constant float gray_card = 0.18F;
constexpr constant float points_per_stop = 12.0F;
constexpr constant float decades_per_stop = 0.30103F;
constexpr constant uint film_wavelengths = 41U;
constexpr constant float lens_foot = 0.25F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Film_light {
    float temperature;

    auto operator()(const float wavelength) const -> float {
        constexpr float daylight = 4000.0F;
        const Wavelengths at{wavelength, 0.0F};
        return temperature < daylight ? metal_thermal_emitter{temperature, INFINITY, 0.0F}(at).x : metal_daylight{temperature, 1.0F}(at).x;
    }
};

struct Film_timing {
    metal::float3x3 exposing;
    metal::float3x3 showing;
    float3 pivot;
    float3 aim;
    float3 grade;
};

struct Film_bound {
    Film_tables settings;
    Film_stock measured[2];
};

struct Film_chain {
    Film_tables settings;
    Film_curve negative;
    Film_curve positive;
    Film_timing timing;

    [[gnu::always_inline]] static auto of(constant Film_tables& settings) -> Film_chain {
        const constant auto& measured = reinterpret_cast<constant Film_bound&>(settings).measured;
        return {
            settings, {film_stock(settings.camera, &measured[0]), settings.negative}, {film_stock(settings.print, &measured[uint(settings.camera == film_stock_code_measured)]), settings.positive}, {}
        };
    }

    [[gnu::always_inline]] auto with(const Film_timing shared) const -> Film_chain { return {settings, negative, positive, shared}; }

    // --- [INTEGRALS]

    template <typename Weight>
    static auto summed(const Weight weight) {
        return fold(Steps<film_wavelengths>(), decltype(weight(0.0F))(0.0F), [&](const uint row, const auto sum) { return sum + weight(daylight_grid.x + daylight_grid.y * float(row)); });
    }

    static auto seen(const float wavelength) -> float3 { return cie_1931_observer(Wavelengths{wavelength, 0.0F})[0]; }

    auto printed() const -> bool { return settings.print != film_stock_code_none; }

    auto shown_film() const -> Film_curve { return printed() ? positive : negative; }

    auto balance() const -> float { return negative.stock->balance; }

    auto flash() const -> float { return settings.flash * metal::exp10(negative.stock->middle_exposure); }

    auto stray() const -> float { return settings.flare / (1.0F + settings.flare); }

    // --- [EXPOSURE]

    [[gnu::always_inline]] auto exposing() const -> metal::float3x3 {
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

    [[gnu::always_inline]] auto lit(const float3 dye) const -> float3 {
        const Film_light bulb{positive.stock->balance};
        return metal::log10(summed([&](const float at) { return positive.sensitivity(at) * (bulb(at) * negative.transmission(dye, at)); }));
    }

    [[gnu::always_inline]] auto timed() const -> Film_timing {
        constexpr float reach = 1.5F;
        const metal::float3x3 taken = exposing();
        const auto card = [&](const float stops) { return lit(negative(metal::log10(taken * float3(gray_card * metal::exp2(stops)) + flash()))); };
        const float3 pivot = metal::mix(lit(negative(float3(negative.stock->middle_exposure))), card(0.0F), settings.timing);
        const float3 aim = positive.inverse(float3(1.0F));
        const float3 darker = card(-reach) - pivot;
        const float3 lighter = card(reach) - pivot;
        const auto gray = [&](const float3 light) { return positive.inverse(positive.mean(positive(aim + light))); };
        return {taken, showing(), pivot, aim, metal::mix(float3(1.0F), (gray(darker) - gray(lighter)) / (darker - lighter), settings.tracking)};
    }

    [[gnu::always_inline]] auto printing(const float3 dye) const -> float3 {
        return timing.grade * (lit(dye) - timing.pivot) + timing.aim + float3(settings.printer_points) * (decades_per_stop / points_per_stop);
    }

    // --- [PROJECTION]

    [[gnu::always_inline]] auto shown(const float3 dye) const -> float3 {
        const Film_curve film = shown_film();
        const Film_light lamp{settings.lamp};
        return summed([&](const float at) { return seen(at) * (lamp(at) * film.transmission(dye, at)); });
    }

    [[gnu::always_inline]] auto showing() const -> metal::float3x3 {
        constexpr metal::float3x3 cones(float3(0.8951F, -0.7502F, 0.0389F), float3(0.2664F, 1.7135F, -0.0685F), float3(-0.1614F, 0.0367F, 1.0296F));
        constexpr metal::float3x3 returned(float3(0.9869929F, 0.4323053F, -0.0085287F), float3(-0.1470543F, 0.5183603F, 0.0400428F), float3(0.1599627F, 0.0492912F, 0.9684867F));
        const Film_light lamp{settings.lamp};
        const float3 bulb = summed([&](const float at) { return seen(at) * lamp(at); });
        const float3 gain = metal::powr((cones * (transform(settings.working.to_xyz) * float3(1.0F))) / (cones * (bulb / bulb.y)), settings.adaptation);
        const metal::float3x3 adapted = returned * metal::float3x3(cones[0] * gain, cones[1] * gain, cones[2] * gain);
        return transform(settings.working.from_xyz) * adapted * (metal::exp2(settings.projection) / shown(0.0F).y);
    }

    // --- [DEVELOPMENT]

    [[gnu::always_inline]] auto developed(const Film_curve film, const float3 exposure) const -> float3 {
        const auto tracked = [&](const int layer) {
            const float3 dye = film.compensated(exposure[layer]);
            return metal::mix(dye, film.used() * film.mean(dye), settings.tracking)[layer];
        };
        return printed() ? film.compensated(exposure) : layered(tracked);
    }

    // --- [TABLE]

    [[gnu::always_inline]] auto stage(const Film_curve film, const float backing, const uint at) const -> float4 {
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
            float4(float3(settings.lens), lens_foot),
            float4(layered([&](const int layer) { return stock.layers[layer].coating.halation; }) * metal::exp10(-2.0F * backing * stock.antihalation), stock.family.base),
            float4(film.depths(), stock.family.base_index)
        };
        return rows[at];
    }

    [[gnu::always_inline]] auto whole(const uint at) const -> float4 {
        const float4 rows[film_entry_stages] = {
            float4(timing.exposing[0], flash()),
            float4(timing.exposing[1], 0.0F),
            float4(timing.exposing[2], 0.0F),
            float4(timing.showing[0], stray()),
            float4(timing.showing[1], 0.0F),
            float4(timing.showing[2], 0.0F)
        };
        return rows[at];
    }

    [[gnu::always_inline]] auto entry(const uint at) const -> float4 {
        const uint place = at - film_entry_stages;
        const bool camera = place < film_stage_entry_count;
        return at < film_entry_stages                ? whole(at)
               : place < 2U * film_stage_entry_count ? stage(camera ? negative : positive, camera ? settings.backing : 1.0F, place % film_stage_entry_count)
                                                     : float4(0.0F);
    }

    [[gnu::always_inline]] auto curve(const uint2 at) const -> float4 {
        const Film_curve film = at.y / 2U == film_stage_code_camera ? negative : positive;
        const float2 span = film.span();
        const float3 exposure = metal::mix(span.x, span.y, float(at.x) / float(film_curve_width - 1U));
        return float4(at.y % 2U != 0U ? developed(film, exposure) : film(exposure), 0.0F);
    }

    [[gnu::always_inline]] auto shown_through(const float3 filled) const -> float3 {
        const auto formed = [&](const Film_curve film, const float3 light) { return developed(film, light - film.inhibition() * film(light)); };
        const float3 camera = formed(negative, negative.inverse(negative.ceiling() * filled));
        const float3 light = shown(printed() ? formed(positive, printing(camera)) : camera);
        const float3 seen_as = timing.showing * light * (1.0F - stray()) + stray();
        return metal::copysign(metal::powr(metal::abs(seen_as), 1.0F / 3.0F), seen_as);
    }

    [[gnu::always_inline]] auto operator()(const uint2 at) const -> float4 {
        const uint points = uint(film_lattice_points);
        const uint row = at.y - film_curve_rows;
        const float3 place = float3(float(at.x % points), float(row % points), float(at.x / points)) / float(points - 1U);
        const float3 filled = place * (1.0F + 2.0F * film_lattice_margin) - film_lattice_margin;
        return at.y < film_curve_rows ? at.x < film_curve_width        ? curve(at)
                                        : at.y == film_curve_rows - 1U ? entry(at.x - film_curve_width)
                                                                       : float4(0.0F)
               : row < points         ? float4(printing(negative.ceiling() * filled), 0.0F)
               : row < 2U * points    ? float4(metal::log10(shown(shown_film().ceiling() * filled)), 0.0F)
                                      : float4(shown_through(place), 0.0F);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto along_line(const metal::texture2d<float, metal::access::read> picture, const uint2 at, const bool vertical) {
    return [=](const int offset) { return clamped(picture, int2(at) + (vertical ? int2(0, offset) : int2(offset, 0))).rgb; };
}

template <uint Count, typename Value, typename Make>
[[gnu::always_inline]] static inline auto shared_table(threadgroup Value (&table)[Count], const Worker worker, const Make make) -> void {
    each_share<Count>(Count, worker, [&](const uint index) { table[index] = make(index); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
}

[[gnu::always_inline]] static inline auto crystal_spread(
    threadgroup packed_float3 (&weights)[3U * spread_taps], const Worker worker, const Film_crystals crystals, const float pixel, const bool vertical) {
    const auto spot = [=](const int speed) { return Film_spot{crystals.cloud(speed) / pixel, 0.0F}; };
    shared_table(weights, worker, [&](const uint place) { return spot(int(place / spread_taps))(place % spread_taps); });
    return [=, &weights](const metal::texture2d<float, metal::access::read> grain, const int speed) {
        return spread_light(along_line(grain, grid_position(), vertical), spot(speed), &weights[uint(speed) * spread_taps]);
    };
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void film_tables(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant Film_tables& settings [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const uint2 at = grid_position();
    const Film_chain chain = Film_chain::of(settings);
    threadgroup Film_timing shared[1];
    shared_table(shared, {lane, lanes.x * lanes.y}, [&](const uint) __attribute__((always_inline)) { return chain.timed(); });
    output.write(chain.with(shared[0])(at), at);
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
    constant Film_spread& parameters [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const uint2 at = grid_position();
    const float4 cause = Film_table{table}.spread(parameters.format.stage, parameters.cause);
    const Film_spot spot{cause.xyz / parameters.format.pixel, cause.w};
    threadgroup packed_float3 weights[spread_taps];
    shared_table(weights, {lane, lanes.x * lanes.y}, spot);
    output.write(float4(spread_light(along_line(light, at, parameters.vertical != 0U), spot, weights), light.read(at).a), at);
}

[[kernel]] void film_reduction(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> finer [[texture(1)]]) {
    const uint2 at = grid_position();
    const auto [a, b] = clamped_pair<2, 1>(finer, int2(2U * at));
    const auto [c, d] = clamped_pair<2, 1>(finer, int2(2U * at), int2(0, 1));
    output.write(0.25F * (a + b + c + d), at);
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
    shared_table(paths, {lane, lanes.x * lanes.y}, [&](const uint ray) {
        const float squared = (float(ray) + 0.5F) / float(rays);
        const float radius = 2.0F * base.x * metal::sqrt(squared / (1.0F - squared)) / format.pixel;
        return packed_float3(float3(radius * bearing(math_golden_angle * float(ray)), dielectric_fresnel(metal::sqrt(1.0F - squared), 1.0F, base.y)));
    });
    const float2 place = shading::sample_position(at);
    const float4 sum = fold(Steps<rays>(), float4(0.0F), [&](const uint ray, const float4 held) {
        const float3 path = paths[ray];
        return held + path.z * float4(light.sample(film_edge, place + path.xy).rgb, 1.0F);
    });
    output.write(float4(sum.rgb / sum.a, 0.0F), at);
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
    constant Film_format& format [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const uint2 at = grid_position();
    threadgroup packed_float3 weights[3U * spread_taps];
    const auto spread = crystal_spread(weights, {lane, lanes.x * lanes.y}, Film_table{table}.crystals(format.stage), format.pixel, false);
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
    const auto spread = crystal_spread(weights, {lane, lanes.x * lanes.y}, Film_table{table}.crystals(format.stage), format.pixel, true);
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
