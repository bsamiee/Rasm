#include <metal_stdlib>

#include "graphics/shading/grid.h"
#include "graphics/imaging/print/spot_colors.h"
#include "graphics/shading/color.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto written(const metal::array<metal::texture2d<float, metal::access::write>, 2> output, const Plate_films films, const uint2 at) -> void {
    output[0].write(films.first, at);
    each(Steps<1U>(uint(!metal::is_null_texture(output[1]))), [&](const uint) { output[1].write(films.second, at); });
}

inline auto unfilmed(const Plate_films films, const uint count) -> Plate_films {
    return {metal::select(float4(0.0F), films.first, uint4(0U, 1U, 2U, 3U) < count), metal::select(float4(0.0F), films.second, uint4(4U, 5U, 6U, 7U) < count)};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SEPARATION]

[[kernel]] void ink_films(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Print_process& process [[buffer(0)]]) {
    const uint2 position = grid_position();
    const constant Print_plate& plate = process.plates[metal::min(position.y, uint(print_limit_plates) - 1U)];
    const Ink_layer ink = ink_layer(plate.ink, process.press.film * (1.0F + plate.load));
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
    const Band_spectrum paper = sampled_bands(process.stock.reflectance);
    const float3 white = paper.color();
    const auto seen = [&](const Plate_films tones) {
        const float allowed = settings.gain_compensation * process.press.spread;
        const auto grown = [&](const uint plate) { return spread_tone(process.plates[plate].screen, tones[plate], allowed); };
        const Plate_films films{float4(grown(0U), grown(1U), grown(2U), grown(3U)), float4(grown(4U), grown(5U), grown(6U), grown(7U))};
        return printed_reflectance(paper, count, [&](const uint plate) { return solved_ink(inks, plate); }, films, films).color() / white;
    };
    const auto full = [&](const uint plate) { return Plate_films{float4(plate == uint4(0U, 1U, 2U, 3U)), float4(plate == uint4(4U, 5U, 6U, 7U))}; };
    const float darkest = key < count ? rec709_luma(seen(full(key))) : fold(Steps<print_limit_plates>(count), 1.0F, [&](const uint plate, const float held) { return metal::min(held, rec709_luma(seen(full(plate)))); });

    const float3 coded = float3(uint3(position.x % separation_table_side, position.x / separation_table_side, position.y)) / float(separation_table_side - 1U);
    const float3 wanted = coded * coded;
    const float3 target = metal::mix(metal::mix(float3(darkest), float3(1.0F), wanted), wanted / white, settings.absolute);
    const float3 goal = rgb_to_oklab(target);
    const float neutral = metal::saturate((1.0F - metal::sqrt(metal::saturate(metal::max3(target.r, target.g, target.b)))) / (1.0F - metal::sqrt(darkest)));
    const Plate_films start = full(key).mapped([&](const float4 on) { return on * neutral * settings.black_replacement; });

    const auto improved = [&](const uint, const Plate_films held) {
        constexpr float step = 0x1p-6F;
        const float3 reached = rgb_to_oklab(seen(held));
        const auto change = [&](const uint plate) {
            const float side = held[plate] > 0.5F ? -step : step;
            const auto moved = [&] {
                const Plate_films only = full(plate);
                const Plate_films next{held.first + side * only.first, held.second + side * only.second};
                return (rgb_to_oklab(seen(next)) - reached) / side;
            };
            return plate < count ? moved() : float3(0.0F);
        };
        const metal::float4x3 first(change(0U), change(1U), change(2U), change(3U));
        const metal::float4x3 second(change(4U), change(5U), change(6U), change(7U));
        const float3 missing = goal - reached;
        const Plate_films drift{held.first - start.first, held.second - start.second};
        const auto solved = [&](const float4 open_first, const float4 open_second) {
            const auto weighted = [](const metal::float4x3 rates, const float4 open) { return metal::float4x3(rates[0] * open.x, rates[1] * open.y, rates[2] * open.z, rates[3] * open.w); };
            const metal::float3x3 normal =
                weighted(first, open_first) * metal::transpose(first) + weighted(second, open_second) * metal::transpose(second) + metal::float3x3(separation_stiffness);
            const float3 residual = missing + weighted(first, open_first) * drift.first + weighted(second, open_second) * drift.second;
            const metal::float3x3 cofactors(metal::cross(normal[1], normal[2]), metal::cross(normal[2], normal[0]), metal::cross(normal[0], normal[1]));
            const float3 force = metal::transpose(cofactors) * residual / metal::dot(normal[0], cofactors[0]);
            const float4 pull_first = force * first;
            const float4 pull_second = force * second;
            return metal::float2x4(metal::select(held.first, start.first + pull_first, open_first > 0.0F), metal::select(held.second, start.second + pull_second, open_second > 0.0F));
        };
        const auto inside = [](const float4 level, const float4 next) { return metal::select(float4(1.0F), float4(0.0F), (level <= 0.0F && next < 0.0F) || (level >= 1.0F && next > 1.0F)); };
        const metal::float2x4 free = solved(float4(1.0F), float4(1.0F));
        const metal::float2x4 bounded = solved(inside(held.first, free[0]), inside(held.second, free[1]));
        return Plate_films{metal::saturate(0.5F * (held.first + bounded[0])), metal::saturate(0.5F * (held.second + bounded[1]))};
    };
    const Plate_films tones = unfilmed(fold(Steps<separation_table_rounds>(), start, improved), count);
    const float black = key < count ? tones[key] : 0.0F;
    const float share = metal::saturate(safe_div(settings.ink_limit - black, tones.total() - black, 1.0F));
    const Plate_films kept = full(key);
    written(output, {tones.first * metal::mix(float4(share), float4(1.0F), kept.first), tones.second * metal::mix(float4(share), float4(1.0F), kept.second)}, position);
}

[[kernel]] void plate_separations(metal::array<metal::texture2d<float, metal::access::write>, 2> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(2)]],
    metal::array<metal::texture2d<float, metal::access::read>, 2> tables [[texture(3)]]) {
    const uint2 position = grid_position();
    const float4 color = unpremultiply_translucent(source.read(position));
    const float3 at = metal::sqrt(metal::saturate(color.rgb)) * float(separation_table_side - 1U);
    const auto looked = [&](const metal::texture2d<float, metal::access::read> table) {
        const uint3 low = uint3(metal::min(metal::floor(at), float(separation_table_side - 2U)));
        const auto corner = [&](const uint3 step) { return table.read(uint2(low.x + step.x + separation_table_side * (low.y + step.y), low.z + step.z)); };
        return metal::is_null_texture(table) ? float4(0.0F) : metal::saturate(color.a) * tetrahedral(at - float3(low), corner);
    };
    written(output, {looked(tables[0]), looked(tables[1])}, position);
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
        const metal::float2x2 turned = rotation(-placed.w) / (1.0F + plate.stretch);
        const uint own = branch(field, index + 16U);
        const auto edge_at = [&](const float2 place) {
            const float4 edges = plates[index / 4U].sample(smooth, window(turned * (place - placed.yz)));
            return edges[index % 4U];
        };
        const float cells = plate.screen.ruling / meters_per_inch * texel;
        const float resolved = screen_resolved(cells);
        const float mottled = varied(press.mottle, point, texel, branch(own, 1U));
        const float streaked = varied(press.streaks, point, texel, branch(own, 2U));
        const float lost = press.wear * metal::max(0.0F, 1.0F + mottled) - press.spread;
        const auto inked = [&](const float edge) {
            const float mean = metal::saturate(0.5F - edge - lost / texel * cells * dot_perimeter(metal::saturate(0.5F - edge)));
            const float inside = edge * texel + lost + press.raggedness * height * seen;
            return float2(metal::mix(mean, field_coverage(inside, band), resolved), -inside);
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
        const float film = metal::max(0.0F, 1.0F + squeezed + press.mottle.amount * mottled + press.streaks.amount * streaked);
        const float reached = 1.0F - share_below(press.starvation, height, texel / stock.tooth_size);
        const float ghost = press.ghost > 0.0F ? press.ghost * inked(edge_at(point + float2(press.ghost_offset))).x : 0.0F;
        return mark.x * film_share(placed.x, film) * reached + ghost;
    };
    const auto impressed = [&](const uint index) { return index < process.count ? struck(index) : 0.0F; };
    written(output, {float4(impressed(0U), impressed(1U), impressed(2U), impressed(3U)),
                        metal::is_null_texture(output[1]) ? float4(0.0F) : float4(impressed(4U), impressed(5U), impressed(6U), impressed(7U))},
        position);
}
