#include <metal_stdlib>

#include "compositing.hpp"
#include "coverage.hpp"
#include "drawings.h"
#include "drawings.hpp"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "paints.h"
#include "paths.h"
#include "tiles.hpp"

// --- [VALUES] --------------------------------------------------------------------------

constant bool draws_color [[function_constant(vector_result_constant_color)]];
constant bool draws_coverage [[function_constant(vector_result_constant_coverage)]];
constant bool draws_identity [[function_constant(vector_result_constant_identity)]];

// --- [RESOURCES] -----------------------------------------------------------------------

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
constant vector_window* constant drawn_window [[buffer(12)]];
constant vector_batch* constant batches [[buffer(13)]];

// --- [TYPES] ---------------------------------------------------------------------------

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
        const uint2 at = pixel + uint2(window.place[0], window.place[1]);
        draws_color ? written(color, at, float4(drawn.color)) : void();
        draws_coverage ? written(coverage, at, float4(drawn.shape)) : void();
        draws_identity ? written(identity, at, uint4(drawn.identity)) : void();
    }
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto window_rows() -> Window_rows {
    return {*drawn_window, batches, {drawing_bytes}, levels, placed_shapes, strips, references, {ramp_stops, mesh_points, mesh_boxes}, {*drawn_window, tiles, segments, areas}};
}

auto composited(const uint tile, const uint2 pixel, const float4 page) -> Pixel_progress {
    metal::array<Held_level, vector_held_levels + 1U> held;
    held[0] = Held_level::on(page, 1.0F);
    Pixel_progress progress = Pixel_progress::start();
    const Pixel_compositor<thread Held_level*> compositor{window_rows(), lists[tile], pixel, &held[0]};
    compositor(progress, page);
    return progress;
}

auto continued(constant vector_deep_request& request, device Pixel_progress& saved, device Held_level* const held, const uint tile, const uint2 pixel, const float4 page) -> Pixel_progress {
    const bool begins = request.round == 0U;
    begins ? void(held[0] = Held_level::on(page, 1.0F)) : void();
    Pixel_progress progress = begins ? Pixel_progress::start() : Pixel_progress(saved);
    const Pixel_compositor<device Held_level*> compositor{window_rows(), lists[tile], pixel, held};
    compositor(progress, page);
    saved = progress;
    return progress;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void vector_composite(const Picture_results results) {
    constant vector_window& window = *drawn_window;
    const uint2 pixel = grid_position();
    const uint2 tile = pixel / vector_tile_side;
    const uint at = tile.y * window_grid(window).x + tile.x;
    const auto drawn = [&] { results.write(window, pixel, composited(at, pixel, float4(window.background))); };
    metal::all(pixel < uint2(window.extent[0], window.extent[1])) && lists[at].deep == vector_none ? drawn() : void();
}

[[kernel]] void vector_composite_deep(const Picture_results results,
    const device uint* const deep [[buffer(14)]],
    device Pixel_progress* const saved [[buffer(15)]],
    device Held_level* const held [[buffer(16)]],
    constant vector_deep_request& request [[buffer(17)]]) {
    constant vector_window& window = *drawn_window;
    const uint2 position = grid_position();
    const uint tile = deep[request.first + position.y];
    const uint across = window_grid(window).x;
    const uint2 pixel = uint2(tile % across, tile / across) * vector_tile_side + uint2(position.x % vector_tile_side, position.x / vector_tile_side);
    const size_t index = size_t(position.y) * vector_tile_pixels + position.x;
    const auto drawn = [&] {
        const Pixel_progress progress = continued(request, saved[index], held + index * request.held, tile, pixel, float4(window.background));
        progress.finished ? results.write(window, pixel, progress) : void();
    };
    const bool unfinished = request.round == 0U || !saved[index].finished;
    metal::all(pixel < uint2(window.extent[0], window.extent[1])) && unfinished ? drawn() : void();
}

// --- [BLENDING]

[[vertex]] auto vector_tile_vertex(
    const uint corner [[vertex_id]], const uint instance [[instance_id]], const device uint* const deep [[buffer(14)]], constant vector_deep_request& request [[buffer(17)]]) -> Tile_vertex {
    constant vector_window& window = *drawn_window;
    const bool listed = request.held != 0U;
    const uint tile = listed ? deep[request.first + instance] : instance;
    const uint across = window_grid(window).x;
    const bool drawn = lists[tile].count > 0U && (listed || lists[tile].deep == vector_none);
    const uint2 at = uint2(tile % across, tile / across) + uint(drawn) * ((uint2(corner) >> uint2(0U, 1U)) & 1U);
    const uint2 pixel = uint2(window.place[0], window.place[1]) + metal::min(at * vector_tile_side, uint2(window.extent[0], window.extent[1]));
    return {float4(metal::fma(float2(pixel) / float2(request.page), float2(2.0F, -2.0F), float2(-1.0F, 1.0F)), 0.0F, 1.0F), tile};
}

[[fragment]] auto vector_tile_fragment(const Tile_vertex in [[stage_in]], const float4 backdrop [[color(0)]]) -> float4 {
    const uint2 pixel = uint2(in.position.xy) - uint2(drawn_window->place[0], drawn_window->place[1]);
    return float4(composited(in.tile, pixel, backdrop).color);
}

[[fragment]] auto vector_deep_tile_fragment(const Tile_vertex in [[stage_in]],
    const float4 backdrop [[color(0)]],
    device Pixel_progress* const saved [[buffer(15), raster_order_group(0)]],
    device Held_level* const held [[buffer(16), raster_order_group(0)]],
    constant vector_deep_request& request [[buffer(17)]]) -> float4 {
    const uint2 pixel = uint2(in.position.xy) - uint2(drawn_window->place[0], drawn_window->place[1]);
    const uint2 within = pixel % vector_tile_side;
    const size_t index = size_t(lists[in.tile].deep - request.first) * vector_tile_pixels + within.y * vector_tile_side + within.x;
    const auto drawn = [&] {
        const Pixel_progress progress = continued(request, saved[index], held + index * request.held, in.tile, pixel, backdrop);
        return progress.finished ? float4(progress.color) : backdrop;
    };
    return request.round == 0U || !saved[index].finished ? drawn() : backdrop;
}
