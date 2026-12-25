#include <metal_stdlib>

#include "graphics/shading/grid.h"
#include "graphics/imaging/print/paper.h"
#include "graphics/shading/color.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void sheet_relief(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> loss [[texture(1)]],
    constant Print_process& process [[buffer(0)]],
    constant Paper_sheet& sheet [[buffer(2)]]) {
    const uint2 position = grid_position();
    const float texel = process.texel_size;
    const Sheet_form form = sheet_form(sheet, process.stock.relaxation, process.stock.tooth_size, pixel_offset(position, float2(texture_extent(output))) * texel, texel);
    output.write(float4(form.height, form.slope, field_coverage(-form.inside, texel)), position);
    each(0U, uint(!metal::is_null_texture(loss)), 1U, [&](const uint) { loss.write(float4(form.picture, form.bare, form.browning), position); });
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
    const float2 extent = float2(texture_extent(output)) * texel;
    const float2 point = shading::sample_position(position) * texel - 0.5F * extent;
    const uint field = pcg(uint3(sheet.seed, 2U, 0U)).x;
    const Sheet_form form = sheet_form(sheet, stock.relaxation, stock.tooth_size, point, texel);

    const auto filmed_at = [&](const float2 place) {
        const float2 uv = place / extent + 0.5F;
        return Plate_films{films[0].sample(smooth, uv), metal::is_null_texture(films[1]) ? float4(0.0F) : films[1].sample(smooth, uv)};
    };
    const auto kept = [&](const Plate_films laid) { return laid.mapped([&](const float4 film) { return film * (1.0F - form.bare); }); };
    const Plate_films near = kept(filmed_at(form.picture));
    const auto scattered = [&] {
        constexpr uint taps = 12U;
        const Plate_films sum = fold(0U, taps, 1U, near, [&](const uint tap, const Plate_films held) {
            const float radius = -stock.scattering * metal::log(1.0F - (float(tap) + 0.5F) / float(taps));
            const Plate_films there = filmed_at(form.picture + radius * bearing(math_golden_angle * float(tap)));
            return Plate_films{held.first + there.first, held.second + there.second};
        });
        return Plate_films{sum.first / float(taps + 1U), sum.second / float(taps + 1U)};
    };
    const Plate_films wide = stock.scattering > 0.5F * texel ? kept(scattered()) : near;

    const auto sunk = [&](const float2 step) {
        const float2 place = form.picture + step * texel;
        const float2 uv = place / extent + 0.5F;
        const float carried = metal::is_null_texture(relief) ? 0.0F : relief.sample(smooth, uv).r;
        const auto pressed = [&] {
            const Plate_films laid = filmed_at(place);
            return fold(0U, metal::min(process.count, uint(print_limit_plates)), 1U, 0.0F, [&](const uint plate, const float held) { return held + metal::min(laid[plate], 1.0F) * (process.plates[plate].ink.film - process.press.bite); });
        };
        return carried + pressed();
    };
    const float2 fine = float2(sunk(float2(1.0F, 0.0F)) - sunk(float2(-1.0F, 0.0F)), sunk(float2(0.0F, 1.0F)) - sunk(float2(0.0F, -1.0F))) / (2.0F * texel);
    const float2 slope = form.slope + fine + (metal::is_null_texture(relief) ? stock.tooth * tooth_of(stock, form.picture, texel, process.seed).slope : float2(0.0F));

    const Film_variation clouds{stock.formation, stock.formation_size, stock.formation_size, 0.0F};
    const float formed = 1.0F + stock.formation * varied(clouds, point, texel, branch(field, 1U));
    const auto fibrous = [&] {
        return strewn(point, stock.fleck_spacing, branch(field, 2U), [&](const float2 offset, const float2 drawn, const float cell) { return drawn.x * hair(offset, drawn, cell, stock.fleck_length, stock.tooth_size * 0.25F, texel); });
    };
    const float flecked = stock.fleck_spacing > 0.0F ? fibrous() : 0.0F;
    const float3 aged = metal::pow(float3(sheet.age.color), form.browning);
    const Plate_films back = filmed_at(float2(-form.picture.x, form.picture.y));
    const float behind = 1.0F - stock.show_through * metal::saturate(back.total());
    const Band_spectrum paper = Band_spectrum::reflecting(float3(stock.color) * aged * (formed * behind * (1.0F - stock.fleck_depth * flecked)));

    const auto layer = [&](const uint plate) {
        const auto band = [&](const uint column) { return inks.read(uint2(column, plate)); };
        return Ink_layer{{band(0U), band(1U)}, {band(2U), band(3U)}};
    };
    const float3 color = printed_reflectance(paper, process.count, layer, near, wide).color() * (1.0F - form.charred);

    const float3 toward = metal::normalize(float3(sheet.light.toward));
    const float3 normal = metal::normalize(float3(-slope, 1.0F));
    const float direct = (1.0F - sheet.light.ambient) / toward.z;
    const float shade = sheet.light.ambient * (0.5F + 0.5F * normal.z) + direct * metal::max(metal::dot(normal, toward), 0.0F);
    const float gloss = fold(0U, metal::min(process.count, uint(print_limit_plates)), 1U, stock.roughness, [&](const uint plate, const float held) { return metal::mix(held, process.plates[plate].ink.roughness, metal::saturate(near[plate])); });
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
