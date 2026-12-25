#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/grid.h"
#include "graphics/vector/coverage.h"
#include "graphics/vector/paints.h"
#include "graphics/vector/paths.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Vector_quad_vertex_out {
    float4 position [[position]];
    uint shape [[flat]];
};

namespace {

struct Layer_areas {
    float body;
    float over;
    float shared;
};

struct Mask_product {
    float opacity;
    float area;
    uint partial;
};

template <uint Masks, bool Meshes>
struct Vector_layers {
    static constexpr constant uint mesh_masks = 4U;

    Shape_outlines outlines;
    const device vector_paint* paints;
    const device vector_ramp_stop* stops;
    const device vector_mesh_point* mesh;
    const device packed_float4* hulls;
    metal::float3x3 unprojected;

    template <bool Meshed = Meshes>
    auto ink(const uint shape, const uint2 pixel) const -> float4 {
        constant vector_view& view = outlines.view;
        const uint paint = outlines.shapes[shape].paint;
        const auto scene = [&](const float2 at) {
            const float3 scaled = unprojected * float3(at, 1.0F);
            return scaled.xy / scaled.z;
        };
        return paint == vector_none ? float4(1.0F) : paint_color<Meshed>(paints[paint], stops, mesh, hulls, view.encoding, view.dither, shading::sample_position(pixel), scene);
    }

    auto meshed(const uint shape) const -> bool { return outlines.shapes[shape].paint != vector_none && paints[outlines.shapes[shape].paint].kind == vector_paint_kind_mesh; }

    template <typename State, typename Step, typename... Continue>
    [[gnu::always_inline]] auto over_masks(const uint shape, const State state, const Step step, const Continue... continuing) const -> State {
        struct Link {
            State state;
            uint shape;
            uint mask;
        };

        if constexpr (Masks == 0U) {
            return state;
        } else {
            const device vector_shape* const shapes = outlines.shapes;
            return fold(
                Steps<Masks>(),
                Link{state, shape, shapes[shape].mask},
                [&](const uint, const Link held) { return Link{step(held.mask, held.state), held.mask, shapes[held.mask].mask}; },
                [&](const Link held) { return held.mask < held.shape && (... && continuing(held.state)); })
                .state;
        }
    }

    auto mesh_opacity(const uint shape, const uint2 pixel) const -> float {
        struct Found {
            uint mask;
            uint passed;
        };

        const auto nth = [&](const uint wanted) {
            return over_masks(
                shape,
                Found{vector_none, 0U},
                [&](const uint mask, const Found held) { return meshed(mask) ? Found{held.passed == wanted ? mask : uint(vector_none), held.passed + 1U} : held; },
                [&](const Found held) { return held.passed <= wanted; });
        };
        const auto masked = [&](const uint index, const float held) {
            const Found found = nth(index);
            return found.passed > index ? held * ink(found.mask, pixel).a : held;
        };
        return fold(Steps<mesh_masks>(), 1.0F, masked, [](const float held) { return held > 0.0F; });
    }

    auto operator()(const float4 backdrop, const vector_tile_reference own, const uint2 pixel) const -> float4 {
        const auto partly = [](const float area) { return uint(area > 0.0F && area < 1.0F); };
        const uint cover = outlines.shapes[own.shape].over;
        const bool topped = cover != vector_none;
        const vector_tile_reference above = topped ? outlines.reference(cover, pixel) : vector_tile_reference{cover, 0U};
        const float body = outlines.area(own, pixel);
        const float over = topped ? outlines.area(above, pixel) : 0.0F;
        const auto visible = [&] {
            const auto mask = over_masks(
                own.shape,
                Mask_product{1.0F, 1.0F, partly(body) + partly(over)},
                [&](const uint shape, const Mask_product held) {
                    const float area = outlines.area(outlines.reference(shape, pixel), pixel);
                    return Mask_product{area > 0.0F ? held.opacity * (meshed(shape) ? 1.0F : ink<false>(shape, pixel).a) : 0.0F, held.area * area, held.partial + partly(area)};
                },
                [](const Mask_product held) { return held.opacity > 0.0F; });
            const float opacity = mask.opacity * [&] {
                if constexpr (Meshes) {
                    return mask.opacity > 0.0F ? mesh_opacity(own.shape, pixel) : 0.0F;
                } else {
                    return 1.0F;
                }
            }();
            const auto joint = [&] {
                const auto masks =
                    over_masks(own.shape, Pixel_samples::whole(), [&](const uint shape, const Pixel_samples held) { return held.shared(outlines.samples(outlines.reference(shape, pixel), pixel)); });
                const auto lower = masks.shared(outlines.samples(own, pixel));
                const auto upper = topped ? masks.shared(outlines.samples(above, pixel)) : Pixel_samples{};
                return Layer_areas{lower.area(), upper.area(), lower.shared(upper).area()};
            };
            const Layer_areas areas = mask.partial > 1U ? joint() : Layer_areas{body * mask.area, over * mask.area, body * over * mask.area};
            const auto painted = [&] {
                const auto blending = [&](const uint shape) { return signal_blending(static_cast<Blending_mode_code>(outlines.shapes[shape].blend_mode)); };
                const bool dissolve = blending(own.shape).mode == blending_mode_code_dissolve;
                const float4 under = dissolve ? float4(0.0F) : backdrop;
                const float4 lower = areas.body > 0.0F ? blend_premultiplied(blending(own.shape), under, ink(own.shape, pixel)) : under;
                const float4 source = areas.over > 0.0F ? ink(cover, pixel) : float4(0.0F);
                const float4 line = areas.over > areas.shared ? blend_premultiplied(blending(cover), under, source) : under;
                const float4 both = areas.shared > 0.0F ? blend_premultiplied(blending(cover), lower, source) : lower;
                const float4 mixed = under + opacity * ((lower - under) * areas.body + (line - under) * (areas.over - areas.shared) + (both - lower) * areas.shared);
                return dissolve ? blend_normal_premul(backdrop, packed_layer(mixed).dissolved(dissolve_threshold(pixel, own.shape)).packed()) : mixed;
            };
            return opacity > 0.0F && (areas.body > 0.0F || areas.over > 0.0F) ? painted() : backdrop;
        };
        return body > 0.0F || over > 0.0F ? visible() : backdrop;
    }
};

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
    const device float* const areas) -> Vector_layers<Masks, Meshes> {
    const metal::float3x3 matrix = transform(view.transform);
    const metal::float3x3 adjugate = metal::transpose(metal::float3x3(metal::cross(matrix[1], matrix[2]), metal::cross(matrix[2], matrix[0]), metal::cross(matrix[0], matrix[1])));
    return {Shape_outlines{view, shapes, placements, tiles, segments, areas}, paints, stops, mesh, hulls, adjugate};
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
    const device float* const areas [[buffer(11)]]) -> float4 {
    const uint2 pixel = uint2(in.position.xy);
    const auto layers = vector_layers<uint(vector_mask_limit), true>(view, shapes, placements, tiles, segments, paints, stops, mesh, hulls, areas);
    return layers(backdrop, layers.outlines.reference(in.shape, pixel), pixel);
}

[[kernel]] void vector_dense_areas(constant vector_view& view [[buffer(0)]],
    const device vector_shape* const shapes [[buffer(1)]],
    const device vector_placement* const placements [[buffer(2)]],
    const device vector_tile* const tiles [[buffer(3)]],
    const device vector_segment* const segments [[buffer(4)]],
    const device vector_tile_reference* const dense [[buffer(5)]],
    device float* const areas [[buffer(6)]],
    constant uint& round [[buffer(7)]]) {
    const uint2 position = grid_position();
    const vector_tile_reference own = dense[position.y];
    const vector_placement placement = placements[own.shape];
    const uint within = own.tile - placement.first_tile;
    const uint2 tile = placement.outline.first + uint2(within % placement.outline.extent.x, within / placement.outline.extent.x);
    const uint2 pixel = tile * view.tile_size + uint2(position.x % view.tile_size, position.x / view.tile_size);
    const Shape_outlines outlines{view, shapes, placements, tiles, segments, areas};
    const auto drawn = [&] { areas[outlines.stored(tiles[own.tile].dense, pixel)] = outlines.dense_area(own, pixel, round); };
    round * uint(vector_dense_segments) < tiles[own.tile].count ? drawn() : void();
}

template <vector_resolve_kind Kind, uint Layers, uint Masks>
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
    const device float* const areas [[buffer(11)]],
    device float4* const colors [[buffer(12)]],
    constant vector_resolve_request& request [[buffer(13)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const float4 background = premultiply(float4(view.background));
    const bool inside = metal::all(pixel < uint2(view.width, view.height));
    const auto resolved = [&] {
        const auto layers = vector_layers<Masks, Kind == vector_resolve_kind_nested>(view, shapes, placements, tiles, segments, paints, stops, mesh, hulls, areas);
        const uint2 tile = pixel / view.tile_size;
        const vector_tile_bin bin = bins[size_t(tile.y) * vector_tile_grid(view).x + tile.x];
        device float4& stored = colors[size_t(pixel.y) * view.width + pixel.x];
        const float4 before = request.first == 0U ? background : stored;
        const float4 drawn = fold(Steps<Layers>(metal::subsat(metal::min(bin.count, view.shape_count), request.first)), before, [&](const uint slot, const float4 backdrop) {
            return layers(backdrop, references[bin.offset + request.first + slot], pixel);
        });
        request.last == 0U ? void(stored = drawn) : void();
        return drawn;
    };
    const float4 color = inside ? resolved() : background;
    request.last != 0U && metal::all(pixel < uint2(output.get_width(), output.get_height())) ? output.write(color, pixel) : void();
}

#define INSTANTIATE_RESOLVE(name, kind, layers, masks)                                                                                                                                               \
    template [[host_name(name)]] [[kernel]] void vector_resolve<kind, layers, masks>(metal::texture2d<float, metal::access::write>,                                                                  \
        constant vector_view&,                                                                                                                                                                       \
        const device vector_shape*,                                                                                                                                                                  \
        const device vector_placement*,                                                                                                                                                              \
        const device vector_tile*,                                                                                                                                                                   \
        const device vector_segment*,                                                                                                                                                                \
        const device vector_tile_bin*,                                                                                                                                                               \
        const device vector_tile_reference*,                                                                                                                                                         \
        const device vector_paint*,                                                                                                                                                                  \
        const device vector_ramp_stop*,                                                                                                                                                              \
        const device vector_mesh_point*,                                                                                                                                                             \
        const device packed_float4*,                                                                                                                                                                 \
        const device float*,                                                                                                                                                                         \
        device float4*,                                                                                                                                                                              \
        constant vector_resolve_request&,                                                                                                                                                            \
        uint2)

INSTANTIATE_RESOLVE("vector_resolve_plain", vector_resolve_kind_plain, 32U, 0U);
INSTANTIATE_RESOLVE("vector_resolve_masked", vector_resolve_kind_masked, 8U, 8U);
INSTANTIATE_RESOLVE("vector_resolve_nested", vector_resolve_kind_nested, 1U, vector_mask_limit);
