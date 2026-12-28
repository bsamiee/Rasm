#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/lobes.h"
#include "graphics/shading/textures.h"
#include "inks.h"
#include "paper.h"
#include "screens.h"
#include "spot_colors.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Printed_surface {
    float3 color;
    float height;
    float2 slope;
    float roughness;
    float opacity;
    float3 ink_transmission;
};

struct Reflectance_to_rgb {
    auto operator()(const Band_spectrum reflected, const Plate_films) const -> float3 { return reflected.color(); }
};

struct Illuminant_response {
    metal::texture2d<float, metal::access::read> table;
    metal::texture2d<float, metal::access::read> inks;
    uint count;

    auto response(const uint row, const Band_spectrum through) const -> float4 {
        const auto coefficients = [&](const uint first) {
            return metal::float4x4(table.read(uint2(first, row)), table.read(uint2(first + 1U, row)), table.read(uint2(first + 2U, row)), table.read(uint2(first + 3U, row)));
        };
        return coefficients(0U) * through.shorter + coefficients(4U) * through.longer;
    }

    auto operator()(const Band_spectrum reflected, const Plate_films near) const -> float3 {
        struct Emitted {
            Band_spectrum through;
            float3 color;
        };

        const auto over = [&](const uint index, const Emitted held) {
            const uint plate = count - 1U - index;
            const float share = near[plate];
            const auto lit = [&] {
                const float4 light = response(plate + 1U, held.through);
                const Band_spectrum passed = filmed(solved_ink(inks, plate), share).passed;
                return Emitted{product(held.through, passed), held.color + light.rgb * (light.a * metal::saturate(share))};
            };
            return share > 0.0F ? lit() : held;
        };
        const Emitted light = fold(Steps<print_limit_plates>(count), Emitted{1.0F, response(0U, reflected).rgb}, over);
        return metal::max(light.color, 0.0F);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto sample_spectral_power(const constant metal_sampled_spectrum& spectrum, const Wavelengths at) -> float4 {
    constexpr uint samples = sizeof(spectrum.values) / sizeof(float);
    const bool4 within = at.length >= spectrum.shortest && at.length <= spectrum.shortest + float(samples - 1U) * spectrum.interval;
    return spectrum.interval > 0.0F ? metal::select(float4(0.0F), metal::max(spectrum(at), 0.0F), within) : float4(0.0F);
}

template <typename Color>
static inline auto sample_printed_surface(const uint2 position,
    const uint2 extent,
    const metal::array<metal::texture2d<float, metal::access::sample>, 2> films,
    const metal::texture2d<float, metal::access::read> inks,
    const metal::texture2d<float, metal::access::sample> relief,
    const constant Print_process& process,
    const constant Paper_sheet& sheet,
    const Color shade) -> Printed_surface {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const Paper_stock stock = process.stock;
    const float texel = process.texel_size;
    const Sheet_window window{float2(process.center), float2(extent) * texel};
    const float2 point = window.place(position, texel);
    const uint field = pcg(uint3(sheet.seed, 2U, 0U)).x;
    const Sheet_form form = sheet_form(sheet, stock.relaxation, stock.tooth_size, point, texel);

    const auto ink_coverage_at = [&](const float2 place) {
        const float2 uv = window(place);
        return Plate_films{films[0].sample(smooth, uv), metal::is_null_texture(films[1]) ? float4(0.0F) : films[1].sample(smooth, uv)};
    };
    const auto apply_ink_loss = [&](const Plate_films local_coverage) { return local_coverage.mapped([&](const float4 film) { return film * (1.0F - form.bare); }); };
    const Plate_films local_coverage = ink_coverage_at(form.picture);
    const Plate_films near = apply_ink_loss(local_coverage);
    const auto scattered = [&] {
        constexpr uint taps = 12U;
        const Plate_films sum = fold(Steps<taps>(), local_coverage, [&](const uint tap, const Plate_films held) {
            const float radius = -stock.scattering * metal::log(1.0F - (float(tap) + 0.5F) / float(taps));
            const Plate_films there = ink_coverage_at(form.picture + radius * bearing(math_golden_angle * float(tap)));
            return Plate_films{held.first + there.first, held.second + there.second};
        });
        return Plate_films{sum.first / float(taps + 1U), sum.second / float(taps + 1U)};
    };
    const Plate_films scattered_coverage = stock.scattering > 0.5F * texel ? apply_ink_loss(scattered()) : near;

    const auto ink_relief_at = [&](const float2 step) {
        const float2 place = form.picture + step * texel;
        const float carried = metal::is_null_texture(relief) ? 0.0F : relief.sample(smooth, window(place)).r;
        const Plate_films there = apply_ink_loss(ink_coverage_at(place));
        return carried + fold(Steps<print_limit_plates>(process.count), 0.0F, [&](const uint plate, const float held) {
            return held + there[plate] * process.press.film * (1.0F + process.plates[plate].load) - metal::saturate(there[plate]) * process.press.bite;
        });
    };
    const float2 relief_slope = float2(ink_relief_at(float2(1.0F, 0.0F)) - ink_relief_at(float2(-1.0F, 0.0F)), ink_relief_at(float2(0.0F, 1.0F)) - ink_relief_at(float2(0.0F, -1.0F))) / (2.0F * texel);
    const Dual<2> tooth = metal::is_null_texture(relief) ? Dual<2>(stock.tooth) * tooth_of(stock, form.picture, texel, process.seed) : Dual<2>(0.0F);
    const float2 slope = form.slope + relief_slope + tooth.slope;

    const Film_variation clouds{stock.formation, stock.formation_size, stock.formation_size, 0.0F};
    const float formation_gain = 1.0F + stock.formation * varied(clouds, point, texel, branch(field, 1U));
    const Boolean_model flecks{.size = stock.fleck_length, .least = 0.4F, .spacing = stock.fleck_spacing};
    const float fleck_coverage = stock.fleck_spacing > 0.0F ? hairs(flecks, point, texel, branch(field, 2U), 0.25F * stock.tooth_size) : 0.0F;
    const float3 aged_reflectance = metal::pow(float3(sheet.age.color), form.browning);
    const auto show_through = [&] { return 1.0F - stock.show_through * metal::saturate(ink_coverage_at(float2(-form.picture.x, form.picture.y)).total()); };
    const float backing_transmission = stock.show_through > 0.0F ? show_through() : 1.0F;
    const Band_spectrum paper =
        product(sheet_bands(process.stock), Band_spectrum::reflecting(aged_reflectance * (formation_gain * backing_transmission * (1.0F - stock.fleck_depth * fleck_coverage))));

    const Printed_light layers = printed_layers(
        process.count,
        [&](const uint plate) { return solved_ink(inks, plate); },
        [&](const uint plate) { return unresolved_contrast(process.plates[plate].screen, stock, texel); },
        near,
        scattered_coverage);
    const Band_spectrum reflected = printed_reflectance(paper, layers);
    const float3 color = shade(reflected, near) * (1.0F - form.charred);
    const float surface_roughness = fold(Steps<print_limit_plates>(process.count), stock.roughness, [&](const uint plate, const float held) {
        return metal::mix(held, metal::saturate(process.press.roughness + process.plates[plate].dulling), metal::saturate(near[plate]));
    });
    const auto transmitted = [](const float4 returned) { return metal::sqrt(metal::saturate(returned)); };
    return {
        color, form.height + ink_relief_at(float2(0.0F)) + tooth.value, slope, metal::max(surface_roughness, 0.02F), shape_coverage(-form.inside, texel), layers.passed.mapped(transmitted).color()
    };
}

static inline auto shade_printed_surface(const Printed_surface surface, const Sheet_light lamp) -> float4 {
    const float3 eye(0.0F, 0.0F, 1.0F);
    const float3 light(lamp.toward);
    const float3 toward = safe_div(light, float3(metal::length(light)), eye);
    const metal::float3x3 frame = shading::basis(float3(-surface.slope, 1.0F));
    const float3 view = eye * frame;
    const float3 incident = toward * frame;
    const float direct = 1.0F - lamp.ambient;
    const float shade = lamp.ambient * (0.5F + 0.5F * view.z) + direct * metal::max(incident.z, 0.0F);
    const auto reflected = [&] {
        const auto binder = [](const float cosine) { return float3(dielectric_fresnel(cosine, binder_index)); };
        return shading::Microfacets::rough(surface.roughness).mirrored(view, incident, 0.0F, binder).value;
    };
    const float3 sheen = direct > 0.0F && incident.z > 0.0F ? M_PI_F * direct * reflected() : float3(0.0F);
    return premultiply(float4(surface.color * shade + sheen, surface.opacity));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [ILLUMINANT_TABLE]

[[kernel]] void print_lamp_table(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Print_illuminant& illumination [[buffer(0)]]) {
    struct Light {
        float3 seen;
        float luminance;
        float incident;
        float emitted;
        float absorbed;
    };

    const uint2 at = grid_position();
    const constant Ink_fluorescence* ink = at.y > 0U ? &illumination.inks[at.y - 1U] : nullptr;
    const auto integrated = [&] {
        constexpr uint rows = sizeof(cie_1931_observer.matching) / sizeof(packed_float3);
        const float start = cie_1931_observer.shortest;
        const float end = start + float(rows - 1U) * cie_1931_observer.interval;
        const bool measured = illumination.lamp.interval > 0.0F;
        const metal_spectral_quadrature range{measured ? metal::min(start, illumination.lamp.shortest) : start, end, metal_spectral_most_wavelengths, 0.5F, 1.0F};
        const auto center = [](const uint band) { return band < 4U ? shorter_band_centers[band] : longer_band_centers[band - 4U]; };
        const float middle = center(at.x);
        const Light total = fold(Steps<metal_spectral_most_wavelengths / 4U>(range.bundles()), Light{}, [&](const uint bundle, const Light held) {
            const Spectral_sample sample = range(bundle);
            const float4 wave = sample.at.length;
            const float4 lower = at.x == 0U ? float4(1.0F) : metal::saturate((wave - center(at.x - 1U)) / (middle - center(at.x - 1U)));
            const float4 upper = at.x + 1U == print_lamp_table_width ? float4(1.0F) : metal::saturate((center(at.x + 1U) - wave) / (center(at.x + 1U) - middle));
            const float4 band = lower * upper;
            const float4 power = sample.width * (measured ? sample_spectral_power(illumination.lamp, sample.at) : illuminant_d65(sample.at));
            const float4 emission = ink != nullptr ? sample.width * sample_spectral_power(ink->emission, sample.at) : power;
            const float4 absorbed = ink != nullptr ? power * metal::saturate(sample_spectral_power(ink->excitation, sample.at)) : float4(0.0F);
            const auto matching = cie_1931_observer(sample.at);
            const float4 visible = float4(wave >= start);
            return Light{
                held.seen + matching * (visible * emission * band),
                held.luminance + (matching * (visible * power)).y,
                held.incident + metal::dot(power, float4(1.0F)),
                held.emitted + metal::dot(emission, float4(1.0F)),
                held.absorbed + metal::dot(absorbed, band)
            };
        });
        const float reference = total.luminance > 0.0F ? total.luminance : total.incident;
        const float3 color = safe_div(transform(rec709_gamut.from_xyz) * total.seen, float3(ink != nullptr ? total.emitted : reference));
        return float4(color, ink != nullptr ? ink->efficiency * safe_div(total.absorbed, reference) : 0.0F);
    };
    output.write(ink == nullptr || ink->efficiency > 0.0F ? integrated() : float4(0.0F), at);
}

// --- [RELIEF]

[[kernel]] void sheet_relief(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> loss [[texture(1)]],
    constant Print_process& process [[buffer(0)]],
    constant Paper_sheet& sheet [[buffer(2)]]) {
    const uint2 position = grid_position();
    const float texel = process.texel_size;
    const Sheet_form form =
        sheet_form(sheet, process.stock.relaxation, process.stock.tooth_size, Sheet_window{float2(process.center), float2(texture_extent(output)) * texel}.place(position, texel), texel);
    output.write(float4(form.height, form.slope, shape_coverage(-form.inside, texel)), position);
    write_bound(loss, float4(form.picture, form.bare, form.browning), position);
}

// --- [PRINTED_SURFACE]

[[kernel]] void printed_sheet(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::array<metal::texture2d<float, metal::access::sample>, 2> films [[texture(1)]],
    metal::texture2d<float, metal::access::read> inks [[texture(3)]],
    metal::texture2d<float, metal::access::sample> relief [[texture(4)]],
    constant Print_process& process [[buffer(0)]],
    constant Paper_sheet& sheet [[buffer(2)]]) {
    const uint2 position = grid_position();
    const Printed_surface surface = sample_printed_surface(position, texture_extent(output), films, inks, relief, process, sheet, Reflectance_to_rgb{});
    output.write(shade_printed_surface(surface, sheet.light), position);
}

[[kernel]] void printed_sheet_material(metal::texture2d<float, metal::access::write> reflectance [[texture(0)]],
    metal::texture2d<float, metal::access::write> height_slope_coverage [[texture(1)]],
    metal::texture2d<float, metal::access::write> ink_transmission_roughness [[texture(2)]],
    metal::array<metal::texture2d<float, metal::access::sample>, 2> films [[texture(3)]],
    metal::texture2d<float, metal::access::read> inks [[texture(5)]],
    metal::texture2d<float, metal::access::sample> relief [[texture(6)]],
    constant Print_process& process [[buffer(0)]],
    constant Paper_sheet& sheet [[buffer(2)]]) {
    const uint2 at = grid_position();
    const Printed_surface surface = sample_printed_surface(at, texture_extent(reflectance), films, inks, relief, process, sheet, Reflectance_to_rgb{});
    reflectance.write(float4(surface.color, surface.opacity), at);
    height_slope_coverage.write(float4(surface.height, surface.slope, surface.opacity), at);
    ink_transmission_roughness.write(float4(surface.ink_transmission, surface.roughness), at);
}

[[kernel]] void printed_sheet_illuminated(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::array<metal::texture2d<float, metal::access::sample>, 2> films [[texture(1)]],
    metal::texture2d<float, metal::access::read> inks [[texture(3)]],
    metal::texture2d<float, metal::access::sample> relief [[texture(4)]],
    metal::texture2d<float, metal::access::read> lamp [[texture(5)]],
    constant Print_process& process [[buffer(0)]],
    constant Paper_sheet& sheet [[buffer(2)]]) {
    const uint2 at = grid_position();
    const Printed_surface surface =
        sample_printed_surface(at, texture_extent(output), films, inks, relief, process, sheet, Illuminant_response{lamp, inks, metal::min(process.count, uint(print_limit_plates))});
    output.write(shade_printed_surface(surface, sheet.light), at);
}
