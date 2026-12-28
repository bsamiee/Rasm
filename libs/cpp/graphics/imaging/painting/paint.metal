#include <metal_stdlib>

#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "paint.h"
#include "region_mask.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float micrometers = 1.0e+6F;
constexpr constant float water_weight = 9810.0F;
constexpr constant float water_viscosity = 1.0e-3F;
constexpr constant float air_drag = 6.0e-3F;
constexpr constant float driest = 1.0F;
constexpr constant float most_exchange = 0.2F;
constexpr constant uint widest_stride = 2U;

constexpr metal::sampler halved_texels(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);

// --- [TYPES] ---------------------------------------------------------------------------

struct Paint_exchange {
    Paint_film floating;
    float water;
    float running;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto in_series(const float first, const float middle, const float last) -> float {
    return metal::min(first, metal::min(middle, last)) > 0.0F ? 2.0F / (0.5F / first + 1.0F / middle + 0.5F / last) : 0.0F;
}

inline auto paint_mingling(const float spreading, const float reach) -> float {
    const float share = 0.5F * spreading / reach;
    return metal::saturate(share * share);
}

inline auto quarter_place(const uint2 at, const uint index) -> uint2 { return 2U * at + uint2(index % 2U, index / 2U); }

inline auto quartered(const metal::texture2d_array<float, metal::access::read> finer, const uint2 at, const uint plane) -> float4 {
    const uint2 extent = texture_extent(finer);
    return 0.25F * fold(Steps<4U>(), float4(0.0F), [&](const uint index, const float4 total) {
        const uint2 place = quarter_place(at, index);
        return metal::all(place < extent) ? total + finer.read(place, plane) : total;
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PAINT]

[[kernel]] void imaging_paint_optics(metal::texture2d<float, metal::access::write> output [[texture(0)]], const constant imaging_paint_palette& palette [[buffer(0)]]) {
    const uint2 at = grid_position();
    const auto optics = [&](const uint index) {
        const imaging_paint_pigment paint = palette.pigments[index];
        const float grind = paint.body.grain > 0.0F ? metal::clamp(metal::log2(paint.grain / paint.body.grain), -8.0F, 8.0F) : 0.0F;
        const metal_colorant colorant{paint.body, 1.0F, grind};
        return Pigment::from(colorant, palette.binder, paint.share) * (1.0F / micrometers);
    };
    const auto behavior = [&](const uint index) {
        const imaging_paint_pigment paint = palette.pigments[index];
        const float radius = 0.5F * paint.grain;
        const float sinking = (paint.density - 1000.0F) * (water_weight / 1000.0F) * radius * radius * (2.0F / (9.0F * water_viscosity * micrometers));
        const auto unit = [&] {
            const Pigment body = optics(index);
            return float(2U * imaging_paint_table_columns) / metal::max((body.absorption + body.scattering).total(), FLT_MIN);
        };
        const metal::array<float, imaging_paint_table_columns> columns{{sinking, 1.0F - paint.staining, 1.0F / paint.share, unit()}};
        return columns[at.x];
    };
    const auto lanes = [&] {
        const uint first = 4U * (at.y - imaging_paint_limit_pigments);
        return lanes_of<4, float>([&](const int lane) { return first + uint(lane) < palette.count ? behavior(first + uint(lane)) : 0.0F; });
    };
    const auto bands = [&] {
        const Pigment body = optics(at.y);
        const metal::array<float4, imaging_paint_table_columns> columns{{body.absorption.shorter, body.absorption.longer, body.scattering.shorter, body.scattering.longer}};
        return columns[at.x];
    };
    output.write(at.y >= imaging_paint_limit_pigments ? lanes() : at.y < palette.count ? bands() : float4(0.0F), at);
}

[[kernel]] void imaging_paint_mixtures(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> table [[texture(1)]],
    const constant imaging_paint_palette& palette [[buffer(0)]],
    const constant imaging_paint_sheet& sheet [[buffer(1)]]) {
    constexpr float nudge = 0x1p-6F;
    constexpr float stiffness = 1.0e-4F;
    constexpr float stride = 0.7F;
    const uint2 at = grid_position();
    const uint planes = output.get_array_size();
    const uint count = metal::min(palette.count, 4U * planes);
    const Paints paints{table, planes};
    const Paint_film unit = paints.unit();
    const float body = palette.body;
    const float binder = palette.binder;
    const Band_spectrum ground = Band_spectrum::reflecting(float3(sheet.color)).mapped([&](const float4 seen) { return saunderson_internal(seen, binder); });
    const auto poured = [&](const Paint_film parts) { return body > 0.0F ? parts * safe_div(body, parts.total()) : parts * unit; };
    const auto seen = [&](const Paint_film parts) { return rgb_to_oklab(paint_color(paints, poured(parts), ground, binder)); };
    const float3 coded = float3(uint3(at.x % imaging_paint_table_side, at.x / imaging_paint_table_side, at.y)) / float(imaging_paint_table_side - 1U);
    const float3 goal = rgb_to_oklab(coded * coded * (body > 0.0F ? float3(1.0F) : float3(sheet.color)));

    const auto improved = [&](const uint, const Paint_film held) {
        const float3 current = seen(held);
        const auto rate = [&](const uint index) {
            const auto raised = [&] {
                Paint_film next = held;
                next.planes[index / 4U][index % 4U] += nudge;
                return (seen(next) - current) / nudge;
            };
            return index < count ? raised() : float3(0.0F);
        };
        const metal::array<metal::float4x3, imaging_paint_limit_planes> rates{{{rate(0U), rate(1U), rate(2U), rate(3U)}, {rate(4U), rate(5U), rate(6U), rate(7U)}}};
        const float3 wanted = goal - current;
        const Paint_film open = held.mapped([&](const uint plane, const float4 parts) { return metal::select(float4(1.0F), float4(0.0F), parts <= 0.0F && wanted * rates[plane] < 0.0F); });
        const auto weighed = [&](const uint plane) {
            const metal::float4x3 rows = rates[plane];
            const float4 share = open.planes[plane];
            return metal::float4x3(rows[0] * share.x, rows[1] * share.y, rows[2] * share.z, rows[3] * share.w) * metal::transpose(rows);
        };
        const metal::float3x3 normal = weighed(0U) + weighed(1U) + metal::float3x3(stiffness);
        const metal::float3x3 cofactors(metal::cross(normal[1], normal[2]), metal::cross(normal[2], normal[0]), metal::cross(normal[0], normal[1]));
        const float3 correction = metal::transpose(cofactors) * wanted / metal::dot(normal[0], cofactors[0]);
        const Paint_film next = held.mapped([&](const uint plane, const float4 parts) { return metal::max(parts + stride * open.planes[plane] * (correction * rates[plane]), 0.0F); });
        return body > 0.0F ? next * safe_div(1.0F, next.total()) : next;
    };
    const Paint_film even = unit.mapped([&](const uint, const float4 pigment) { return metal::select(float4(0.0F), float4(1.0F / float(count)), pigment > 0.0F); });
    const Paint_film mixture = poured(fold(Steps<imaging_paint_table_rounds>(), body > 0.0F ? even : Paint_film{}, improved));
    each(Steps<imaging_paint_limit_planes>(planes), [&](const uint plane) { output.write(mixture.planes[plane], at, plane); });
}

// --- [SHEET]

[[kernel]] void imaging_paint_prepare(metal::texture2d_array<float, metal::access::write> painting [[texture(0)]],
    metal::texture2d_array<float, metal::access::write> ground [[texture(1)]],
    metal::texture2d<float> relief [[texture(2)]],
    const constant imaging_paint_sheet& sheet [[buffer(0)]],
    const constant imaging_paint_palette& palette [[buffer(1)]]) {
    constexpr metal::sampler whole(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear);
    const uint2 at = grid_position();
    const float2 extent = float2(texture_extent(painting));
    const paper_tooth tooth = sheet.tooth;
    const auto measured = [&] {
        const float2 texels = float2(texture_extent(relief)) / extent;
        return relief.sample(whole, shading::sample_position(at) / extent, metal::level(metal::log2(metal::max3(texels.x, texels.y, 1.0F)))).r;
    };
    const auto grown = [&] {
        const metal::float2x2 along = sheet.pixel * rotation(-sheet.grain);
        return tooth(along * pixel_offset(at, extent), along, relief).seen.value;
    };
    const float height = metal::is_null_texture(relief) || tooth.pictured() ? grown() : measured();
    const Band_spectrum bare = Band_spectrum::reflecting(float3(sheet.color)).mapped([&](const float4 seen) { return saunderson_internal(seen, palette.binder); });
    write_painted(painting, Painted{{}, {}, micrometers * height, 0.0F, 0.0F}, at);
    ground.write(bare.shorter, at, 0U);
    ground.write(bare.longer, at, 1U);
}

// --- [WASH]

[[kernel]] void imaging_paint_lay(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> passages [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(2)]],
    metal::texture2d<float, metal::access::read> drawing [[texture(3)]],
    metal::texture2d<float, metal::access::read> picture [[texture(4)]],
    metal::texture2d_array<float, metal::access::read> mixtures [[texture(5)]],
    metal::texture2d<float, metal::access::read> table [[texture(6)]],
    metal::texture2d<float, metal::access::read> numbers [[texture(7), function_constant(region_numbers)]],
    metal::texture2d<uint, metal::access::read> labels [[texture(7), function_constant(region_labels)]],
    const constant imaging_paint_wash& wash [[buffer(0)]],
    const constant imaging_paint_sheet& sheet [[buffer(1)]]) {
    struct Asked {
        Paint_film pigment;
        float water;
        float cover;
    };

    const uint2 at = grid_position();
    const uint2 extent = texture_extent(painting);
    const uint planes = paint_planes(painting);
    const Paints paints{table, planes};
    const float depth = micrometers * wash.water;
    const bool drawn = !metal::is_null_texture(drawing);
    const bool pictured = !drawn && !metal::is_null_texture(picture);
    const float laying = float(metal::any(float4(wash.water, wash.strength, wash.stirring, wash.blotting) > 0.0F));
    const Paint_film mix = Paint_film::of(planes, [&](const uint plane) { return wash.strength * lanes_of<4, float>([&](const int lane) { return wash.mix[4U * plane + uint(lane)]; }); });
    const auto asked = [&](const uint2 place) -> Asked {
        const auto followed = [&] {
            const float4 left = drawing.read(place);
            return Asked{mix * left.x, metal::min(left.y, depth), left.w * laying};
        };
        const auto matched = [&] {
            const float4 color = unpremultiply(picture.read(place));
            const Paint_film film = paint_matching(mixtures, color.rgb, planes);
            const float cover = film.total() > wash.bare ? metal::saturate(color.a) * laying : 0.0F;
            return Asked{film * (cover * wash.strength), depth * cover, cover};
        };
        return drawn ? followed() : pictured ? matched() : Asked{mix, depth, laying};
    };
    const auto pooled = [&] {
        const float2 point = shading::sample_position(at) * sheet.pixel;
        return metal::max(1.0F + 0.5F * wash.unevenness * gradient_noise(point / wash.pooling, wash.seed), 0.0F);
    };

    const Painted before = painted_at(painting, at);
    const Asked own = asked(at);
    const float poured = own.water * (wash.unevenness > 0.0F ? pooled() : 1.0F);
    const float prominence = paint_prominence(painting, at, sheet.pixel);
    const float caught = paint_contact(prominence, 2.0F * poured) * paint_column(prominence, poured);
    const Paint_film loose = paints.loose();
    const Paint_film laid = own.pigment * caught;
    const bool dry = before.water < driest;
    const float kept = 1.0F - wash.blotting * own.cover;
    const Paint_film resting = dry ? before.settled + before.floating : before.settled;
    const Paint_film stirred = resting * loose * (wash.stirring * own.cover);
    const Paint_film floating = ((dry ? Paint_film{} : before.floating) + stirred) * kept + laid * loose;
    const Paint_film settled = resting - stirred + laid - laid * loose;
    const float water = (dry ? 0.0F : before.water) * kept + poured * caught;
    const bool runs = water >= driest;
    write_painted(output,
        Painted{runs ? floating : Paint_film{}, runs ? settled : settled + floating, before.height, water, runs ? metal::max(dry ? 0.0F : before.wet, metal::min(own.cover * caught, 1.0F)) : 0.0F},
        at);

    const float bleeding = 0.5F * (1.0F - sheet.sizing);
    const Region_mask regions{numbers, labels};
    const uint region = regions(int2(at));
    const auto wetted = [&](const float4 surface, const float cover) { return metal::max(surface.y < driest ? 0.0F : surface.z, cover); };
    const float wet = wetted(float4(before.height, before.water, before.wet, 0.0F), own.cover);
    const auto passage = [&](const uint2 step) -> float2 {
        const uint2 beside = at + step;
        const bool inside = metal::all(beside < extent);
        const auto open = [&] {
            const Asked other = asked(beside);
            const float across = wetted(painting.read(beside, 2U * planes), other.cover);
            const auto continuing = [&] {
                const Paint_film change = own.pigment - other.pigment;
                const float difference = metal::length(change.planes[0]) + metal::length(change.planes[1]);
                const float least = wash.ending * (wash.bare + 0.05F + 0.5F * (own.pigment.total() + other.pigment.total()));
                return least * least / (least * least + difference * difference);
            };
            const float share = pictured ? continuing() : 1.0F;
            return float2(metal::max(metal::min(wet, across) * share, bleeding), float(share < 0.5F));
        };
        return inside && regions(int2(beside)) == region ? open() : float2(0.0F, float(inside));
    };
    const float2 right = passage(uint2(1U, 0U));
    const float2 down = passage(uint2(0U, 1U));
    const float edge = wet > 0.0F ? metal::max(right.y, down.y) : 1.0F;
    write_bound(passages, float4(right.x, down.x, edge, metal::max(wet, bleeding)), at);
}

[[kernel]] void imaging_paint_rim(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> passages [[texture(1)]],
    const device packed_ushort2* storage [[buffer(0)]],
    const constant imaging_distance_transform& transform [[buffer(1)]],
    const constant imaging_paint_water& liquid [[buffer(2)]],
    const constant imaging_paint_sheet& sheet [[buffer(3)]]) {
    const uint2 at = grid_position();
    const float4 bed = passages.read(at);
    const int2 edge = Nearest_sites{storage, texture_extent(passages), transform}(at, 0U);
    const auto gathered = [&] {
        const float stated = metal::max(liquid.rim_width, 1.0e-5F);
        const float width = metal::max(stated, 2.0F * sheet.pixel);
        const float inside = (metal::max(metal::distance(float2(at), float2(edge)), 1.0F) - 0.5F) * sheet.pixel / width;
        const float uneven = 2.0F * liquid.straying;
        const float strayed = gradient_noise(shading::sample_position(at) * sheet.pixel / (10.0F * stated), liquid.seed);
        return liquid.rim * sheet.sizing * stated / width * metal::exp2(-4.0F * (inside - 0.5F) * (inside - 0.5F)) * metal::exp(uneven * (strayed - 0.5F * uneven));
    };
    output.write(float4(bed.xy, edge.x >= 0 && bed.w > 0.0F ? gathered() : 0.0F, bed.w), at);
}

// --- [SCALES]

[[kernel]] void imaging_paint_halve(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> passages [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(2)]],
    metal::texture2d<float, metal::access::read> finer [[texture(3)]]) {
    const uint2 at = grid_position();
    const uint2 extent = texture_extent(finer);
    const uint sheet = output.get_array_size() - 1U;
    const auto held = [&](const uint2 place) { return metal::all(place < extent) ? finer.read(place) : float4(0.0F); };
    each(Steps<2U * imaging_paint_limit_planes>(sheet), [&](const uint plane) { output.write(quartered(painting, at, plane), at, plane); });
    const uint2 present = metal::min(extent - 2U * at, uint2(2U));
    const float4 surface = quartered(painting, at, sheet);
    output.write(float4(surface.x * 4.0F / float(present.x * present.y), surface.yzw), at, sheet);
    const float capacity = fold(Steps<4U>(), 0.0F, [&](const uint index, const float total) { return total + 0.25F * held(quarter_place(at, index)).w; });
    const auto passage = [&](const uint axis) {
        const uint2 along = axis == 0U ? uint2(1U, 0U) : uint2(0U, 1U);
        const auto row = [&](const uint side) {
            const uint2 first = 2U * at + side * along.yx;
            const float4 start = held(first);
            const float before = start.w > 0.0F ? start[axis] : 1.0F;
            const float after = held(first + 3U * along).w > 0.0F ? held(first + 2U * along)[axis] : 1.0F;
            return in_series(before, held(first + along)[axis], after);
        };
        return 0.5F * (row(0U) + row(1U));
    };
    passages.write(float4(passage(0U), passage(1U), 0.0F, capacity), at);
}

[[kernel]] void imaging_paint_run(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(1)]],
    metal::texture2d<float, metal::access::read> passages [[texture(2)]],
    metal::texture2d<float, metal::access::read> table [[texture(3)]],
    metal::texture2d<float> air [[texture(4)]],
    const constant imaging_paint_water& liquid [[buffer(0)]],
    const constant imaging_paint_round& pass [[buffer(1)]]) {
    constexpr metal::sampler stretched(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 at = grid_position();
    const int2 here(at);
    const int2 extent = int2(texture_extent(passages));
    const uint sheet = painting.get_array_size() - 1U;
    const Painted held = painted_at(painting, at);
    const float4 bed = passages.read(at);
    const float own_depth = safe_div(held.water, bed.w);
    const float reach = pass.cell * float(pass.stride);
    const float2 downhill = bearing(liquid.fall) * (metal::tan(liquid.tilt) * reach * micrometers);
    const float levelling = water_weight / (3.0F * liquid.viscosity) * pass.seconds / (reach * reach);
    const float mingling = most_exchange * paint_mingling(liquid.spreading, reach);
    const auto blown = [&] {
        const float2 wind = air.sample(stretched, shading::sample_position(at) / float2(extent)).rg;
        return wind * (air_drag * metal::length(wind) * pass.seconds / (2.0F * liquid.viscosity * reach * micrometers));
    };
    const float2 drift = metal::is_null_texture(air) ? float2(0.0F) : blown();

    const Paint_exchange exchanged = fold(Steps<4U>(), Paint_exchange{{}, 0.0F, 0.0F}, [&](const uint side, const Paint_exchange sum) {
        const uint axis = side & 1U;
        const int ahead = int(side & 2U) - 1;
        const int2 along = axis == 0U ? int2(1, 0) : int2(0, 1);
        const int2 beside = here + ahead * int(pass.stride) * along;
        const int2 owner = ahead > 0 ? here : beside;
        const auto narrowest = [&] {
            return fold(Steps<widest_stride>(pass.stride), 1.0F, [&](const uint cell, const float open) { return metal::min(open, passages.read(uint2(owner + int(cell) * along))[axis]); });
        };
        const float passage = metal::all(beside >= 0 && beside < extent) ? narrowest() : 0.0F;
        const auto exchange = [&] {
            const float4 surface = painting.read(uint2(beside), sheet);
            const float other_depth = safe_div(surface.y, passages.read(uint2(beside)).w);
            const float draw = unit_draws(int4(owner, int(axis), int(pass.scale)), liquid.seed).x;
            const float open = passage * metal::mix(1.0F, draw, liquid.straying);
            const float drop = own_depth + held.height - other_depth - surface.x + float(ahead) * downhill[axis];
            const float pushed = float(ahead) * drift[axis];
            const float source = drop > 0.0F ? own_depth : other_depth;
            const float thickness = source / micrometers;
            const float mobility = metal::min(levelling * thickness * thickness * thickness, most_exchange);
            const float2 water(held.water, surface.y);
            const float flow = metal::clamp(open * (mobility * drop + pushed * source * source), -0.25F * water.y, 0.25F * water.x);
            const float2 carried = metal::max(float2(flow, -flow), 0.0F);
            const float2 room = 0.25F * water - carried;
            const float mixed = metal::min(open * mingling * metal::min(water.x, water.y), metal::min(room.x, room.y));
            const float2 share = safe_div(carried + mixed, water);
            const Paint_film change =
                held.floating.mapped([&](const uint plane, const float4 own) { return plane < paint_planes(painting) ? share.y * painting.read(uint2(beside), plane) - share.x * own : float4(0.0F); });
            return Paint_exchange{sum.floating + change, sum.water - flow, sum.running + safe_div(carried.x + carried.y, metal::max(water.x, water.y))};
        };
        return passage > 0.0F ? exchange() : sum;
    });

    const float moved = metal::max(held.water + exchanged.water, 0.0F);
    const float water = pass.kept > 0.0F ? moved - metal::min(100.0F / liquid.drying * pass.seconds * bed.w, moved * (1.0F - pass.kept)) : 0.0F;
    const Paints paints{table, paint_planes(painting)};
    const float fallen = safe_div(pass.seconds * (water_viscosity / liquid.viscosity) * bed.w, moved);
    const Paint_film settling = paints.sinking().mapped([&](const uint, const float4 sinking) { return water > 0.0F ? -expm1(-fallen * sinking) : float4(1.0F); });
    const Paint_film floating = (held.floating + exchanged.floating).mapped([](const uint, const float4 pigment) { return metal::max(pigment, 0.0F); });
    const Paint_film staying = settling.mapped([](const uint, const float4 share) { return 1.0F - share; });
    const Paint_film lifted = held.settled * paints.loose() * staying * metal::saturate(exchanged.running);
    const Paint_film settled = held.settled + floating * settling - lifted;
    const Paint_film traveling = paints.sinking().mapped([&](const uint, const float4 sinking) { return 1.0F / (1.0F + sinking * (liquid.drying / 100.0F)); });
    const Paint_film rim = settled * paints.loose() * traveling * (pass.kept > 0.0F ? 0.0F : bed.z);
    write_painted(output, Painted{floating * staying + lifted, settled + rim, held.height, water, held.wet}, at);
}

[[kernel]] void imaging_paint_refine(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(1)]],
    metal::texture2d<float, metal::access::read> passages [[texture(2)]],
    metal::texture2d_array<float> before [[texture(3)]],
    metal::texture2d_array<float> after [[texture(4)]],
    metal::texture2d<float> wider [[texture(5)]],
    const constant imaging_paint_water& liquid [[buffer(0)]],
    const constant float& cell [[buffer(1)]]) {
    const uint2 at = grid_position();
    const float2 place = 0.5F * shading::sample_position(at);
    const uint planes = paint_planes(painting);
    const uint sheet = 2U * planes;
    const Painted held = painted_at(painting, at);
    const float room = safe_div(passages.read(at).w, wider.sample(halved_texels, place).w);
    const float mingled = paint_mingling(liquid.spreading, 2.0F * cell);
    const auto carried = [&](const float4 fine, const uint plane, const float4 gathering) {
        const float4 start = before.sample(halved_texels, place, plane);
        const float4 end = after.sample(halved_texels, place, plane);
        return fine * metal::min(safe_div(end, start, float4(1.0F)), 1.0F) + metal::max(end - start, 0.0F) * gathering;
    };
    const auto followed = [&](const float4 fine, const float4 around) {
        const float4 share = safe_div(fine, around);
        return metal::mix(float4(room), metal::min(share, 2.0F), metal::smoothstep(float4(0.0F), float4(0.5F), share));
    };
    const float4 column = followed(float4(held.water), float4(before.sample(halved_texels, place, sheet).y));
    const auto settling = [&](const uint plane) { return metal::mix(followed(held.floating.planes[plane], before.sample(halved_texels, place, plane)), column, mingled); };
    write_painted(output,
        Painted{
            Paint_film::of(planes, [&](const uint plane) { return carried(held.floating.planes[plane], plane, float4(room)); }),
            Paint_film::of(planes, [&](const uint plane) { return carried(held.settled.planes[plane], planes + plane, settling(plane)); }),
            held.height,
            carried(float4(0.0F, held.water, 0.0F, 0.0F), sheet, float4(room)).y,
            held.wet
        },
        at);
}

[[kernel]] void imaging_paint_weigh(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> refined [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> coarse [[texture(2)]]) {
    const uint2 at = grid_position();
    each(Steps<2U * imaging_paint_limit_planes + 1U>(output.get_array_size()),
        [&](const uint plane) { output.write(metal::clamp(safe_div(coarse.read(at, plane), quartered(refined, at, plane), float4(1.0F)), 0.5F, 2.0F), at, plane); });
}

[[kernel]] void imaging_paint_balance(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> refined [[texture(1)]],
    metal::texture2d_array<float> shares [[texture(2)]]) {
    const uint2 at = grid_position();
    const float2 place = 0.5F * shading::sample_position(at);
    const uint planes = paint_planes(refined);
    const Painted held = painted_at(refined, at);
    const auto share = [&](const uint plane) { return shares.sample(halved_texels, place, plane); };
    const auto balanced = [&](const Paint_film film, const uint first) { return Paint_film::of(planes, [&](const uint plane) { return film.planes[plane] * share(first + plane); }); };
    write_painted(output, Painted{balanced(held.floating, 0U), balanced(held.settled, planes), held.height, held.water * share(2U * planes).y, held.wet}, at);
}

// --- [LAYERS]

[[kernel]] void imaging_paint_glaze(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::write> under [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(2)]],
    metal::texture2d_array<float, metal::access::read> ground [[texture(3)]],
    metal::texture2d<float, metal::access::read> table [[texture(4)]]) {
    const uint2 at = grid_position();
    const Paints paints{table, paint_planes(painting)};
    const Painted held = painted_at(painting, at);
    const Paint_film film = held.floating + held.settled;
    const Band_spectrum covered = paints.film(film).over(paint_ground(ground, at));
    write_painted(output, Painted{{}, {}, held.height + paints.depth(film), 0.0F, 0.0F}, at);
    under.write(covered.shorter, at, 0U);
    under.write(covered.longer, at, 1U);
}

// --- [PICTURE]

[[kernel]] void imaging_paint_show(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> surface [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(2)]],
    metal::texture2d_array<float, metal::access::read> ground [[texture(3)]],
    metal::texture2d<float, metal::access::read> table [[texture(4)]],
    metal::texture2d<float, metal::access::read> picture [[texture(5)]],
    const constant imaging_paint_view& view [[buffer(0)]]) {
    constexpr float water_index = 1.333F;
    constexpr float water_roughness = 0.05F;
    const uint2 at = grid_position();
    const uint2 last = texture_extent(painting) - 1U;
    const Paints paints{table, paint_planes(painting)};
    const auto height = [&](const uint2 place) {
        const Painted paint = painted_at(painting, place);
        return paint.height + metal::max(paints.depth(paint.floating + paint.settled), paint.water);
    };
    const Painted held = painted_at(painting, at);
    const float shining = metal::smoothstep(driest, 20.0F * driest, held.water);
    const float binder = metal::mix(view.binder, metal::max(view.binder, water_index), shining);
    const float3 color = paint_color(paints, held.floating + held.settled, paint_ground(ground, at), binder);
    const uint2 before = metal::subsat(at, uint2(1U));
    const uint2 after = metal::min(at + 1U, last);
    const float2 rise(height(uint2(after.x, at.y)) - height(uint2(before.x, at.y)), height(uint2(at.x, after.y)) - height(uint2(at.x, before.y)));
    const float2 slope = rise / (micrometers * view.pixel * metal::max(float2(after - before), 1.0F));
    const float roughness = metal::mix(view.roughness, water_roughness, shining);
    const Sheet_light light = view.light;
    const float alpha = metal::is_null_texture(picture) ? 1.0F : metal::saturate(picture.read(at).a);
    output.write(float4(light(color, slope, roughness) * alpha, alpha), at);
    write_bound(surface, float4(height(at) / micrometers, slope, roughness), at);
}
