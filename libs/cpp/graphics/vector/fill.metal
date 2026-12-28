#include <metal_stdlib>

#include "coverage.h"
#include "drawings.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "paints.h"
#include "paths.h"
#include "tiles.h"
#include "windows.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Vector_quad_vertex_out {
    float4 position [[position]];
    uint shape [[flat]];
};

namespace {

[[gnu::noinline]] auto paint_over(const Blending_mode_code mode, const float4 backdrop, const float4 source) -> float4 {
    return composite(signal_blending(mode), pixel_alpha_composition_mode_code_src_over, backdrop, packed_layer(source), 1.0F);
}

struct Mask_product {
    float opacity;
    float area;
    uint partial;
    uint next;
    Pixel_samples samples;

    static auto start(const uint first) -> Mask_product { return {1.0F, 1.0F, 0U, first, Pixel_samples::whole()}; }

    static auto read(const device vector_mask_cursor& held) -> Mask_product { return {held.opacity, held.area, held.partial, held.next, Pixel_samples::read(held.rows)}; }

    auto write(device vector_mask_cursor& held) const -> void {
        held.opacity = opacity;
        held.area = area;
        held.partial = partial;
        held.next = next;
        each(Steps<Pixel_samples::height>(), [&](const uint row) { held.rows[row] = samples.rows[row / 4U][row % 4U]; });
    }
};

template <uint Masks, bool Meshes>
struct Vector_layers {
    Shape_outlines outlines;
    const device vector_paint* paints;
    const device vector_ramp_stop* stops;
    const device vector_mesh_point* mesh;
    const device packed_float4* hulls;
    metal::float3x3 unprojected;

    [[gnu::noinline]] auto ink(const uint shape, const uint2 pixel) const -> float4 {
        constant vector_view& view = outlines.view;
        const uint paint = outlines.shapes[shape].paint;
        const vector_placement placement = outlines.placements[shape];
        const device uint* const cached = placement.mesh.rounds > 0U ? outlines.areas + mesh_offset(view, placement, pixel) : nullptr;
        const metal::float3x3 scene = unprojected;
        return paint == vector_none ? float4(1.0F) : paint_color<Meshes>(paints[paint], stops, mesh, hulls, view.encoding, view.dither, shading::sample_position(pixel), scene, cached);
    }

    [[gnu::noinline]] auto masked(const thread Mask_product& start, const uint stop, const uint2 pixel) const -> Mask_product {
        return fold(
            Steps<Masks>(),
            start,
            [&](const uint, const thread Mask_product& held) {
                const vector_tile_reference at = outlines.reference(held.next, pixel);
                const vector_tile_range shown = outlines.placements[held.next].shown;
                const float area = metal::all(pixel / outlines.view.tile_size - shown.first < shown.extent) ? outlines.area(at, pixel) : 0.0F;
                const float opacity = area > 0.0F ? held.opacity * ink(held.next, pixel).a : 0.0F;
                const bool partial = area > 0.0F && area < 1.0F;
                const Pixel_samples covered = partial && opacity > 0.0F ? held.samples.shared(outlines.samples(at, pixel)) : held.samples;
                const uint cuts = held.partial + uint(partial);
                return Mask_product{cuts > 1U && !covered.any() ? 0.0F : opacity, held.area * area, cuts, outlines.shapes[held.next].mask, covered};
            },
            [&](const thread Mask_product& held) { return held.next != stop && held.next < outlines.view.shape_count && held.opacity > 0.0F; });
    }

    auto footprint(const vector_tile_reference own, const uint2 pixel) const -> float2 {
        const uint cover = outlines.shapes[own.shape].over;
        return float2(outlines.area(own, pixel), cover != vector_none ? outlines.area(outlines.reference(cover, pixel), pixel) : 0.0F);
    }

    auto coverage(const vector_tile_reference own, const uint2 pixel, const float2 area, const thread Mask_product& mask, const thread Mask_product& upper) const -> float4 {
        const float body = area.x;
        const float top = upper.opacity > 0.0F ? area.y : 0.0F;
        const uint lower_cuts = uint(body > 0.0F && body < 1.0F);
        const uint upper_cuts = top > 0.0F ? upper.partial + uint(top < 1.0F) : 0U;
        const float3 analytic = mask.area * float3(body, top * upper.area, body * top * upper.area);
        const auto joint = [&] {
            const auto inside = [&](const uint shape, const float amount) {
                return amount <= 0.0F ? Pixel_samples{} : amount >= 1.0F ? mask.samples : mask.samples.shared(outlines.samples(outlines.reference(shape, pixel), pixel));
            };
            const Pixel_samples lower = inside(own.shape, body);
            const Pixel_samples line = inside(outlines.shapes[own.shape].over, top).shared(upper.samples);
            const float visible = mask.partial > 1U ? mask.samples.area() : mask.area;
            const float below = mask.partial + lower_cuts > 1U ? metal::min(visible, lower.area()) : analytic.x;
            const float above = mask.partial + upper_cuts > 1U ? metal::min(visible, line.area()) : analytic.y;
            const float overlap = metal::clamp(lower.shared(line).area(), metal::max(0.0F, below + above - visible), metal::min(below, above));
            return float3(below, above, overlap);
        };
        const float3 shares = mask.partial + lower_cuts + upper_cuts > 1U ? joint() : analytic;
        return float4(mask.opacity * shares, upper.opacity);
    }

    auto first(const uint shape) const -> Mask_product { return Mask_product::start(shape == vector_none ? uint(vector_none) : outlines.shapes[shape].mask); }

    [[gnu::noinline]] auto operator()(const float4 backdrop, const vector_tile_reference own, const uint2 pixel) const -> float4 {
        const uint cover = outlines.shapes[own.shape].over;
        const vector_placement placement = outlines.placements[own.shape];
        const auto prepared = [&] {
            const size_t offset = layer_offset(outlines.view, placement.shown, placement.masks.first, pixel);
            return layer_value(outlines.areas + offset);
        };
        const auto measured = [&] {
            const float2 area = footprint(own, pixel);
            if constexpr (Masks == 0U) {
                const Mask_product whole = Mask_product::start(vector_none);
                return coverage(own, pixel, area, whole, whole);
            } else {
                const auto visible = [&] {
                    const Mask_product mask = masked(first(own.shape), vector_none, pixel);
                    const Mask_product upper = mask.opacity > 0.0F && area.y > 0.0F ? masked(first(cover), placement.shared_mask, pixel) : Mask_product::start(vector_none);
                    return mask.opacity > 0.0F ? coverage(own, pixel, area, mask, upper) : float4(0.0F);
                };
                return metal::any(area > 0.0F) ? visible() : float4(0.0F);
            }
        };
        const float4 areas = placement.masks.rounds > 0U ? prepared() : measured();
        const auto painted = [&] {
            struct Mixture {
                float4 lower;
                float4 source;
                float4 color;
            };
            const auto mode = [&](const uint shape) { return static_cast<Blending_mode_code>(outlines.shapes[shape].blend_mode); };
            const bool dissolve = mode(own.shape) == blending_mode_code_dissolve;
            const float4 under = dissolve ? float4(0.0F) : backdrop;
            const uint parts = areas.z > 0.0F ? 3U : areas.y > 0.0F ? 2U : 1U;
            const auto composite_part = [&](const uint part, const thread Mixture& held) {
                const bool body = part == 0U;
                const bool overlap = part == 2U;
                const uint shape = body ? own.shape : cover;
                const float share = body ? areas.x : overlap ? areas.z : areas.y - areas.z;
                const float4 base = overlap ? held.lower : under;
                const float4 source = overlap ? held.source : body && areas.x <= 0.0F ? float4(0.0F) : (body ? 1.0F : areas.w) * ink(shape, pixel);
                const float4 over = share > 0.0F ? paint_over(mode(shape), base, source) : base;
                return Mixture{body ? over : held.lower, source, held.color + (over - base) * share};
            };
            const float4 mixed = fold(Steps<3U>(parts), Mixture{under, float4(0.0F), under}, composite_part).color;
            return dissolve ? source_over(backdrop, packed_layer(mixed).dissolved(dissolve_threshold(pixel, own.shape)).packed()) : mixed;
        };
        return areas.x > 0.0F || areas.y > 0.0F ? painted() : backdrop;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <uint Masks, bool Meshes>
auto vector_layers(constant vector_view& view,
    const device vector_shape* const shapes,
    const device vector_placement* const placements,
    const device vector_tile* const tiles,
    const device vector_segment* const segments,
    const device vector_paint* const paints,
    const device vector_ramp_stop* const stops,
    const device vector_mesh_point* const mesh,
    const device packed_float4* const hulls,
    const device uint* const areas) -> Vector_layers<Masks, Meshes> {
    return {Shape_outlines{view, shapes, placements, tiles, segments, areas}, paints, stops, mesh, hulls, scene_projection(view)};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] auto vector_quad_vertex(const uint vertex_id [[vertex_id]],
    const uint instance [[instance_id]],
    constant vector_view& view [[buffer(0)]],
    const device vector_shape* const shapes [[buffer(1)]],
    const device vector_placement* const placements [[buffer(2)]]) -> Vector_quad_vertex_out {
    const vector_tile_range shown = placements[instance].shown;
    const uint2 corner = shown.first + uint(shapes[instance].drawn != 0U) * shown.extent * ((uint2(vertex_id) >> uint2(0U, 1U)) & 1U);
    const float2 extent(view.width, view.height);
    const float2 at = metal::min(float2(corner * view.tile_size), extent);
    return {float4(metal::fma(at / extent, float2(2.0F, -2.0F), float2(-1.0F, 1.0F)), 0.0F, 1.0F), instance};
}

[[fragment]] auto vector_resolve_fragment(const Vector_quad_vertex_out in [[stage_in]],
    const float4 backdrop [[color(0)]],
    constant vector_view& view [[buffer(0)]],
    const device vector_shape* const shapes [[buffer(1)]],
    const device vector_placement* const placements [[buffer(2)]],
    const device vector_tile* const tiles [[buffer(3)]],
    const device vector_segment* const segments [[buffer(4)]],
    const device vector_paint* const paints [[buffer(7)]],
    const device vector_ramp_stop* const stops [[buffer(8)]],
    const device vector_mesh_point* const mesh [[buffer(9)]],
    const device packed_float4* const hulls [[buffer(10)]],
    const device uint* const areas [[buffer(11)]]) -> float4 {
    const uint2 pixel = uint2(in.position.xy);
    const auto layers = vector_layers<vector_mask_window, true>(view, shapes, placements, tiles, segments, paints, stops, mesh, hulls, areas);
    return layers(backdrop, layers.outlines.reference(in.shape, pixel), pixel);
}

[[kernel]] void vector_dense_areas(constant vector_view& view [[buffer(0)]],
    const device vector_shape* const shapes [[buffer(1)]],
    const device vector_placement* const placements [[buffer(2)]],
    const device vector_tile* const tiles [[buffer(3)]],
    const device vector_segment* const segments [[buffer(4)]],
    const device vector_tile_reference* const dense [[buffer(5)]],
    device uint* const areas [[buffer(6)]],
    device int* const checkpoints [[buffer(7)]],
    constant vector_dense_request& request [[buffer(8)]]) {
    const uint3 position = grid_index();
    const bool partitioned = request.tail != 0U;
    const vector_tile_reference own = dense[partitioned ? request.tail - 1U - position.y : position.y];
    const vector_placement placement = placements[own.shape];
    const uint within = own.tile - placement.first_tile;
    const uint2 tile = placement.outline.first + uint2(within % placement.outline.extent.x, within / placement.outline.extent.x);
    const uint2 pixel = tile * view.tile_size + uint2(position.x % view.tile_size, position.x / view.tile_size);
    const Shape_outlines outlines{view, shapes, placements, tiles, segments, areas};
    const vector_tile held = tiles[own.tile];
    const vector_fill_rule rule = shapes[own.shape].fill_rule;
    device uint* const destination = areas + outlines.stored(held, pixel);
    const auto regular = [&] { *destination = as_type<uint>(outlines.exact_area<vector_dense_window>(held, rule, pixel)); };
    const auto sampled = [&] {
        const uint first = request.chunk * vector_dense_segments;
        const auto computed = [&] {
            const bool last = held.count - first <= vector_dense_segments;
            const Pixel_winding before = first == 0U ? Pixel_winding::initial(held.backdrop) : Pixel_winding::read(destination);
            const Pixel_winding sum = outlines.winding<vector_dense_segments>(held, float2(pixel), before, first);
            const int least = int(metal::floor(sum.mean));
            const size_t texel = size_t(position.y) * view.tile_size * view.tile_size + position.x;
            const uint2 samples = fold(Steps<vector_sample_rows>(), uint2(0U), [&](const uint row, const uint2 prior) {
                device int* const changes = partitioned ? checkpoints + (texel * vector_sample_rows + row) * vector_sample_columns : checkpoints;
                const uint2 seen = outlines.sample_chunk(held, rule, float2(pixel), row, first, least, changes);
                last ? void(destination[row + 1U] = seen.x) : void();
                return prior + uint2(metal::popcount(seen.x), seen.y);
            });
            const bool exact = rule == vector_fill_rule_disjoint || sum.divided_once() || samples.y == 0U;
            const float area = exact ? sum.area(rule) : float(samples.x) / float(vector_sample_rows * vector_sample_columns);
            last ? void(*destination = as_type<uint>(area)) : sum.write(destination);
        };
        first < held.count ? computed() : void();
    };
    held.count > vector_dense_window ? sampled() : regular();
}

[[kernel]] void vector_layer_masks(constant vector_view& view [[buffer(0)]],
    const device vector_shape* const shapes [[buffer(1)]],
    const device vector_placement* const placements [[buffer(2)]],
    const device vector_tile* const tiles [[buffer(3)]],
    const device vector_segment* const segments [[buffer(4)]],
    device vector_mask_cursor* const progress [[buffer(5)]],
    constant vector_layer_request& request [[buffer(6)]],
    const device vector_paint* const paints [[buffer(7)]],
    const device vector_ramp_stop* const stops [[buffer(8)]],
    const device vector_mesh_point* const mesh [[buffer(9)]],
    const device packed_float4* const hulls [[buffer(10)]],
    device uint* const areas [[buffer(11)]]) {
    const uint2 at = grid_position();
    const uint2 pixel = request.origin + at;
    const vector_placement placement = placements[request.shape];
    const auto layers = vector_layers<vector_mask_window, true>(view, shapes, placements, tiles, segments, paints, stops, mesh, hulls, areas);
    const vector_tile_reference own = layers.outlines.reference(request.shape, pixel);
    const size_t offset = layer_offset(view, placement.shown, placement.masks.first, pixel);
    device uint* const result = areas + offset;
    const float2 area = request.round == 0U ? layers.footprint(own, pixel) : layer_value(result).xy;
    device vector_mask_cursor* const cursors = progress + vector_layer_paints * (size_t(at.y) * request.extent.x + at.x);
    const auto chain = [&](const uint slot, const uint shape, const uint stop) {
        const Mask_product prior = request.round == 0U ? layers.first(shape) : Mask_product::read(cursors[slot]);
        return layers.masked(prior, stop, pixel);
    };
    const auto intersected = [&] {
        const Mask_product mask = chain(0U, request.shape, vector_none);
        const Mask_product upper = mask.opacity > 0.0F && area.y > 0.0F ? chain(1U, shapes[request.shape].over, placement.shared_mask) : Mask_product::start(vector_none);
        const auto continued = [&] {
            mask.write(cursors[0]);
            upper.write(cursors[1]);
            return float4(area, 0.0F, 0.0F);
        };
        return mask.opacity <= 0.0F ? float4(0.0F) : request.round + 1U == placement.masks.rounds ? layers.coverage(own, pixel, area, mask, upper) : continued();
    };
    write_layer(result, metal::any(area > 0.0F) ? intersected() : float4(0.0F));
}

template <vector_resolve_kind Kind>
[[kernel]] void vector_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant vector_view& view [[buffer(0)]],
    const device vector_shape* const shapes [[buffer(1)]],
    const device vector_placement* const placements [[buffer(2)]],
    const device vector_tile* const tiles [[buffer(3)]],
    const device vector_segment* const segments [[buffer(4)]],
    const device vector_tile_bin* const bins [[buffer(5)]],
    const device vector_tile_reference* const references [[buffer(6)]],
    const device vector_paint* const paints [[buffer(7)]],
    const device vector_ramp_stop* const stops [[buffer(8)]],
    const device vector_mesh_point* const mesh [[buffer(9)]],
    const device packed_float4* const hulls [[buffer(10)]],
    const device uint* const areas [[buffer(11)]],
    device float4* const colors [[buffer(12)]],
    constant vector_resolve_request& request [[buffer(13)]]) {
    const uint2 pixel = grid_position();
    const float4 background = premultiply(float4(view.background));
    const bool inside = metal::all(pixel < uint2(view.width, view.height));
    const auto resolved = [&] {
        const auto layers = vector_layers<vector_resolve_masks(Kind), Kind == vector_resolve_kind_nested>(view, shapes, placements, tiles, segments, paints, stops, mesh, hulls, areas);
        const uint2 tile = pixel / view.tile_size;
        const vector_tile_bin bin = bins[size_t(tile.y) * vector_tile_grid(view).x + tile.x];
        const size_t index = size_t(pixel.y) * view.width + pixel.x;
        const float4 before = request.first == 0U ? background : colors[index];
        const float4 drawn = fold(Steps<vector_resolve_layers(Kind)>(metal::subsat(metal::min(bin.count, view.shape_count), request.first)), before, [&](const uint slot, const float4 backdrop) {
            return layers(backdrop, references[bin.offset + request.first + slot], pixel);
        });
        request.last == 0U ? void(colors[index] = drawn) : void();
        return drawn;
    };
    const float4 color = inside ? resolved() : background;
    request.last != 0U && metal::all(pixel < uint2(output.get_width(), output.get_height())) ? output.write(color, pixel) : void();
}

#define INSTANTIATE_RESOLVE(name, kind) \
    template [[host_name(name)]] [[kernel]] void vector_resolve<kind>(metal::texture2d<float, metal::access::write>, \
        constant vector_view&, \
        const device vector_shape*, \
        const device vector_placement*, \
        const device vector_tile*, \
        const device vector_segment*, \
        const device vector_tile_bin*, \
        const device vector_tile_reference*, \
        const device vector_paint*, \
        const device vector_ramp_stop*, \
        const device vector_mesh_point*, \
        const device packed_float4*, \
        const device uint*, \
        device float4*, \
        constant vector_resolve_request&)

INSTANTIATE_RESOLVE("vector_resolve_plain", vector_resolve_kind_plain);
INSTANTIATE_RESOLVE("vector_resolve_masked", vector_resolve_kind_masked);
INSTANTIATE_RESOLVE("vector_resolve_nested", vector_resolve_kind_nested);
