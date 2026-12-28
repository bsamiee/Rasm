#include <metal_stdlib>

#include "brush.h"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/shading/color/perceptual.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "paint.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float micrometers = 1.0e+6F;
constexpr constant float bristle_run = 24.0F;
constexpr constant float2 clear_form(0.05F, 0.4F);
constexpr constant uint stroke_planes = 2U;

constexpr metal::sampler smooth(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);

// --- [TYPES] ---------------------------------------------------------------------------

struct Paint_mark {
    float along;
    float left;
    float across;
    float pressure;
    float cover;
    float load;
    float2 heading;
    float bow;
    uint key;
};

struct Paint_layer {
    Painted paint;
    Band_spectrum ground;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto stroke_order(const uint turn) -> int2 {
    constexpr uint cells = imaging_paint_brush_limit_side * imaging_paint_brush_limit_side;
    const uint place = (turn * 17U + 5U) % cells;
    return int2(int(place % imaging_paint_brush_limit_side), int(place / imaging_paint_brush_limit_side));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [STROKES]

[[kernel]] void imaging_paint_place(metal::texture2d_array<float, metal::access::write> strokes [[texture(0)]],
    metal::texture2d<float> picture [[texture(1)]],
    metal::texture2d<float> form [[texture(2)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(3)]],
    metal::texture2d_array<float, metal::access::read> ground [[texture(4)]],
    metal::texture2d_array<float, metal::access::read> mixtures [[texture(5)]],
    metal::texture2d<float, metal::access::read> table [[texture(6)]],
    const constant imaging_paint_brush& brush [[buffer(0)]],
    const constant imaging_paint_sheet& sheet [[buffer(1)]],
    const constant imaging_paint_palette& palette [[buffer(2)]],
    const constant float& pitch [[buffer(3)]]) {
    const uint2 position = grid_position();
    const int2 cell = int2(position) - int(imaging_paint_brush_limit_margin);
    const uint planes = paint_planes(painting);
    const Paints paints{table, planes};
    const float2 extent = float2(texture_extent(painting)) * sheet.pixel;
    const float4 draws = unit_draws(cell, brush.seed);
    const float4 strays = 2.0F * unit_draws(cell, branch(brush.seed, 1U)) - 1.0F;
    const float2 center = (float2(cell) + draws.xy) * pitch;

    const auto wanted = [&](const float2 place, const float radius) {
        constexpr uint taps = 7U;
        const float texel = radius / (2.0F * sheet.pixel);
        const float4 sum = fold(Steps<taps>(), float4(0.0F), [&](const uint tap, const float4 held) {
            return held + picture.sample(smooth, (place + radius * fibonacci_point(tap, taps).disc()) / extent, metal::level(metal::log2(metal::max(texel, 1.0F))));
        });
        return rgb_to_oklab(unpremultiply_translucent(sum / float(taps)).rgb);
    };
    const auto seen = [&](const float2 place, const float radius) {
        constexpr uint taps = 5U;
        const int2 last = int2(texture_extent(painting)) - 1;
        const float3 sum = fold(Steps<taps>(), float3(0.0F), [&](const uint tap, const float3 held) {
            const uint2 at = uint2(metal::clamp(int2(metal::floor((place + radius * fibonacci_point(tap, taps).disc()) / sheet.pixel)), int2(0), last));
            const Painted paint = painted_at(painting, at);
            return held + paint_color(paints, paint.floating + paint.settled, paint_ground(ground, at), palette.binder);
        });
        return rgb_to_oklab(sum / float(taps));
    };
    const auto measured = [&](const float2 place) {
        constexpr uint taps = 8U;
        const float step = 0.25F * brush.width;
        const auto level = metal::level(metal::log2(metal::max(step / sheet.pixel, 1.0F)));
        return fold(Steps<taps>(), float3(0.0F), [&](const uint tap, const float3 held) {
            const float2 beside = place + brush.width * fibonacci_point(tap, taps).disc();
            const auto slope = [&](const float2 axis) { return picture.sample(smooth, (beside + axis) / extent, level).rgb - picture.sample(smooth, (beside - axis) / extent, level).rgb; };
            return held + structure_tensor(slope(float2(step, 0.0F)), slope(float2(0.0F, step)));
        });
    };
    const auto directed = [&](const float2 place) {
        const float2 turn = Orientation::doubled(metal::is_null_texture(form) ? measured(place) : form.sample(smooth, place / extent, metal::level(0.0F)).xyz);
        const float coherence = metal::length(turn);
        const float share = brush.following * metal::smoothstep(clear_form.x, clear_form.y, coherence);
        return Orientation::of(metal::mix(bearing(2.0F * brush.angle), safe_div(turn, float2(coherence)), share)).along;
    };

    const float reach = 0.5F * brush.width;
    const float2 along = rotation(brush.swing * strays.x) * directed(center) * metal::copysign(1.0F, draws.w - 0.5F);
    const auto turned = [&](const float side) {
        const float2 next = directed(center + side * brush.width * along);
        return next * metal::copysign(1.0F, metal::dot(next, along));
    };
    const float2 behind = turned(-1.0F);
    const float2 ahead = turned(1.0F);
    const float bow = metal::clamp(wedge(behind, ahead) / (2.0F * brush.width), -0.5F / brush.width, 0.5F / brush.width);

    const float3 target = wanted(center, reach);
    const float3 previous = brush.dirt > 0.0F ? wanted((float2(cell) - float2(0.5F, -0.5F)) * pitch, reach) : target;
    const float3 dirtied = metal::mix(target, previous, brush.dirt);
    const float3 variation(brush.variation);
    const float3 color(dirtied.x + variation.x * strays.y, rotation(variation.z * strays.w) * dirtied.yz * (1.0F + variation.y * strays.z));
    const bool laid = metal::distance(target, seen(center, reach)) >= brush.tolerance * (0.5F + draws.z);

    const auto drawn = [&](const float side) {
        constexpr uint steps = 6U;
        const float stride = brush.length * reach / float(steps);
        const auto fitting = [&](const uint index) {
            const float distance = side * stride * float(index + 1U);
            const float2 place = center + distance * along + 0.5F * bow * distance * distance * float2(-along.y, along.x);
            const float3 there = wanted(place, 0.5F * reach);
            return metal::distance(there, color) <= metal::max(metal::distance(there, seen(place, 0.5F * reach)), brush.tolerance);
        };
        const uint reached = fold(Steps<steps>(), 0U, [&](const uint index, const uint held) { return held == index && fitting(index) ? index + 1U : held; });
        return metal::max(stride * float(reached), reach);
    };

    const uint turn = uint(cell.x + 0x1000 * cell.y) % metal::max(brush.refill, 1U);
    const float load = metal::exp(-float(turn) * brush.length * brush.width / brush.spending);
    const float covering = palette.body > 0.0F ? micrometers * brush.film * brush.pigment / palette.body : 1.0F;
    const Paint_film mixture = paint_matching(mixtures, oklab_to_rgb(color), planes) * covering;
    strokes.write(float4(center, metal::precise::atan2(along.y, along.x), bow), position, 0U);
    strokes.write(laid ? float4(drawn(-1.0F), drawn(1.0F), load, 0.0F) : float4(0.0F), position, 1U);
    each(Steps<imaging_paint_limit_planes>(planes), [&](const uint plane) { strokes.write(mixture.planes[plane], position, stroke_planes + plane); });
}

// --- [MARKS]

[[kernel]] void imaging_paint_mark(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::write> under [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> painting [[texture(2)]],
    metal::texture2d_array<float, metal::access::read> ground [[texture(3)]],
    metal::texture2d_array<float, metal::access::read> strokes [[texture(4)]],
    metal::texture2d<float, metal::access::read> drawing [[texture(5)]],
    metal::texture2d<float, metal::access::read> contact [[texture(6)]],
    metal::texture2d<float, metal::access::read> table [[texture(7)]],
    const constant imaging_paint_brush& brush [[buffer(0)]],
    const constant imaging_paint_sheet& sheet [[buffer(1)]],
    const constant float& pitch [[buffer(2)]]) {
    const uint2 at = grid_position();
    const uint planes = paint_planes(painting);
    const Paints paints{table, planes};
    const float2 point = shading::sample_position(at) * sheet.pixel;
    const float prominence = paint_prominence(painting, at, sheet.pixel);
    const float reach = 0.5F * brush.width;
    const float film = micrometers * brush.film;

    const auto marked = [&](const thread Paint_layer& held, const Paint_mark mark, const Paint_film pigment) -> Paint_layer {
        const float side = mark.across * reach;
        const float hair = side / brush.bristle;
        const float4 strays = 2.0F * unit_draws(int2(int(metal::floor(hair)), int(mark.key & 0xFFFFU)), branch(brush.seed, mark.key)) - 1.0F;
        const float resolved = frequency_clamp(sheet.pixel / brush.bristle);
        const float ridge = resolved * gradient_noise(float2(hair, mark.along / (bristle_run * brush.bristle)), branch(mark.key, 2U)) / noise_deviation;
        const float inside = reach - metal::abs(side);
        const float fraying = brush.width * brush.streaking * 0.25F * (1.0F + strays.y);
        const float ended = metal::smoothstep(0.0F, 0.5F * reach, mark.along - 0.5F * fraying) * metal::smoothstep(0.0F, reach, mark.left - fraying);
        const float load = mark.load * metal::exp(-mark.along / brush.spending) * (1.0F + brush.streaking * strays.x * resolved);
        const float ploughed = metal::max(1.0F + brush.furrow * ridge + brush.bead * metal::exp(-metal::max(inside, 0.0F) / (2.0F * brush.bristle)), 0.0F);
        const float light = brush.lifting * (0.5F + 0.5F * strays.z) * resolved;
        const float pressed = metal::saturate((mark.pressure - light) / (1.0F - light)) * ended;
        const float laid = film * load * pressed;
        const float touching =
            mark.cover * metal::saturate(0.5F + inside / sheet.pixel) * float(pressed > 0.0F) * paint_contact(prominence, 2.0F * laid + micrometers * brush.bristle * 0.25F * pressed);

        struct Taken {
            Paint_film pigment;
            float water;
        };

        const auto taken = [&] {
            constexpr uint taps = 4U;
            const float span = metal::min(mark.along, 3.0F * brush.carrying);
            const uint2 last = texture_extent(painting) - 1U;
            const float total = float(taps + 1U);
            const Taken own{held.paint.floating * (1.0F / total), held.paint.water / total};
            return fold(Steps<taps>(), own, [&](const uint tap, const Taken sum) {
                const float distance = span * (float(tap) + 0.5F) / float(taps);
                const float2 place = point - distance * mark.heading + 0.5F * mark.bow * distance * distance * float2(-mark.heading.y, mark.heading.x);
                const Painted there = painted_at(painting, uint2(metal::clamp(int2(metal::floor(place / sheet.pixel)), int2(0), int2(last))));
                const float weight = metal::exp(-distance / brush.carrying) / total;
                return Taken{sum.pigment + there.floating * weight, sum.water + there.water * weight};
            });
        };
        const float pickup = metal::mix(brush.pickup[0], brush.pickup[1], pressed);
        const float mingling = metal::mix(brush.mingling[0], brush.mingling[1], pressed);
        const Taken carried = pickup * mingling > 0.0F ? taken() : Taken{{}, 0.0F};
        const float returned = pickup * mingling * -expm1(-mark.along / brush.carrying) * ploughed;
        const float kept = 1.0F - pickup * touching;
        const float buried = brush.stacking * touching;
        const Paint_film above = held.paint.floating * kept;
        const Paint_film covered = (above + held.paint.settled) * buried;
        const auto stacked = [&] { return paints.film(covered).over(held.ground); };
        return Paint_layer{
            Painted{
                above * (1.0F - buried) + pigment * (touching * load * pressed * ploughed) + carried.pigment * (touching * returned),
                held.paint.settled * (1.0F - buried),
                held.paint.height + buried * metal::max(paints.depth(above + held.paint.settled), held.paint.water * kept),
                held.paint.water * kept * (1.0F - buried) + touching * (laid * ploughed + carried.water * returned),
                metal::max(held.paint.wet, touching)
            },
            buried > 0.0F ? stacked() : held.ground
        };
    };

    const auto followed = [&](const Paint_layer start) {
        const float4 place = contact.read(at);
        const float4 left = read_or(drawing, at, float4(0.0F, 0.0F, 1.0F, float(place.z > 0.0F)));
        const Paint_film pigment = Paint_film::of(planes, [&](const uint plane) { return float4(brush.mix[plane]) * (film * brush.pigment); });
        const Paint_mark mark{place.x, INFINITY, metal::clamp(place.y, -1.0F, 1.0F), place.z, left.w, left.z, bearing(place.w), 0.0F, brush.seed};
        return left.w > 0.0F ? marked(start, mark, pigment) : start;
    };
    const auto painted = [&](const Paint_layer start) {
        constexpr int side = int(imaging_paint_brush_limit_side);
        const int2 first = int2(metal::floor(point / pitch)) + int(imaging_paint_brush_limit_margin) - int(imaging_paint_brush_limit_reach);
        const int2 count(texture_extent(strokes));
        return fold(Steps<imaging_paint_brush_limit_side * imaging_paint_brush_limit_side>(), start, [&](const uint turn, const thread Paint_layer& held) {
            const int2 cell = first + (stroke_order(turn) - first % side + side) % side;
            const auto crossed = [&] {
                const float4 placed = strokes.read(uint2(cell), 0U);
                const float4 spans = strokes.read(uint2(cell), 1U);
                const float2 axis = bearing(placed.z);
                const float2 offset = point - placed.xy;
                const float along = metal::dot(offset, axis);
                const float across = wedge(axis, offset) - 0.5F * placed.w * along * along;
                const auto painted_by = [&] {
                    const Paint_film pigment = Paint_film::of(planes, [&](const uint plane) { return strokes.read(uint2(cell), stroke_planes + plane); });
                    const float2 heading = rotation(placed.w * along) * axis;
                    return marked(held, Paint_mark{along + spans.x, spans.y - along, across / reach, 1.0F, 1.0F, spans.z, heading, placed.w, hashed(cell, brush.seed).x}, pigment);
                };
                const bool met = spans.z > 0.0F && along > -spans.x && along < spans.y && metal::abs(across) < reach + 0.5F * sheet.pixel;
                return met ? painted_by() : held;
            };
            return metal::all(cell >= 0 && cell < count) ? crossed() : held;
        });
    };

    const Paint_layer start{painted_at(painting, at), paint_ground(ground, at)};
    const Paint_layer finished = metal::is_null_texture(strokes) ? followed(start) : painted(start);
    write_painted(output, finished.paint, at);
    under.write(finished.ground.shorter, at, 0U);
    under.write(finished.ground.longer, at, 1U);
}
