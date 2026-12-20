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

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/effects.hpp"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/projections.hpp"
#include "rhino/interactive/scene/shaders.hpp"

namespace rhino::interactive::scene {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t window_margin = 3UZ;

constexpr std::size_t window_segments = inline_buffer_limit / sizeof(Stroke_point) - window_margin;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto piece_of(const ON_Line& line, const ON_Xform& projection, const ON_2dVector& half) -> std::optional<Piece> {
    const auto depth = [&projection](const ON_3dPoint& point) {
        const ON_4dPoint at = projection * ON_4dPoint{point};
        return at.w - at.z;
    };
    const auto screen = [&half](const ON_4dPoint& at) { return ON_2dPoint{at.x / at.w * half.x, at.y / at.w * half.y}; };
    const double lead = depth(line.from);
    const double trail = depth(line.to);
    const auto crossing = [=] { return lead / (lead - trail); };
    const auto between = [&](double from, double to) {
        const ON_3dPoint start = line.PointAt(from);
        const ON_3dPoint end = line.PointAt(to);
        const ON_4dPoint first = projection * ON_4dPoint{start};
        const ON_4dPoint last = projection * ON_4dPoint{end};
        const Piece piece{
            .head = {.clip = clipped(first), .at = start, .reach = 0.0, .along = 0.0F},
            .tail = {.clip = clipped(last), .at = end, .reach = start.DistanceTo(end), .along = static_cast<float>(screen(first).DistanceTo(screen(last)))}
        };
        return double{piece.tail.along} > std::max(half.x, half.y) * double{std::numeric_limits<float>::epsilon()} ? std::optional{piece} : std::nullopt;
    };
    return lead < 0.0 && trail < 0.0 ? std::nullopt : between(lead < 0.0 ? crossing() : 0.0, trail < 0.0 ? crossing() : 1.0);
}

auto joined(const Piece& held, const Piece& next) -> Piece {
    const auto after = [&held](Piece::Node node) {
        node.reach += held.tail.reach;
        node.along += held.tail.along;
        return node;
    };
    return {.head = after(next.head), .tail = after(next.tail)};
}

auto coord_of(const Trace& trace, const Piece::Node& node, double distance) -> packed_float3 {
    const auto coord = trace.gradient.transform([&](const Primitive_cache::Gradient& gradient) {
        return gradient.type == ON_GradientType::Radial ? ON_3dPoint{(node.at - gradient.from) / gradient.from.DistanceTo(gradient.to)}
                                                        : ON_3dPoint{std::lerp(trace.fraction.Min(), trace.fraction.Max(), distance > 0.0 ? node.reach / distance : 0.0), 0.0, 0.0};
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
        .port = {static_cast<float>(half.x), static_cast<float>(half.y)},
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
    const ON_2dVector half{0.5 * std::abs(view.port.Width()), 0.5 * std::abs(view.port.Height())};
    const auto stroke = [&](const Render_pass& pass, const ON_Xform& clip) {
        auto& [pieces, points, stops, dashes] = pass.stroke();
        ON_Xform bias;
        const bool biased = view.viewport->GetClipCoordDepthBiasXform(CRhinoDisplayPipeline::RelativeDepthBias(), bias);
        const ON_Xform projection = (biased ? bias * clip : clip) * pipeline.ModelTransform();
        pieces.assign_range(trace.lines | std::views::transform([&](const ON_Line& line) { return piece_of(line, projection, half); }) | std::views::join);
        std::partial_sum(pieces.begin(), pieces.end(), pieces.begin(), joined);
        const auto draw_runs = [&](id<MTLRenderCommandEncoder> encoder) {
            const Piece::Node& finish = pieces.back().tail;
            const Stroke_uniforms uniforms = uniforms_of(trace, look, half, finish.along, dashes);
            const auto point_of = [&](const Piece::Node& node) { return Stroke_point{.clip = node.clip, .coord = coord_of(trace, node, finish.reach), .along = node.along}; };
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
            const Dash_gap solid{};
            const std::span<const Dash_gap> pattern = dashes.empty() ? std::span{&solid, 1U} : std::span<const Dash_gap>{dashes};
            return bind_rows(encoder, std::as_bytes(pattern), 2U).and_then([&](id<MTLRenderCommandEncoder> held) { return bind_rows(held, std::as_bytes(std::span{stops}), 1U); });
        };
        auto pattern = look.dash.pixels(look.dpi);
        const auto count = pattern.size();
        dashes.clear();
        dashes.reserve(count / 2U);
        float offset = 0.0F;
        std::ranges::for_each(std::views::indices(count / 2U), [&](std::size_t pair) {
            const std::size_t dash = 2U * pair;
            const float ink = pattern[dash];
            const float start = offset + ink;
            offset = start + pattern[dash + 1U];
            dashes.push_back(Dash_gap{.ends = {start, offset}, .dots = {float(ink <= 0.0F), float(pattern[(dash + 2U) % count] <= 0.0F)}});
        });
        const MTLBlendFactor destination = magic_enum::enum_flags_test(look.row.get().flags, rhino_style_flags_add) ? MTLBlendFactorOne : MTLBlendFactorOneMinusSourceAlpha;
        return pieces.empty() || pass.bound(trace.gradient ? Fragment::gradient : Fragment::ink, occlusion, destination).and_then(stage_stops).transform(draw_runs).value_or(false);
    };
    const auto render = [&](const Render_pass& pass) { return view.projection.clip.transform([&](const ON_Xform& clip) { return stroke(pass, clip); }).value_or(false); };
    return trace.lines.empty() || (half.x > 0.0 && half.y > 0.0 && render_pass_of(state, pipeline).transform(render).value_or(false));
}

}
