#include <metal_stdlib>

#include "graphics/shading/color/perceptual.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "inks.h"
#include "screens.h"
#include "spot_colors.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto write_plate_textures(const metal::array<metal::texture2d<float, metal::access::write>, 2> output, const Plate_films films, const uint2 at) -> void {
    output[0].write(films.first, at);
    write_bound(output[1], films.second, at);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SEPARATION]

[[kernel]] void ink_films(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Print_process& process [[buffer(0)]]) {
    const uint2 position = grid_position();
    const constant Print_plate& plate = process.plates[metal::min(position.y, uint(print_limit_plates) - 1U)];
    const Ink_layer ink = filmed(ink_layer(plate.ink, process.press.film), 1.0F + plate.load);
    const float4 placed(solid_darkness(ink), plate_register(plate, process.press, branch(pcg(uint3(process.seed, 0U, 0U)).x, position.y + 16U)));
    const metal::array<float4, ink_table_width> columns{{ink.passed.shorter, ink.passed.longer, ink.reflected.shorter, ink.reflected.longer, placed}};
    output.write(columns[metal::min(position.x, uint(ink_table_bands))], position);
}

[[kernel]] void separation_table(metal::array<metal::texture2d<float, metal::access::write>, 2> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> inks [[texture(2)]],
    constant Print_process& process [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Print_separation settings = process.separation;
    const uint count = metal::min(process.count, uint(print_limit_plates));
    const uint key = settings.key;
    const Band_spectrum paper = sheet_bands(process.stock);
    const float3 white = paper.color();
    const auto plates = fold(Steps<print_limit_plates>(count), metal::array<Ink_layer, print_limit_plates>{}, [&](const uint plate, metal::array<Ink_layer, print_limit_plates> held) {
        held[plate] = solved_ink(inks, plate);
        return held;
    });
    const Plate_films contrasts = films_of([&](const uint plate) { return dot_contrast(process.plates[plate].screen, process.stock); });
    const Plate_films loads = films_of([&](const uint plate) { return 1.0F + process.plates[plate].load; });
    const auto solid_plate = [&](const uint plate) { return Plate_films{float4(plate == uint4(0U, 1U, 2U, 3U)), float4(plate == uint4(4U, 5U, 6U, 7U))}; };
    const auto apply_plate_curves = [&](const Plate_films tones) {
        return fold(Steps<print_limit_plates>(count), Plate_films{}, [&](const uint index, const Plate_films held) {
            const constant Print_plate& plate = process.plates[index];
            const bool follower = plate.follows > 0U && plate.follows <= index;
            const float level = curved(plate.curve, follower ? held[index - plate.follows] : tones[index]);
            const Plate_films only = solid_plate(index);
            return Plate_films{held.first + level * only.first, held.second + level * only.second};
        });
    };
    const auto limit_ink = [&](const Plate_films films) {
        const float budget = metal::max(settings.ink_limit, 0.0F);
        const float black = key < count ? films[key] : 0.0F;
        const float load = key < count ? loads[key] : 0.0F;
        const float keep = metal::min(safe_div(budget, load), black);
        const float share = metal::saturate(safe_div(budget - load * keep, dot(films, loads) - load * black, 1.0F));
        return films_of([&](const uint plate) { return plate == key ? keep : films[plate] * share; });
    };
    const auto predict_reflectance = [&](const Plate_films tones) {
        const float allowed = settings.gain_compensation * process.press.spread;
        const Plate_films limited = limit_ink(apply_plate_curves(tones));
        const Plate_films films = films_of([&](const uint plate) { return spread_tone(process.plates[plate].screen, limited[plate], allowed); });
        return safe_div(printed_reflectance(paper, count, [&](const uint plate) { return plates[plate]; }, [&](const uint plate) { return contrasts[plate]; }, films, films).color(), white);
    };
    const float darkest =
        key < count ? rec709_luma(predict_reflectance(solid_plate(key)))
                    : fold(Steps<print_limit_plates>(count), 1.0F, [&](const uint plate, const float held) { return metal::min(held, rec709_luma(predict_reflectance(solid_plate(plate)))); });

    const float3 coded = float3(uint3(position.x % separation_table_side, position.x / separation_table_side, position.y)) / float(separation_table_side - 1U);
    const float3 wanted = coded * coded;
    const float3 target = metal::mix(metal::mix(float3(darkest), float3(1.0F), wanted), safe_div(wanted, white), settings.absolute);
    const float3 goal = rgb_to_oklab(target);
    const float neutral = metal::saturate(safe_div(1.0F - metal::sqrt(metal::saturate(metal::max3(target.r, target.g, target.b))), 1.0F - metal::sqrt(metal::saturate(darkest))));
    const Plate_films start = films_of([&](const uint plate) {
        const Plate_curve curve = process.plates[plate].curve;
        const float tone = plate == key ? neutral * settings.black_replacement : 0.0F;
        return curve.full > curve.onset ? metal::mix(curve.onset, curve.full, tone) : tone;
    });

    const auto fit_separations = [&](const uint, const Plate_films held) {
        constexpr float step = 0x1p-6F;
        const float3 current_color = rgb_to_oklab(predict_reflectance(held));
        const auto change = [&](const uint plate) {
            const auto finite_difference = [&] {
                const Plate_curve curve = process.plates[plate].curve;
                const float2 span = curve.full > curve.onset ? float2(curve.onset, curve.full) : float2(0.0F, 1.0F);
                const float distance = step * (span.y - span.x);
                const float side = held[plate] > 0.5F * (span.x + span.y) ? metal::min(-distance, span.y - distance - held[plate]) : metal::max(distance, span.x + distance - held[plate]);
                const Plate_films only = solid_plate(plate);
                const Plate_films next{held.first + side * only.first, held.second + side * only.second};
                return (rgb_to_oklab(predict_reflectance(next)) - current_color) / side;
            };
            const uint follows = process.plates[plate].follows;
            return plate < count && (follows == 0U || follows > plate) ? finite_difference() : float3(0.0F);
        };
        const metal::float4x3 first(change(0U), change(1U), change(2U), change(3U));
        const metal::float4x3 second(change(4U), change(5U), change(6U), change(7U));
        const float3 color_residual = goal - current_color;
        const Plate_films coverage_delta{held.first - start.first, held.second - start.second};
        const auto solved = [&](const float4 open_first, const float4 open_second) {
            const auto weighted = [](const metal::float4x3 rates, const float4 open) { return metal::float4x3(rates[0] * open.x, rates[1] * open.y, rates[2] * open.z, rates[3] * open.w); };
            const metal::float3x3 normal = weighted(first, open_first) * metal::transpose(first) + weighted(second, open_second) * metal::transpose(second) + metal::float3x3(separation_stiffness);
            const float3 residual = color_residual + weighted(first, open_first) * coverage_delta.first + weighted(second, open_second) * coverage_delta.second;
            const metal::float3x3 cofactors(metal::cross(normal[1], normal[2]), metal::cross(normal[2], normal[0]), metal::cross(normal[0], normal[1]));
            const float3 correction = metal::transpose(cofactors) * residual / metal::dot(normal[0], cofactors[0]);
            const float4 first_step = correction * first;
            const float4 second_step = correction * second;
            return metal::float2x4(metal::select(held.first, start.first + first_step, open_first > 0.0F), metal::select(held.second, start.second + second_step, open_second > 0.0F));
        };
        const auto inside = [](const float4 level, const float4 next) { return metal::select(float4(1.0F), float4(0.0F), (level <= 0.0F && next < 0.0F) || (level >= 1.0F && next > 1.0F)); };
        const metal::float2x4 free = solved(float4(1.0F), float4(1.0F));
        const metal::float2x4 bounded = solved(inside(held.first, free[0]), inside(held.second, free[1]));
        return Plate_films{metal::saturate(0.5F * (held.first + bounded[0])), metal::saturate(0.5F * (held.second + bounded[1]))};
    };
    write_plate_textures(output, limit_ink(apply_plate_curves(fold(Steps<separation_table_rounds>(), start, fit_separations))), position);
}

[[kernel]] void plate_separations(metal::array<metal::texture2d<float, metal::access::write>, 2> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(2)]],
    metal::array<metal::texture2d<float, metal::access::read>, 2> tables [[texture(3)]]) {
    const uint2 position = grid_position();
    const float4 color = unpremultiply_translucent(source.read(position));
    const float alpha = metal::saturate(color.a);
    write_plate_textures(output, separated(color.rgb, tables[0], tables[1]).mapped([&](const float4 films) { return films * alpha; }), position);
}

// --- [IMPRESSION]

[[kernel]] void ink_impressions(metal::array<metal::texture2d<float, metal::access::write>, 2> output [[texture(0)]],
    metal::array<metal::texture2d<float, metal::access::sample>, 2> plates [[texture(2)]],
    metal::texture2d<float, metal::access::sample> relief [[texture(4)]],
    metal::texture2d<float, metal::access::read> inks [[texture(5)]],
    constant Print_process& process [[buffer(0)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const float texel = process.texel_size;
    const Sheet_window window{float2(process.center), float2(texture_extent(output[0])) * texel};
    const float2 point = window.place(position, texel);
    const Print_press press = process.press;
    const Paper_stock stock = process.stock;
    const uint field = pcg(uint3(process.seed, 0U, 0U)).x;
    const float seen = noise_visibility(texel / stock.tooth_size);
    const float band = texel * metal::length(float2(1.0F, 2.0F * press.raggedness / stock.tooth_size));
    const auto carried = [&] { return relief.sample(smooth, window(point)).r / metal::max(stock.tooth, FLT_MIN); };
    const float height = metal::is_null_texture(relief) ? tooth_of(stock, point, texel, process.seed).value : seen > 0.0F ? carried() : 0.0F;

    const auto struck = [&](const uint index) {
        const float4 placed = inks.read(uint2(ink_table_bands, index));
        const constant Print_plate& plate = process.plates[index];
        const uint own = branch(field, index + 16U);
        const auto edge_at = [&](const float2 place) {
            const float4 edges = plates[index / 4U].sample(smooth, window(registered(place, placed, plate.stretch)));
            return edges[index % 4U];
        };
        const float mottled = varied(press.mottle, point, texel, branch(own, 1U));
        const float streaked = varied(press.streaks, point, texel, branch(own, 2U));
        const float lost = press.wear * metal::max(0.0F, 1.0F + mottled) - press.spread;
        const auto inked = [&](const float edge) {
            const float inside = edge * texel + lost + press.raggedness * height * seen;
            return float2(screened_coverage(plate.screen, edge, inside, -lost, texel, band), -inside);
        };
        const auto standing = [&](const float edge) {
            const float2 along = rotation(-press.chatter.angle) * point / float2(press.chatter.length, press.chatter.width);
            const float ridge = gradient_noise(along, branch(own, 3U)) / noise_deviation;
            const float gap = (normal_quantile(1.0F - press.chatter.amount) - ridge) * press.chatter.width / texel;
            return metal::min(edge, metal::max(gap, press.chatter.width / texel - edge));
        };
        const float edge = edge_at(point);
        const float2 mark = inked(press.chatter.amount > 0.0F ? standing(edge) : edge);
        const float depth = safe_div(mark.y, press.rim);
        const float squeezed = press.rim > 0.0F && depth > 0.0F ? press.rim_gain * depth * metal::exp(1.0F - depth) : 0.0F;
        const float film = metal::max(0.0F, 1.0F + squeezed + press.mottle.amount * mottled + press.streaks.amount * streaked) * washed(press.wash, point, texel, branch(own, 4U));
        const float dried = press.dryness > 0.0F ? share_below(press.dryness, M_SQRT1_2_F * (streaked + height), texel / press.streaks.width) : 0.0F;
        const float current_color = (1.0F - share_below(press.starvation, height, texel / stock.tooth_size)) * (1.0F - dried);
        const Strewing drops{.size = press.splatter.size, .least = 0.5F, .falloff = 2.0F, .levels = press.splatter.halvings + 1U, .spacing = press.splatter.spacing};
        const float thrown = press.splatter.spacing > 0.0F ? specks(drops, point, texel, branch(own, 5U)) : 0.0F;
        const float ghost = press.ghost > 0.0F ? press.ghost * inked(edge_at(point + float2(press.ghost_offset))).x : 0.0F;
        return metal::max(mark.x * film_share(placed.x, film) * current_color + ghost, thrown);
    };
    const auto impressed = [&](const uint index) { return index < process.count ? struck(index) : 0.0F; };
    write_plate_textures(output, films_of(impressed), position);
}
