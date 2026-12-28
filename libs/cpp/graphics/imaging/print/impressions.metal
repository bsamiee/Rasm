#include <metal_stdlib>

#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "impressions.h"
#include "paper.h"
#include "plates.h"
#include "processes.h"
#include "variation.h"

namespace {

constexpr constant metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
constexpr constant metal::sampler bounded_picture(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_impressions(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> edges [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> separations [[texture(2)]],
    metal::texture2d<float, metal::access::sample> tooth [[texture(3)]],
    const device Print_process& process [[buffer(0)]]) {
    const uint3 position = grid_index();
    const uint group = position.z;
    const uint groups = print_groups(process);
    const float texel = process.texel_size;
    const float2 center(process.center);
    const float2 point = Sheet_window{center, float2(texture_extent(output)) * texel}.place(position.xy, texel);
    const Sheet_window exposed{center, float2(texture_extent(edges)) * texel};
    const Paper_stock stock = process.stock;
    const float seen = frequency_clamp(texel / stock.tooth_size);
    const auto carried = [&] { return tooth.sample(smooth, Sheet_window{center, float2(texture_extent(tooth)) * texel}(point)).r / metal::max(stock.tooth, FLT_MIN); };
    const float height = metal::is_null_texture(tooth) ? tooth_of(stock, point, texel, seeded(process.paper)).value : seen > 0.0F ? carried() : 0.0F;

    const auto struck = [&](const uint index) {
        const device Print_plate& plate = print_plates(process)[index];
        const device Print_press& press = plate.press;
        const Print_screen screen = plate.screen;
        const uint own = branch(seeded(process.press), index);
        const float3 placed = plate_register(plate, branch(seeded(process.registration), index));
        const float band = texel * metal::length(float2(1.0F, 2.0F * press.raggedness / stock.tooth_size));
        const auto edge_at = [&](const float2 at) { return edges.sample(smooth, exposed(registered(at, placed, plate.stretch)), group)[index % 4U]; };
        const auto smeared = [&] {
            constexpr uint taps = 4U;
            return fold(Steps<taps>(), INFINITY, [&](const uint tap, const float held) { return metal::min(held, edge_at(point - float2(press.slur) * float(tap) / float(taps - 1U))); });
        };
        const float mottled = varied(press.mottle, point, texel, branch(own, 1U));
        const float streaked = varied(press.streaks, point, texel, branch(own, 2U));
        const float lost = press.wear * metal::max(0.0F, 1.0F + mottled) - press.spread;
        const auto inked = [&](const float edge) {
            const float inside = edge * texel + lost + press.raggedness * height * seen;
            return float2(screened_coverage(screen, edge, inside, -lost, texel, band), -inside);
        };
        const auto standing = [&](const float edge) {
            const Film_variation chatter = press.chatter;
            const float ridge = gradient_noise(rotation(-chatter.angle) * point / float2(chatter.length, chatter.width), branch(own, 3U)) / noise_deviation;
            const float gap = (normal_quantile(1.0F - chatter.amount) - ridge) * chatter.width / texel;
            return metal::min(edge, metal::max(gap, chatter.width / texel - edge));
        };
        const float edge = metal::any(float2(press.slur) != 0.0F) ? smeared() : edge_at(point);
        const float2 mark = inked(press.chatter.amount > 0.0F ? standing(edge) : edge);
        const float inset = safe_div(mark.y, press.rim);
        const float squeezed = inset > 0.0F ? press.rim_gain * inset * metal::exp(1.0F - inset) : 0.0F;
        const auto tone = [&] { return separations.sample(bounded_picture, picture_place(process, registered(point, placed, plate.stretch)), group)[index % 4U]; };
        const float deepened = press.depth > 0.0F ? tone_film(tone(), press.depth) : 1.0F;
        const float film = deepened * metal::max(0.0F, 1.0F + squeezed + press.mottle.amount * mottled + press.streaks.amount * streaked);
        const float2 pool = washed(press.wash, point, texel, branch(own, 4U));
        const float dried = press.dryness > 0.0F ? share_below(press.dryness, M_SQRT1_2_F * (streaked + height), texel / press.streaks.width) : 0.0F;
        const float reached = mark.x * (1.0F - share_below(press.starvation, height, texel / stock.tooth_size)) * (1.0F - dried);
        const Boolean_model drops{.size = press.splatter.size, .least = 0.5F, .falloff = 2.0F, .levels = press.splatter.halvings + 1U, .spacing = press.splatter.spacing};
        const float thrown = press.splatter.spacing > 0.0F ? specks(drops, point, texel, branch(own, 5U)) : 0.0F;
        const auto again = [&](const float2 offset) { return inked(edge_at(point + offset)).x; };
        const float ghost = press.ghost > 0.0F ? again(float2(press.ghost_offset)) : 0.0F;
        const uint later = metal::subsat(process.count, index + 1U);
        const auto tracked = [&] {
            return shape_coverage(metal::abs(point.x - press.feed.place) - 0.5F * press.feed.width, metal::max(texel, 0.1F * press.feed.width)) * again(float2(0.0F, press.feed.circumference));
        };
        const float track = press.feed.lift > 0.0F && later > 0U ? tracked() : 0.0F;
        const float lifted = 1.0F - metal::powr(1.0F - press.feed.lift, float(later));
        return float2(metal::max(metal::max3(reached * pool.x, ghost, thrown), track), metal::max(reached * pool.y * film + press.ghost * ghost + lifted * track, thrown));
    };
    const auto laid = [&](const uint lane) { return 4U * group + lane < metal::min(process.count, uint(plate_limit_count)) ? struck(4U * group + lane) : float2(0.0F); };
    const metal::float2x4 films = metal::transpose(metal::float4x2(laid(0U), laid(1U), laid(2U), laid(3U)));
    output.write(films[0], position.xy, group);
    output.write(films[1], position.xy, group + groups);
}

[[kernel]] void imaging_film_refusal(metal::texture2d_array<float, metal::access::read_write> impressions [[texture(0)]], const device Print_process& process [[buffer(0)]]) {
    struct Laid {
        Wet_ink wet;
        float4 film;
    };

    const uint2 position = grid_position();
    const uint groups = print_groups(process);
    fold(Steps<(plate_limit_count + 3U) / 4U>(groups), Wet_ink{}, [&](const uint group, const Wet_ink beneath) {
        const float4 share = impressions.read(position, group);
        const float4 film = impressions.read(position, group + groups);
        const Laid laid = fold(Steps<4U>(metal::subsat(process.count, 4U * group)), Laid{beneath, film}, [&](const uint lane, const Laid held) {
            const device Print_plate& plate = print_plates(process)[4U * group + lane];
            const float4 taken = metal::select(float4(1.0F), float4(held.wet.taken(plate)), uint4(0U, 1U, 2U, 3U) == lane);
            return Laid{held.wet.under(plate, metal::min(share[lane], film[lane])), held.film * taken};
        });
        impressions.write(laid.film, position, group + groups);
        return laid.wet;
    });
}

[[kernel]] void imaging_print_relief(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> impressions [[texture(1)]],
    const device Print_process& process [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint groups = print_groups(process);
    const float texel = process.texel_size;
    const float2 center(process.center);
    const float2 point = Sheet_window{center, float2(texture_extent(output)) * texel}.place(position, texel);
    const float2 uv = Sheet_window{center, float2(texture_extent(impressions)) * texel}(point);
    const float height = fold(Steps<(plate_limit_count + 3U) / 4U>(groups), 0.0F, [&](const uint group, const float held) {
        const Plate_films films = plate_films(impressions, smooth, uv, group, groups);
        return fold(Steps<4U>(metal::subsat(process.count, 4U * group)), held, [&](const uint lane, const float raised) {
            const device Print_press& press = print_plates(process)[4U * group + lane].press;
            return raised + films.film[lane] * press.film - films.share[lane] * press.bite;
        });
    });
    output.write(float4(height), position);
}
