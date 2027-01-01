#include <metal_stdlib>

#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"

#include "coverage.hxx"
#include "drawings.h"
#include "drawings.hxx"
#include "paints.h"
#include "paths.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool draws_color [[function_constant(vector_result_constant_color)]];
constant bool draws_coverage [[function_constant(vector_result_constant_coverage)]];
constant bool draws_identity [[function_constant(vector_result_constant_identity)]];

constexpr constant uint composite_rounds MEANING("Dispatches the most steps a pixel can count take") = ~0U / vector_composite_steps + 1U;

const device uchar* constant drawing_bytes [[buffer(0)]];
const device vector_level* constant levels [[buffer(1)]];
const device vector_placed* constant placed_shapes [[buffer(2)]];
const device vector_strip* constant strips [[buffer(3)]];
const device vector_tile* constant tiles [[buffer(4)]];
const device vector_segment* constant segments [[buffer(5)]];
const device uint* constant areas [[buffer(6)]];
const device vector_tile_list* constant lists [[buffer(7)]];
const device vector_reference* constant references [[buffer(8)]];
const device vector_ramp_stop* constant ramp_stops [[buffer(9)]];
const device vector_mesh_point* constant mesh_points [[buffer(10)]];
const device packed_float4* constant mesh_boxes [[buffer(11)]];
const device vector_color_site* constant color_sites [[buffer(12)]];
constant vector_window* constant drawn_window [[buffer(13)]];
constant vector_batch* constant batches [[buffer(14)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Held_level {
    packed_float4 color MEANING("Premultiplied, with what the level stands on");
    packed_float4 initial MEANING("What it stands on, 0 for an isolated one");
    float opacity MEANING("Of its nodes alone");
    float shape;
    float mask;

    static auto on(const float4 color, const float mask) -> Held_level { return {packed_float4(color), packed_float4(color), 0.0F, 0.0F, mask}; }

    auto own() const -> float4 { return float4(color) - (1.0F - opacity) * float4(initial); }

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

    [[gnu::always_inline]] static auto whole() -> Pixel_region { return {Pixel_samples::whole(), Pixel_samples::whole(), vector_none, vector_none, 0.0F, 0U, false, false}; }

    [[gnu::always_inline]] static auto around(const thread Pixel_samples& left, const uint taken) -> Pixel_region { return {left, left, left.first(), vector_none, 0.0F, taken, false, false}; }
};

struct Pixel_progress {
    Pixel_region region;
    uint reference;
    uint open MEANING("Level the walk is in");
    uint hidden MEANING("Level whose clip leaves this region out");
    uint depth;
    uint top MEANING("Name of the topmost node of this region, 0 for the page");
    packed_float4 color MEANING("Of the regions finished, weighed by area");
    float shape;
    float widest MEANING("Area of the largest region so far");
    uint identity;
    bool finished;

    [[gnu::always_inline]] static auto start() -> Pixel_progress { return {Pixel_region::whole(), 0U, vector_none, vector_none, 0U, 0U, packed_float4(0.0F), 0.0F, 0.0F, 0U, false}; }
};

static_assert(sizeof(Held_level) == vector_held_bytes && sizeof(Pixel_progress) == vector_progress_bytes);

template <typename Levels>
struct Pixel_compositor {
    Tile_region region;
    constant vector_batch* batches;
    Paint_rows paints;
    uint2 pixel;
    Levels held;

    // --- [LEVELS]

    auto inside(const uint level, const uint around) const -> bool { return level != vector_none && level >= around && level < region.levels[around].last; }

    auto flagged(const uint level, const vector_level_flags flag) const -> bool { return level != vector_none && (region.levels[level].flags & flag) != 0; }

    auto level_at(const uint reference) const -> uint { return reference < region.list.count ? uint(region.placed[region.references[region.list.first + reference].placed].level) : uint(vector_none); }

    // --- [COVERAGE]

    [[gnu::noinline]] auto share_inside(const uint tile, const vector_fill_rule rule, const bool linear, thread Pixel_region& seen) const -> float {
        const auto sampled = [&] {
            const Pixel_samples drawn = region.outlines.samples(tile, rule, pixel);
            const bool within = drawn.holds(seen.sample);
            seen.own = within ? seen.own.shared(drawn) : seen.own.without(drawn);
            return float(within);
        };
        const auto exact = [&] {
            const float area = region.outlines.area(tile, rule, pixel);
            const auto edged = [&] {
                seen.divided = seen.edge != vector_none && seen.edge != tile;
                seen.blended = seen.blended || (linear && seen.taken == 0U);
                seen.edge = tile;
                seen.area = area;
                return seen.blended ? area : float(seen.taken == 0U);
            };
            return area > 0.0F && area < 1.0F ? edged() : area;
        };
        return tile == vector_none ? 1.0F : seen.sample != vector_none ? sampled() : exact();
    }

    // --- [PAINT]

    auto under(const Held_level below, const bool knockout, const shading_blend_mode mode, const float4 source, const float share, const uint overprint = 0U) const -> Held_level {
        const float4 behind(knockout ? below.initial : below.color);
        const float3 mixed = blended_emission(signal_blending(mode), behind, packed_layer(source));
        const auto separated = [&] {
            const uint3 index = region.outlines.window.first_ink + uint3(0U, 1U, 2U);
            const uint process = uint(region.drawing.header().process);
            const bool toned = mode == shading_blend_mode_hue || mode == shading_blend_mode_saturation || mode == shading_blend_mode_color;
            const bool coupled = toned || mode == shading_blend_mode_luminosity || mode == shading_blend_mode_darker_color || mode == shading_blend_mode_lighter_color;
            const bool changes_paper = mode == shading_blend_mode_difference || mode == shading_blend_mode_exclusion || mode == shading_blend_mode_subtract;
            const bool3 spot = index >= process;
            const bool3 black = bool3(process != uint(vector_process_cmy)) && (index + 1U == process);
            const bool3 keep = (((uint3(overprint) >> index) & 1U) != 0U && source.rgb == source.a) || (black && bool3(toned));
            const float3 unmarked = source.a * behind.rgb + (1.0F - behind.a) * source.rgb;
            const bool3 normal = (spot && bool3(coupled || changes_paper)) || (black && bool3(coupled));
            return metal::select(metal::select(mixed, source.rgb, normal), unmarked, keep);
        };
        const float4 emission(region.drawing.header().inks == 0U ? mixed : separated(), source.a);
        const float bare = share - source.a;
        const float4 next = (1.0F - share) * float4(below.color) + bare * behind + emission;
        return {packed_float4(next), below.initial, (1.0F - share + (knockout ? 0.0F : bare)) * below.opacity + source.a, metal::fma(1.0F - share, below.shape, share), below.mask};
    }

    [[gnu::noinline]] auto ink(const device vector_placed& shape, const device vector_item& item) const -> float4 {
        constant vector_window& window = region.outlines.window;
        const metal::float3x3 view = transform(window.matrix);
        const auto copies = [&] {
            const metal::float3x2 around = transform(batches[shape.batch].transform);
            return view * metal::float3x3(float3(around[0], 0.0F), float3(around[1], 0.0F), float3(around[2], 1.0F));
        };
        const auto framed = [&]() -> metal::float3x3 {
            switch (item.paint_space) {
            case vector_paint_space_path:
                return transform(shape.matrix);
            case vector_paint_space_copies:
                return copies();
            case vector_paint_space_drawing:
                return view;
            }
        };
        const metal::float3x3 matrix = framed();
        const metal::float3x3 inverse = metal::transpose(metal::float3x3(metal::cross(matrix[1], matrix[2]), metal::cross(matrix[2], matrix[0]), metal::cross(matrix[0], matrix[1])));
        const uint2 page = pixel + uint2(window.origin[0], window.origin[1]);
        const bool light = region.drawing.header().inks == 0U;
        const float4 color =
            paints.color(region.drawing.paints()[item.paint + window.first_ink / 3U], window.encoding, window.dither, graphics::shading::sample_position(pixel), page, inverse, !light);
        const float4 tinted = color * premultiply(float4(shape.tint));
        return light ? tinted : float4(tinted.a - tinted.rgb, tinted.a);
    }

    auto dissolved(const shading_blend_mode mode, const float4 color, const uint seed) const -> float4 {
        constant vector_window& window = region.outlines.window;
        const uint2 page = pixel + uint2(window.origin[0], window.origin[1]);
        return mode == shading_blend_mode_dissolve ? packed_layer(color).dissolved(dissolve_threshold(page, seed)).packed() : color;
    }

    // --- [STEPS]

    auto closed(thread Pixel_progress& at) const -> void {
        const device vector_level& level = region.levels[at.open];
        const auto joined = [&] {
            const Held_level top = held[at.depth];
            const Held_level below = held[at.depth - 1U];
            const auto composited = [&] {
                const float share = level.opacity * top.mask;
                const float shape = (level.flags & vector_level_flags_shaped) != 0 ? top.shape * share : top.shape;
                const auto mode = static_cast<shading_blend_mode>(level.blend_mode);
                return under(below, flagged(level.parent, vector_level_flags_knockout), mode, dissolved(mode, share * top.own(), level.id), shape);
            };
            held[at.depth - 1U] =
                (level.flags & vector_level_flags_mask) != 0 ? below.masked(mask_value(level, region.drawing.values(), region.outlines.window.encoding, float4(top.color))) : composited();
            at.depth -= 1U;
        };
        (level.flags & vector_level_flags_held) != 0 ? joined() : void();
        at.open = level.parent;
    }

    auto opened(thread Pixel_progress& at, const uint target) const -> void {
        const uint child = fold(
            Steps<vector_nesting_limit>(),
            target,
            [&](const uint, const uint level) { return uint(region.levels[level].parent); },
            [&](const uint level) { return region.levels[level].parent != at.open; });
        const device vector_level& level = region.levels[child];
        const Shape_tile clip = region.clip_of(child);
        const auto passes = [&] { return share_inside(clip.row, region.drawing.items()[region.placed[level.clip].item].fill_rule, false, at.region) > 0.0F; };
        const bool shown = clip.met() && (clip.row == vector_none || passes());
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
        const vector_reference reference = region.references[region.list.first + at.reference];
        const device vector_placed& shape = region.placed[reference.placed];
        const device vector_item& item = region.drawing.items()[shape.item];
        const auto mode = static_cast<shading_blend_mode>(item.blend_mode);
        const float share = share_inside(reference.tile, item.fill_rule, at.reference + 1U >= region.list.linear, at.region);
        const auto laid = [&] {
            const Held_level below = held[at.depth];
            held[at.depth] = under(below, flagged(at.open, vector_level_flags_knockout), mode, share * dissolved(mode, ink(shape, item), item.id), share, item.overprint);
            at.top = share < 0.5F || flagged(at.open, vector_level_flags_unseen) ? at.top : uint(item.id);
        };
        share > 0.0F && !at.region.divided ? laid() : void();
        at.reference += 1U;
    }

    auto restarted(thread Pixel_progress& at, const float4 page) const -> void {
        at.reference = 0U;
        at.open = vector_none;
        at.hidden = vector_none;
        at.depth = 0U;
        at.top = 0U;
        held[0] = Held_level::on(page, 1.0F);
    }

    auto gathered(thread Pixel_progress& at, const float4 page) const -> void {
        const thread Pixel_region& seen = at.region;
        const bool sampled = seen.sample != vector_none;
        const bool last = sampled ? seen.taken + 1U >= region.outlines.window.regions : seen.edge == vector_none || seen.blended || seen.taken > 0U;
        const float exact = seen.edge == vector_none || seen.blended ? 1.0F : seen.taken == 0U ? seen.area : 1.0F - seen.area;
        const float weight = !sampled ? exact : last ? seen.left.area() : seen.own.area();
        const Pixel_samples left = seen.left.without(seen.own);
        const Held_level drawn = held[0];
        at.color = packed_float4(float4(at.color) + weight * float4(drawn.color));
        at.shape += weight * drawn.shape;
        at.identity = weight > at.widest ? at.top : at.identity;
        at.widest = metal::max(at.widest, weight);
        at.finished = last || (sampled && !left.any());
        at.region.taken += 1U;
        sampled && !at.finished ? void(at.region = Pixel_region::around(left, seen.taken)) : void();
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
        leaves ? closed(at) : skips ? void(at.reference += 1U) : target != at.open ? opened(at, target) : at.reference < region.list.count ? painted(at) : gathered(at, page);
        at.region.divided ? divided() : void();
    }

    auto operator()(thread Pixel_progress& at, const float4 page) const -> void {
        fold(Steps<vector_composite_steps>(), 0U, [&](const uint, const uint) { return (stepped(at, page), 0U); }, [&](const uint) { return !at.finished; });
    }
};

struct Tile_vertex {
    float4 position [[position]];
    uint tile [[flat]];
};

struct Picture_results {
    metal::texture2d<float, metal::access::write> color [[texture(0), function_constant(draws_color)]];
    metal::texture2d<float, metal::access::write> coverage [[texture(1), function_constant(draws_coverage)]];
    metal::texture2d<uint, metal::access::write> identity [[texture(2), function_constant(draws_identity)]];

    template <typename Texture, typename Value>
    static auto written(const Texture result, const uint2 at, const Value value) -> void {
        metal::all(at < uint2(result.get_width(), result.get_height())) ? result.write(value, at) : void();
    }

    auto write(constant vector_window& window, const uint2 pixel, const thread Pixel_progress& drawn) const -> void {
        const uint2 at = pixel - uint2(window.first[0], window.first[1]) + uint2(window.place[0], window.place[1]);
        draws_color ? written(color, at, float4(drawn.color)) : void();
        draws_coverage ? written(coverage, at, float4(drawn.shape)) : void();
        draws_identity ? written(identity, at, uint4(drawn.identity)) : void();
    }
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Levels>
[[gnu::always_inline]] auto compositor(const uint2 pixel, const Levels held) -> Pixel_compositor<Levels> {
    constant vector_window& window = *drawn_window;
    const uint2 tile = pixel / vector_tile_side;
    return {
        {levels, placed_shapes, strips, references, {drawing_bytes}, {window, tiles, segments, areas}, lists[tile_index(window, tile)], tile},
        batches,
        {ramp_stops, mesh_points, mesh_boxes, color_sites},
        pixel,
        held
    };
}

auto window_pixel(const float2 position) -> uint2 { return uint2(position) - uint2(drawn_window->place[0], drawn_window->place[1]) + uint2(drawn_window->first[0], drawn_window->first[1]); }

template <uint Depth>
[[gnu::always_inline]] auto composited(const uint2 pixel, const float4 page, const uint rounds = 1U) -> Pixel_progress {
    metal::array<Held_level, Depth + 1U> held;
    held[0] = Held_level::on(page, 1.0F);
    Pixel_progress progress = Pixel_progress::start();
    const auto compose = compositor<thread Held_level*>(pixel, &held[0]);
    fold(Steps<composite_rounds>(rounds), 0U, [&](const uint, const uint) { return (compose(progress, page), 0U); }, [&](const uint) { return !progress.finished; });
    return progress;
}

[[gnu::always_inline]] auto continued(constant vector_deep_request& request, device Pixel_progress& saved, device Held_level* const held, const uint2 pixel, const float4 page) -> Pixel_progress {
    const bool begins = request.round == 0U;
    begins ? void(held[0] = Held_level::on(page, 1.0F)) : void();
    Pixel_progress progress = begins ? Pixel_progress::start() : Pixel_progress(saved);
    compositor<device Held_level*>(pixel, held)(progress, page);
    saved = progress;
    return progress;
}

template <typename Write>
auto composite_deep(const device uint* const deep, device Pixel_progress* const saved, device Held_level* const held, constant vector_deep_request& request, const float4 page, const Write write)
    -> void {
    constant vector_window& window = *drawn_window;
    const uint2 position = grid_position();
    const uint tile = deep[request.first + position.y];
    const uint across = window_grid(window).x;
    const uint2 pixel = uint2(tile % across, tile / across) * vector_tile_side + uint2(position.x % vector_tile_side, position.x / vector_tile_side);
    const size_t index = size_t(position.y) * vector_tile_pixels + position.x;
    const auto drawn = [&] {
        const Pixel_progress progress = continued(request, saved[index], held + index * request.held, pixel, page);
        progress.finished ? write(pixel, index, progress) : void();
    };
    const bool unfinished = request.round == 0U || !saved[index].finished;
    window_drawn(window, pixel) && unfinished ? drawn() : void();
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [COMPOSITING]

[[kernel]] void vector_composite(const Picture_results results) {
    constant vector_window& window = *drawn_window;
    const uint2 pixel = uint2(window.first[0], window.first[1]) + grid_position();
    const auto drawn = [&] { results.write(window, pixel, composited<vector_held_levels>(pixel, float4(window.background))); };
    window_drawn(window, pixel) && lists[tile_index(window, pixel / vector_tile_side)].deep == vector_none ? drawn() : void();
}

[[kernel]] void vector_composite_deep(const Picture_results results,
    const device uint* const deep [[buffer(15)]],
    device Pixel_progress* const saved [[buffer(16)]],
    device Held_level* const held [[buffer(17)]],
    constant vector_deep_request& request [[buffer(18)]]) {
    composite_deep(
        deep, saved, held, request, float4(drawn_window->background), [&](const uint2 pixel, const size_t, const thread Pixel_progress& progress) { results.write(*drawn_window, pixel, progress); });
}

[[kernel]] void vector_layer(const device uint* const deep [[buffer(15)]],
    device Pixel_progress* const saved [[buffer(16)]],
    device Held_level* const held [[buffer(17)]],
    constant vector_deep_request& request [[buffer(18)]],
    device packed_float4* const layer [[buffer(19)]]) {
    composite_deep(deep, saved, held, request, float4(0.0F), [&](const uint2, const size_t index, const thread Pixel_progress& progress) {
        layer[size_t(request.first) * vector_tile_pixels + index] = progress.color;
    });
}

// --- [BLENDING]

[[vertex]] auto vector_tile_vertex(
    const uint corner [[vertex_id]], const uint instance [[instance_id]], const device uint* const deep [[buffer(15)]], constant vector_deep_request& request [[buffer(16)]]) -> Tile_vertex {
    constant vector_window& window = *drawn_window;
    const bool listed = request.held != 0U;
    const uint tile = listed ? deep[request.first + instance] : instance;
    const uint across = window_grid(window).x;
    const bool drawn = lists[tile].count > 0U && (listed || lists[tile].deep == vector_none);
    const uint2 at = uint2(tile % across, tile / across) + uint(drawn) * ((uint2(corner) >> uint2(0U, 1U)) & 1U);
    const uint2 first(window.first[0], window.first[1]);
    const uint2 pixel = uint2(window.place[0], window.place[1]) + metal::clamp(at * vector_tile_side, first, first + uint2(window.drawn[0], window.drawn[1])) - first;
    return {float4(metal::fma(float2(pixel) / float2(request.page), float2(2.0F, -2.0F), float2(-1.0F, 1.0F)), 0.0F, 1.0F), tile};
}

[[fragment]] auto vector_tile_fragment(const Tile_vertex in [[stage_in]], const float4 backdrop [[color(0)]]) -> float4 {
    return float4(composited<vector_held_levels>(window_pixel(in.position.xy), backdrop).color);
}

[[fragment]] auto vector_deep_tile_fragment(const Tile_vertex in [[stage_in]], const float4 backdrop [[color(0)]], constant vector_deep_request& request [[buffer(16)]]) -> float4 {
    return float4(composited<vector_nesting_limit>(window_pixel(in.position.xy), backdrop, request.round).color);
}

[[fragment]] auto vector_layer_fragment(const Tile_vertex in [[stage_in]], const float4 backdrop [[color(0)]], const device packed_float4* const layer [[buffer(15)]]) -> float4 {
    const uint2 within = window_pixel(in.position.xy) % vector_tile_side;
    return source_over(backdrop, float4(layer[size_t(lists[in.tile].deep) * vector_tile_pixels + within.y * vector_tile_side + within.x]));
}
