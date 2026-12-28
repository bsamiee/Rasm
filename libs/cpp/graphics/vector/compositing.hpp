#pragma once

#ifdef __METAL_VERSION__

#include "coverage.hpp"
#include "drawings.h"
#include "drawings.hpp"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "paints.h"
#include "paths.h"
#include "tiles.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

struct Held_level {
    packed_float4 color MEANING("Premultiplied, with what the level stands on");
    packed_float4 initial MEANING("What it stands on, 0 for an isolated one");
    float opacity MEANING("Of its nodes alone");
    float shape;
    float mask;

    static auto on(const float4 color, const float mask) -> Held_level { return {packed_float4(color), packed_float4(color), 0.0F, 0.0F, mask}; }

    auto own() const -> float4 { return float4(color) - (1.0F - opacity) * float4(initial); }

    auto under(const bool knockout, const Blending_mode_code mode, const float4 source, const float source_shape) const -> Held_level {
        const float4 behind(knockout ? initial : color);
        const float4 mixed(blended_emission(signal_blending(mode), behind, packed_layer(source)), source.a);
        const float bare = source_shape - source.a;
        const float4 next = (1.0F - source_shape) * float4(color) + bare * behind + mixed;
        return {packed_float4(next), initial, (1.0F - source_shape + (knockout ? 0.0F : bare)) * opacity + source.a, metal::fma(1.0F - source_shape, shape, source_shape), mask};
    }

    auto masked(const float value) const -> Held_level { return {color, initial, opacity, shape, value}; }
};

struct Pixel_region {
    Pixel_samples left MEANING("Samples no region has taken yet");
    Pixel_samples own;
    uint sample MEANING("Sample the region is found around, vector_none while at most one edge crosses the pixel");
    uint edge MEANING("Tile of that edge");
    float area MEANING("Share of the pixel inside it");
    uint taken MEANING("Regions finished");
    bool blended MEANING("Its area went in as opacity, so no second region is needed");
    bool divided MEANING("A second edge was met, so the pixel starts again with samples");

    static auto whole() -> Pixel_region { return {Pixel_samples::whole(), Pixel_samples::whole(), vector_none, vector_none, 0.0F, 0U, false, false}; }

    static auto around(const thread Pixel_samples& left, const uint taken) -> Pixel_region { return {left, left, left.first(), vector_none, 0.0F, taken, false, false}; }
};

struct Pixel_progress {
    Pixel_region region;
    uint reference;
    uint open MEANING("Level the walk is in");
    uint hidden MEANING("Level whose clip leaves this region out");
    uint depth;
    uint top MEANING("Name of the topmost node of this region");
    packed_float4 color MEANING("Of the regions finished, weighed by area");
    float shape;
    float widest MEANING("Area of the largest region so far");
    uint identity;
    bool finished;

    static auto start() -> Pixel_progress { return {Pixel_region::whole(), 0U, vector_none, vector_none, 0U, vector_none, packed_float4(0.0F), 0.0F, 0.0F, vector_none, false}; }
};

static_assert(sizeof(Held_level) == vector_held_bytes && sizeof(Pixel_progress) == vector_progress_bytes);

struct Ramp_rows {
    const device vector_ramp_stop* stops;
    const device vector_mesh_point* points;
    const device packed_float4* boxes;
};

struct Window_rows {
    constant vector_window& window;
    constant vector_batch* batches;
    Drawing_block drawing;
    const device vector_level* levels;
    const device vector_placed* placed;
    const device vector_strip* strips;
    const device vector_reference* references;
    Ramp_rows ramps;
    Tile_outlines outlines;
};

template <typename Levels>
struct Pixel_compositor {
    Window_rows rows;
    vector_tile_list list;
    uint2 pixel;
    Levels held;

    // --- [LEVELS]

    auto inside(const uint level, const uint around) const -> bool { return level != vector_none && level >= around && level < rows.levels[around].last; }

    auto flagged(const uint level, const vector_level_flags flag) const -> bool { return level != vector_none && (rows.levels[level].flags & flag) != 0; }

    auto level_at(const uint reference) const -> uint { return reference < list.count ? uint(rows.placed[rows.references[list.first + reference].placed].level) : uint(vector_none); }

    auto mask_value(const device vector_level& level, const thread Held_level& drawn) const -> float {
        const float4 color(drawn.color);
        const float3 over = color.rgb + (1.0F - color.a) * float4(level.backdrop).rgb;
        const float read = (level.flags & vector_level_flags_luminosity) != 0 ? metal::dot(over, float3(0.3F, 0.59F, 0.11F)) : color.a;
        const float value = (level.flags & vector_level_flags_inverted) != 0 ? 1.0F - read : read;
        const auto curved = [&] {
            const device float* const values = rows.drawing.values() + level.first_value;
            const float at = metal::saturate(value) * float(level.value_count - 1U);
            const uint below = metal::min(uint(at), level.value_count - 1U);
            return metal::mix(values[below], values[metal::min(below + 1U, level.value_count - 1U)], at - float(below));
        };
        return level.value_count > 0U ? curved() : value;
    }

    // --- [COVERAGE]

    [[gnu::noinline]] auto share_inside(const uint tile, const vector_fill_rule rule, const bool linear, thread Pixel_region& region) const -> float {
        const auto sampled = [&] {
            const Pixel_samples drawn = rows.outlines.samples(tile, rule, pixel);
            const bool within = drawn.holds(region.sample);
            region.own = within ? region.own.shared(drawn) : region.own.without(drawn);
            return float(within);
        };
        const auto exact = [&] {
            const float area = rows.outlines.area(tile, rule, pixel);
            const auto edged = [&] {
                region.divided = region.edge != vector_none && region.edge != tile;
                region.blended = region.blended || (linear && region.taken == 0U);
                region.edge = tile;
                region.area = area;
                return region.blended ? area : float(region.taken == 0U);
            };
            return area > 0.0F && area < 1.0F ? edged() : area;
        };
        return tile == vector_none ? 1.0F : region.sample != vector_none ? sampled() : exact();
    }

    // --- [PAINT]

    [[gnu::noinline]] auto ink(const device vector_placed& shape, const device vector_item& item) const -> float4 {
        constant vector_window& window = rows.window;
        const metal::float3x3 view = transform(window.matrix);
        const auto copies = [&] {
            const metal::float3x2 around = transform(rows.batches[shape.batch].transform);
            return view * metal::float3x3(float3(around[0], 0.0F), float3(around[1], 0.0F), float3(around[2], 1.0F));
        };
        const metal::float3x3 matrix = item.paint_space == vector_paint_space_path ? transform(shape.matrix) : item.paint_space == vector_paint_space_copies ? copies() : view;
        const metal::float3x3 inverse = metal::transpose(metal::float3x3(metal::cross(matrix[1], matrix[2]), metal::cross(matrix[2], matrix[0]), metal::cross(matrix[0], matrix[1])));
        const uint2 page = pixel + uint2(window.origin[0], window.origin[1]);
        const float4 color =
            paint_color(rows.drawing.paints()[item.paint], rows.ramps.stops, rows.ramps.points, rows.ramps.boxes, window.encoding, window.dither, shading::sample_position(pixel), page, inverse);
        return color * premultiply(float4(shape.tint));
    }

    auto dissolved(const Blending_mode_code mode, const float4 color, const uint seed) const -> float4 {
        const uint2 page = pixel + uint2(rows.window.origin[0], rows.window.origin[1]);
        return mode == blending_mode_code_dissolve ? packed_layer(color).dissolved(dissolve_threshold(page, seed)).packed() : color;
    }

    // --- [STEPS]

    auto closed(thread Pixel_progress& at) const -> void {
        const device vector_level& level = rows.levels[at.open];
        const auto joined = [&] {
            const Held_level top = held[at.depth];
            const Held_level below = held[at.depth - 1U];
            const auto composited = [&] {
                const float share = level.opacity * top.mask;
                const float shape = (level.flags & vector_level_flags_shaped) != 0 ? top.shape * share : top.shape;
                const auto mode = static_cast<Blending_mode_code>(level.blend_mode);
                return below.under(flagged(level.parent, vector_level_flags_knockout), mode, dissolved(mode, share * top.own(), at.open), shape);
            };
            held[at.depth - 1U] = (level.flags & vector_level_flags_mask) != 0 ? below.masked(mask_value(level, top)) : composited();
            at.depth -= 1U;
        };
        (level.flags & vector_level_flags_held) != 0 ? joined() : void();
        at.open = level.parent;
    }

    auto opened(thread Pixel_progress& at, const uint target) const -> void {
        const uint child = fold(
            Steps<vector_nesting_limit>(),
            target,
            [&](const uint, const uint level) { return uint(rows.levels[level].parent); },
            [&](const uint level) { return rows.levels[level].parent != at.open; });
        const device vector_level& level = rows.levels[child];
        const auto clipped = [&] {
            const uint clip = level.clip;
            const Strip_place place = clip != vector_none ? strip_at(rows.placed[clip], pixel / vector_tile_side) : Strip_place{vector_none, 0U};
            const auto crossed = [&] {
                const vector_strip strip = rows.strips[place.strip];
                const bool edge = (strip.crossed & place.bit()) != 0U;
                const vector_fill_rule rule = rows.drawing.items()[rows.placed[clip].item].fill_rule;
                return edge || (strip.covered & place.bit()) != 0U ? share_inside(edge ? place.row_in(strip) : uint(vector_none), rule, false, at.region) : 0.0F;
            };
            return place.strip != vector_none ? crossed() : 0.0F;
        };
        const bool shown = (level.flags & vector_level_flags_clipped) == 0 || clipped() > 0.0F;
        const auto entered = [&] {
            const Held_level below = held[at.depth];
            const float4 behind(flagged(at.open, vector_level_flags_knockout) ? below.initial : below.color);
            at.depth += 1U;
            held[at.depth] = Held_level::on((level.flags & vector_level_flags_isolated) != 0 ? float4(0.0F) : behind, level.outside);
        };
        shown && (level.flags & vector_level_flags_held) != 0 ? entered() : void();
        at.open = shown ? child : at.open;
        at.hidden = shown ? uint(vector_none) : child;
    }

    auto painted(thread Pixel_progress& at) const -> void {
        const vector_reference reference = rows.references[list.first + at.reference];
        const device vector_placed& shape = rows.placed[reference.placed];
        const device vector_item& item = rows.drawing.items()[shape.item];
        const auto mode = static_cast<Blending_mode_code>(item.blend_mode);
        const float share = share_inside(reference.tile, item.fill_rule, at.reference + 1U >= list.linear, at.region);
        const auto laid = [&] {
            const Held_level below = held[at.depth];
            held[at.depth] = below.under(flagged(at.open, vector_level_flags_knockout), mode, share * dissolved(mode, ink(shape, item), item.id), share);
            at.top = flagged(at.open, vector_level_flags_unseen) ? at.top : uint(item.id);
        };
        share > 0.0F && !at.region.divided ? laid() : void();
        at.reference += 1U;
    }

    auto restarted(thread Pixel_progress& at, const float4 page) const -> void {
        at.reference = 0U;
        at.open = vector_none;
        at.hidden = vector_none;
        at.depth = 0U;
        at.top = vector_none;
        held[0] = Held_level::on(page, 1.0F);
    }

    auto gathered(thread Pixel_progress& at, const float4 page) const -> void {
        const thread Pixel_region& region = at.region;
        const bool sampled = region.sample != vector_none;
        const bool last = sampled ? region.taken + 1U >= rows.window.regions : region.edge == vector_none || region.blended || region.taken > 0U;
        const float exact = region.edge == vector_none || region.blended ? 1.0F : region.taken == 0U ? region.area : 1.0F - region.area;
        const float weight = !sampled ? exact : last ? region.left.area() : region.own.area();
        const Pixel_samples left = region.left.without(region.own);
        const Held_level drawn = held[0];
        at.color = packed_float4(float4(at.color) + weight * float4(drawn.color));
        at.shape += weight * drawn.shape;
        at.identity = weight > at.widest ? at.top : at.identity;
        at.widest = metal::max(at.widest, weight);
        at.finished = last || (sampled && !left.any());
        at.region.taken += 1U;
        sampled && !at.finished ? void(at.region = Pixel_region::around(left, region.taken)) : void();
        restarted(at, page);
    }

    auto stepped(thread Pixel_progress& at, const float4 page) const -> void {
        const uint target = level_at(at.reference);
        const bool leaves = at.open != vector_none && !inside(target, at.open);
        const bool skips = at.hidden != vector_none && inside(target, at.hidden);
        const auto divided = [&] {
            at = Pixel_progress::start();
            at.region = Pixel_region::around(Pixel_samples::whole(), 0U);
            restarted(at, page);
        };
        leaves ? closed(at) : skips ? void(at.reference += 1U) : target != at.open ? opened(at, target) : at.reference < list.count ? painted(at) : gathered(at, page);
        at.region.divided ? divided() : void();
    }

    [[gnu::always_inline]] auto operator()(thread Pixel_progress& at, const float4 page) const -> void {
        fold(Steps<vector_composite_steps>(), 0U, [&](const uint, const uint) { return (stepped(at, page), 0U); }, [&](const uint) { return !at.finished; });
    }
};

#endif
