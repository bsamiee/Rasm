#import <Metal/Metal.h>
#include <magic_enum/magic_enum_flags.hpp>
#include <simd/packed.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/effects.hpp"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/projections.hpp"
#include "rhino/interactive/scene/shaders.hpp"

namespace rhino::interactive::scene {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::size_t window_margin = 3UZ;

constexpr std::size_t window_segments = inline_buffer_limit / sizeof(Stroke_point) - window_margin;

// --- [TYPES] ---------------------------------------------------------------------------

struct Stroke_path {
    std::vector<Piece> pieces;
    double distance{};
    double phase{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto append_piece(Stroke_path path, const ON_Line& line, const ON_Xform& projection, const ON_2dVector& half, std::span<const ON_PlaneEquation> planes) -> Stroke_path {
    const double length = line.Length();
    const auto point = [&](double parameter) { return equal(parameter, 0.0) ? line.from : equal(parameter, 1.0) ? line.to : line.PointAt(parameter); };
    const auto at = [&](double parameter) { return projection * ON_4dPoint{point(parameter)}; };
    const auto screen = [&half](const ON_4dPoint& clip) { return ON_2dPoint{clip.x / clip.w * half.x, clip.y / clip.w * half.y}; };
    const auto visible = [&](const ON_Interval& frustum) {
        const ON_4dPoint first = at(frustum.Min());
        const ON_4dPoint last = at(frustum.Max());
        const double span = first.w > 0.0 && last.w > 0.0 ? screen(first).DistanceTo(screen(last)) : 0.0;
        const auto piece = [&](const ON_Interval& interval) -> std::optional<Piece> {
            const auto node = [&](double parameter) {
                const ON_4dPoint clip = at(parameter);
                const double phase = path.phase + screen(first).DistanceTo(screen(clip));
                return Piece::Node{.clip = clipped(clip), .at = point(parameter), .reach = path.distance + parameter * length, .along = static_cast<float>(phase)};
            };
            const Piece cut{.head = node(interval.Min()), .tail = node(interval.Max())};
            return cut.head.along < cut.tail.along ? std::optional{cut} : std::nullopt;
        };
        const auto stage = [&] {
            const auto cut = planes.empty() ? std::optional{frustum} : clip_interval(projection, line, planes);
            path.pieces.append_range(cut.and_then(piece));
            return span;
        };
        return span > 0.0 && path.phase + span <= static_cast<double>(std::numeric_limits<float>::max()) ? stage() : 0.0;
    };
    path.phase += clip_interval(projection, line).transform(visible).value_or(0.0);
    path.distance += length;
    return path;
}

auto coord_of(const Trace& trace, const Piece::Node& node, double distance) -> packed_float3 {
    const auto coord = trace.gradient.transform([&](const Primitive_cache::Gradient& gradient) {
        return gradient.type == ON_GradientType::Radial && gradient.stops.Count() > 1 ? ON_3dPoint{(node.at - gradient.from) / gradient.from.DistanceTo(gradient.to)}
                                                                                      : ON_3dPoint{trace.fraction.ParameterAt(distance > 0.0 ? node.reach / distance : 0.0), 0.0, 0.0};
    });
    return packed(coord.value_or(ON_3dPoint::Origin));
}

auto uniforms_of(const Trace& trace, const Look& look, const ON_2dVector& half, float total, std::span<const Dash_gap> gaps) -> Stroke_uniforms {
    const rhino_style& style = look.row;
    const bool tapered = magic_enum::enum_flags_test(style.flags, rhino_style_flags_taper);
    const float width = pixel_length(look, look.width);
    const float cycle = gaps.empty() ? 0.0F : gaps.back().ends.y;
    return {
        .color = trace.ink.transform(rgba).value_or(simd_float4{}),
        .halo = trace.halo.transform(rgba).value_or(simd_float4{}),
        .half_viewport = {static_cast<float>(half.x), static_cast<float>(half.y)},
        .width = width,
        .taper_width = tapered ? pixel_length(look, double{style.taper_thickness}) : width,
        .end_width = tapered ? pixel_length(look, double{style.end_thickness}) : width,
        .taper_position = style.taper_position,
        .total = total,
        .spread = trace.halo ? pixel_length(look, look.halo_width) : 0.0F,
        .dash_count = static_cast<std::uint32_t>(gaps.size()),
        .dash_cycle = cycle,
        .repeat = trace.gradient ? static_cast<float>(trace.gradient->repeat) : 1.0F,
        .stop_count = trace.gradient ? trace.gradient->stops.UnsignedCount() : 0U,
        .count = 0U,
        .ends = stroke_ends_joined,
        .cap = cycle > 0.0F ? stroke_cap_flat : stroke_cap_round,
        .mode = trace.gradient && trace.gradient->type == ON_GradientType::Radial ? gradient_mode_radial : gradient_mode_linear
    };
}

auto draw_windows(id<MTLRenderCommandEncoder> encoder, std::span<const Stroke_point> points, bool closed, Stroke_uniforms uniforms) -> void {
    const auto segments = points.size() - window_margin;
    std::ranges::for_each(std::views::indices(1U + (segments - 1U) / window_segments), [&](std::size_t index) {
        const auto first = index * window_segments;
        const auto count = std::min(window_segments, segments - first);
        const auto window = points.subspan(first, count + window_margin);
        uniforms.count = static_cast<std::uint32_t>(window.size());
        uniforms.ends = static_cast<Stroke_ends>((!closed && first == 0U ? stroke_ends_start : stroke_ends_joined) | (!closed && first + count == segments ? stroke_ends_finish : stroke_ends_joined));
        [encoder setVertexBytes:window.data() length:window.size_bytes() atIndex:0U];
        [encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:1U];
        [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0U vertexCount:4U instanceCount:count];
    });
}

}

auto draw_stroke(Scene& state, const Trace& trace, const Look& look, Occlusion occlusion, const View& view, CRhinoDisplayPipeline& pipeline) -> bool {
    const auto stroke = [&](const Render_pass& pass, const ON_Xform& clip, const ON_2dVector& half) {
        auto& [pieces, points, stops, dashes] = pass.stroke();
        ON_Xform bias;
        const bool biased = view.viewport && view.viewport->GetClipCoordDepthBiasXform(CRhinoDisplayPipeline::RelativeDepthBias(), bias);
        const ON_Xform model = pipeline.ModelTransform();
        const ON_Xform projection = clip * model;
        const ON_Xform inverse = model.Inverse();
        const ON_SimpleArray<ON_PlaneEquation> clipping = clip_planes(pipeline, inverse);
        pieces.clear();
        auto sampled = std::ranges::fold_left(
            trace.lines, Stroke_path{.pieces = std::move(pieces)}, [&](Stroke_path held, const ON_Line& line) { return append_piece(std::move(held), line, projection, half, std::span{clipping}); });
        pieces = std::move(sampled.pieces);
        const auto draw_runs = [&](id<MTLRenderCommandEncoder> encoder) {
            const Stroke_uniforms uniforms = uniforms_of(trace, look, half, static_cast<float>(sampled.phase), dashes);
            const auto point_of = [&](const Piece::Node& node) {
                const auto position = biased ? clipped(bias * (projection * ON_4dPoint{node.at})) : node.clip;
                return Stroke_point{.clip = position, .coord = coord_of(trace, node, sampled.distance), .along = node.along};
            };
            std::ranges::for_each(pieces | std::views::chunk_by([](const Piece& left, const Piece& right) static { return left.tail.at == right.head.at; }), [&](const auto& run) {
                const Piece& first = run.front();
                const Piece& last = run.back();
                const bool closed = std::ranges::size(run) > 1U && last.tail.at == first.head.at;
                points.assign_range(std::views::concat(std::array{point_of(closed ? last.head : first.head), point_of(first.head)},
                    run | std::views::transform([&](const Piece& piece) { return point_of(piece.tail); }),
                    std::views::single(point_of(closed ? first.tail : last.tail))));
                draw_windows(encoder, points, closed, uniforms);
            });
            return true;
        };
        const auto stage_stops = [&](id<MTLRenderCommandEncoder> encoder) {
            stops.assign_range(trace.gradient
                               | std::views::transform([](const Primitive_cache::Gradient& gradient) static { return std::span{gradient.stops}; })
                               | std::views::join
                               | std::views::transform([&look](const ON_ColorStop& stop) {
                                     return Gradient_stop{.color = rgba(with_opacity(stop.m_color, look.opacity)), .position = static_cast<float>(stop.m_position)};
                                 }));
            stops.resize(std::max(stops.size(), 1UZ));
            const Dash_gap solid{};
            const std::span<const Dash_gap> pattern = dashes.empty() ? std::span{&solid, 1U} : std::span<const Dash_gap>{dashes};
            return bind_rows(encoder, std::as_bytes(pattern), 2U).and_then([&](id<MTLRenderCommandEncoder> held) { return bind_rows(held, std::as_bytes(std::span{stops}), 1U); });
        };
        const auto pattern = look.dash.pixels(look.dpi);
        const auto count = pattern.size();
        dashes.clear();
        dashes.reserve(count / 2U);
        dashes = std::ranges::fold_left(std::views::indices(count / 2U), std::move(dashes), [&](std::vector<Dash_gap> gaps, std::size_t cell) {
            const std::size_t dash = 2U * cell;
            const float length = pattern[dash];
            const float start = (gaps.empty() ? 0.0F : gaps.back().ends.y) + length;
            gaps.push_back(Dash_gap{.ends = {start, start + pattern[dash + 1U]}, .dots = {float(length <= 0.0F), float(pattern[(dash + 2U) % count] <= 0.0F)}});
            return gaps;
        });
        const MTLBlendFactor destination = magic_enum::enum_flags_test(look.row.get().flags, rhino_style_flags_add) ? MTLBlendFactorOne : MTLBlendFactorOneMinusSourceAlpha;
        return pieces.empty() || (dashes.size() <= stroke_most_gaps && pass.bound(Fragment::stroke_fragment, occlusion, destination).and_then(stage_stops).transform(draw_runs).value_or(false));
    };
    return trace.lines.empty() || draw_in_pass(state, pipeline, [&](const Render_pass& pass) {
        const rhino_region& port = pass.metadata.get().viewport_port;
        const ON_2dVector half{0.5 * port.width, 0.5 * port.height};
        return half.x > 0.0 && half.y > 0.0 && pass.projection().transform([&](const ON_Xform& clip) { return stroke(pass, clip, half); }).value_or(false);
    });
}

}
