#include <metal_stdlib>

#include "graphics/imaging/print/paper.h"
#include "graphics/shading/color.h"
#include "graphics/shading/grid.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void sheet_relief(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> loss [[texture(1)]],
    constant Print_process& process [[buffer(0)]],
    constant Paper_sheet& sheet [[buffer(2)]]) {
    const uint2 position = grid_position();
    const float texel = process.texel_size;
    const Sheet_form form =
        sheet_form(sheet, process.stock.relaxation, process.stock.tooth_size, Sheet_window{float2(process.center), float2(texture_extent(output)) * texel}.place(position, texel), texel);
    output.write(float4(form.height, form.slope, field_coverage(-form.inside, texel)), position);
    each(Steps<1U>(uint(!metal::is_null_texture(loss))), [&](const uint) { loss.write(float4(form.picture, form.bare, form.browning), position); });
}

[[kernel]] void printed_sheet(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::array<metal::texture2d<float, metal::access::sample>, 2> films [[texture(1)]],
    metal::texture2d<float, metal::access::read> inks [[texture(3)]],
    metal::texture2d<float, metal::access::sample> relief [[texture(4)]],
    constant Print_process& process [[buffer(0)]],
    constant Paper_sheet& sheet [[buffer(2)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const Paper_stock stock = process.stock;
    const float texel = process.texel_size;
    const Sheet_window window{float2(process.center), float2(texture_extent(output)) * texel};
    const float2 point = window.place(position, texel);
    const uint field = pcg(uint3(sheet.seed, 2U, 0U)).x;
    const Sheet_form form = sheet_form(sheet, stock.relaxation, stock.tooth_size, point, texel);

    const auto filmed_at = [&](const float2 place) {
        const float2 uv = window(place);
        return Plate_films{films[0].sample(smooth, uv), metal::is_null_texture(films[1]) ? float4(0.0F) : films[1].sample(smooth, uv)};
    };
    const auto kept = [&](const Plate_films laid) { return laid.mapped([&](const float4 film) { return film * (1.0F - form.bare); }); };
    const Plate_films laid = filmed_at(form.picture);
    const Plate_films near = kept(laid);
    const auto scattered = [&] {
        constexpr uint taps = 12U;
        const Plate_films sum = fold(Steps<taps>(), laid, [&](const uint tap, const Plate_films held) {
            const float radius = -stock.scattering * metal::log(1.0F - (float(tap) + 0.5F) / float(taps));
            const Plate_films there = filmed_at(form.picture + radius * bearing(math_golden_angle * float(tap)));
            return Plate_films{held.first + there.first, held.second + there.second};
        });
        return Plate_films{sum.first / float(taps + 1U), sum.second / float(taps + 1U)};
    };
    const Plate_films wide = stock.scattering > 0.5F * texel ? kept(scattered()) : near;

    const auto sunk = [&](const float2 step) {
        const float2 place = form.picture + step * texel;
        const float2 uv = window(place);
        const float carried = metal::is_null_texture(relief) ? 0.0F : relief.sample(smooth, uv).r;
        const auto pressed = [&] {
            const Plate_films there = filmed_at(place);
            return fold(Steps<print_limit_plates>(process.count), 0.0F, [&](const uint plate, const float held) {
                return held + metal::min(there[plate], 1.0F) * (process.press.film * (1.0F + process.plates[plate].load) - process.press.bite);
            });
        };
        return carried + pressed();
    };
    const float2 fine = float2(sunk(float2(1.0F, 0.0F)) - sunk(float2(-1.0F, 0.0F)), sunk(float2(0.0F, 1.0F)) - sunk(float2(0.0F, -1.0F))) / (2.0F * texel);
    const float2 slope = form.slope + fine + (metal::is_null_texture(relief) ? stock.tooth * tooth_of(stock, form.picture, texel, process.seed).slope : float2(0.0F));

    const Film_variation clouds{stock.formation, stock.formation_size, stock.formation_size, 0.0F};
    const float formed = 1.0F + stock.formation * varied(clouds, point, texel, branch(field, 1U));
    const Strewing flecks{.size = stock.fleck_length, .least = 0.4F, .spacing = stock.fleck_spacing};
    const float flecked = stock.fleck_spacing > 0.0F ? hairs(flecks, point, texel, branch(field, 2U), 0.25F * stock.tooth_size) : 0.0F;
    const float3 aged = metal::pow(float3(sheet.age.color), form.browning);
    const auto shown = [&] { return 1.0F - stock.show_through * metal::saturate(filmed_at(float2(-form.picture.x, form.picture.y)).total()); };
    const float behind = stock.show_through > 0.0F ? shown() : 1.0F;
    const Band_spectrum paper = product(sheet_bands(process.stock), Band_spectrum::reflecting(aged * (formed * behind * (1.0F - stock.fleck_depth * flecked))));

    const float3 color = printed_reflectance(
                             paper,
                             process.count,
                             [&](const uint plate) { return solved_ink(inks, plate); },
                             [&](const uint plate) { return unresolved_contrast(process.plates[plate].screen, stock, texel); },
                             near,
                             wide)
                             .color()
                         * (1.0F - form.charred);

    const float3 toward = metal::normalize(float3(sheet.light.toward));
    const float3 normal = metal::normalize(float3(-slope, 1.0F));
    const float direct = (1.0F - sheet.light.ambient) / toward.z;
    const float shade = sheet.light.ambient * (0.5F + 0.5F * normal.z) + direct * metal::max(metal::dot(normal, toward), 0.0F);
    const float gloss = fold(Steps<print_limit_plates>(process.count), stock.roughness, [&](const uint plate, const float held) {
        return metal::mix(held, metal::saturate(process.press.roughness + process.plates[plate].dulling), metal::saturate(near[plate]));
    });
    const float3 eye(0.0F, 0.0F, 1.0F);
    const float3 half_vector = metal::normalize(toward + eye);
    const auto lobe = [&](const float3 facet) {
        const float cosine = metal::saturate(metal::dot(facet, half_vector));
        return shading::Microfacets::rough(gloss).distribution(float3(metal::sqrt(1.0F - cosine * cosine), 0.0F, cosine));
    };
    const float sheen = 0.25F * M_PI_F * direct * dielectric_fresnel(metal::dot(eye, half_vector), binder_index) * lobe(normal);
    const float opacity = field_coverage(-form.inside, texel);
    output.write(premultiply(float4(color * shade + sheen, opacity)), position);
}
