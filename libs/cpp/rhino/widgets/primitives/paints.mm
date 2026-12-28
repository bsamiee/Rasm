#include "paints.hxx"

#import <Metal/Metal.h>
#include <magic_enum/magic_enum_flags.hpp>
#include <os/log.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/transients.hxx"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/textures.h"
#include "graphics/vector/paints.h"
#include "rhino/enumerations.hxx"
#include "rhino/errors.hxx"
#include "rhino/geometry.hxx"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/pixels.hxx"
#include "rhino/viewport/displays.hxx"
#include "rhino/viewport/drawings.h"
#include "rhino/viewport/passes.hxx"
#include "rhino/widgets/drawing/passes.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/drawing/uniforms.hxx"
#include "rhino/widgets/drawing/views.hxx"
#include "rhino/widgets/hosts/scenes.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/evaluations.hxx"
#include "rhino/widgets/lists/rows.hxx"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::present;
using data::outcomes::require;

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Path_vertices {
    struct Measure {
        ON_Xform projection;
        ON_2dVector half;
        id<MTLBuffer> phases;
        float total;
    };

    id<MTLBuffer> points;
    std::optional<Measure> measured{};
};

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr std::size_t window_margin = 3UZ;

constexpr std::size_t window_segments = viewport::inline_bytes / sizeof(rhino_widget_stroke_point) - window_margin;

// --- [TYPES] ---------------------------------------------------------------------------

struct Trace {
    std::span<const ON_Line> lines;
    ON_Interval fraction{ON_Interval::ZeroToOne};
    std::optional<ON_Color> ink{};
    std::optional<const Gradient&> gradient{};
    std::optional<ON_Color> halo{};
};

struct Head {
    ON_Xform transform;
    double trim{};
};

struct Shaft_span {
    ON_Interval span;
    ON_Interval fraction{ON_Interval::ZeroToOne};
};

struct Stroke_path {
    std::vector<Stroke_buffers::Piece> pieces;
    double distance{};
    double phase{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BUILDS]

auto nurbs_of(const ON_Curve& curve) -> std::optional<ON_NurbsCurve> {
    ON_NurbsCurve converted;
    return curve.GetNurbForm(converted) != 0 ? std::optional{std::move(converted)} : std::nullopt;
}

auto stroke_of(std::unique_ptr<ON_Curve> curve, decltype(Stroke::heads) heads, bool inked) -> std::optional<Stroke> {
    return borrowed(curve.get()).transform([&](const ON_Curve& source) {
        double length = 0.0;
        const bool arrowed = heads != decltype(heads){} && !source.IsClosed() && source.GetLength(&length) && ON_IsValidPositiveNumber(length);
        return Stroke{
            .curve = std::move(curve),
            .nurbs = nurbs_of(source),
            .bounds = source.BoundingBox(),
            .length = arrowed ? std::optional{length} : std::nullopt,
            .heads = arrowed ? heads : decltype(heads){},
            .inked = inked
        };
    });
}

// --- [CURVES]

auto polyline_of(const ON_Curve& curve, ON_Interval span) -> std::optional<ON_PolylineCurve> {
    const auto exact = [&] {
        ON_PolylineCurve polyline;
        return span == curve.Domain() && curve.IsPolyline(&polyline.m_pline, &polyline.m_t) > 1 && polyline.IsValid() ? std::optional{std::move(polyline)} : std::nullopt;
    };
    return exact().or_else([&] {
        ON_PolylineCurve polyline;
        const bool converted = RhinoConvertCurveToPolyline(curve, 0, 0, ON_DEFAULT_ANGLE_TOLERANCE, 0.0, 0.0, 0.0, 0.0, 0.0, polyline, true, &span);
        return converted && polyline.IsValid() ? std::optional{std::move(polyline)} : std::nullopt;
    });
}

auto Stroke::lines(ON_Interval span) -> std::span<const ON_Line> {
    const auto rebuild = [&] -> std::span<const ON_Line> {
        const auto chords = [&] {
            return polyline_of(*curve, span)
                .transform([](const ON_PolylineCurve& polyline) static {
                    return std::views::indices(polyline.m_pline.SegmentCount())
                           | std::views::transform([&polyline](int chord) { return polyline.m_pline.Segment(chord); })
                           | std::views::filter(&ON_Line::IsValid)
                           | std::ranges::to<std::vector>();
                })
                .value_or(std::vector<ON_Line>{});
        };
        segments = curve->IsLinear() ? std::vector{ON_Line{curve->PointAt(span.Min()), curve->PointAt(span.Max())}} : chords();
        segmented = span;
        vertices.reset();
        cache.Reset();
        return segments;
    };
    return segmented == span ? std::span<const ON_Line>{segments} : rebuild();
}

// --- [HEADS]

namespace {

auto base_of(Scene& state, ON_Arrowhead::arrow_type type) -> std::optional<double> {
    const auto measure = [type] {
        ON_2dPointArray outline;
        const auto corners = static_cast<int>(ON_Arrowhead::GetPoints(type, outline));
        return std::ranges::fold_left(std::views::indices(corners), std::optional<double>{}, [&](std::optional<double> base, int at) {
            const auto crossed = crossing_of(ON_Line{outline[at], outline[(at + 1) % corners]}, ON_zx_plane);
            return crossed.transform([base](const ON_3dPoint& point) { return std::min(point.x, base.value_or(0.0)); }).or_else([base] { return base; });
        });
    };
    const auto found = state.arrowhead_bases.find(type);
    return found == state.arrowhead_bases.end() ? state.arrowhead_bases.emplace(type, measure()).first->second : found->second;
}

auto head_at(const Draw_pass& target, const Stroke& stroke, unsigned int end, double extent) -> std::optional<Head> {
    const CRhinoDisplayPipeline& pipeline = target.pipeline;
    return base_of(target.scene, stroke.heads[end]).and_then([&](double base) -> std::optional<Head> {
        const ON_Xform& placed = pipeline.ModelTransform();
        const double parameter = stroke.curve->Domain()[end];
        const ON_3dPoint point = placed * stroke.curve->PointAt(parameter);
        const ON_3dVector along = (end == 0U ? -1.0 : 1.0) * (placed * stroke.curve->TangentAt(parameter)).UnitVector();
        const ON_Viewport& viewport = pipeline.VP();
        const ON_3dVector direction = viewport.IsPerspectiveProjection() ? viewport.CameraLocation() - point : viewport.CameraZ();
        const ON_3dVector side = ON_CrossProduct(direction, along);
        const ON_3dVector across = (side.IsNotZero() ? side : along.Perpendicular(side)).UnitVector();
        ON_Xform inverse = placed;
        double pixels = 0.0;
        const auto shaped = [&] {
            const ON_Xform transform = inverse * ON_Xform{point, along, across, ON_CrossProduct(along, across)} * ON_Xform::DiagonalTransformation(extent / pixels);
            return Head{.transform = transform, .trim = (transform * ON_3dVector{base, 0.0, 0.0}).Length()};
        };
        return along.IsNotZero() && point.IsValid() && inverse.Invert() && viewport.GetWorldToScreenScale(point, &pixels) && ON_IsValidPositiveNumber(pixels) ? std::optional{shaped()} : std::nullopt;
    });
}

auto heads_of(const Draw_pass& target, const Stroke& stroke, const Resolved_style& style) -> std::array<std::optional<Head>, 2> {
    const double extent = style.extent * style.dpi;
    const bool headed = stroke.length && ON_IsValidPositiveNumber(extent);
    const auto head = [&](unsigned int end) { return headed && stroke.heads[end] != ON_Arrowhead::arrow_type::None ? head_at(target, stroke, end, extent) : std::nullopt; };
    return {head(0U), head(1U)};
}

auto shaft_of(Stroke& stroke, const std::array<std::optional<Head>, 2>& heads) -> std::optional<Shaft_span> {
    const auto trim = [](const std::optional<Head>& head) static { return head ? static_cast<float>(head->trim) : 0.0F; };
    const auto trimmed_shaft = [&] -> std::optional<Shaft_span> {
        const std::array trims{trim(heads[0]), trim(heads[1])};
        const double length = *stroke.length;
        const ON_Interval fraction{static_cast<double>(trims[0]) / length, 1.0 - (static_cast<double>(trims[1]) / length)};
        const auto trimmed = [&](const std::array<float, 2>&) {
            const std::array fractions{fraction.Min(), fraction.Max()};
            ON_Interval span;
            const bool found = fraction.IsIncreasing() && stroke.curve->GetNormalizedArcLengthPoints(static_cast<int>(fractions.size()), fractions.data(), std::data(span.m_t));
            return found ? std::optional{span} : std::nullopt;
        };
        return current(stroke.shaft, trims, trimmed).span.transform([fraction](const ON_Interval& span) { return Shaft_span{.span = span, .fraction = fraction}; });
    };
    return heads[0] || heads[1] ? trimmed_shaft() : std::optional{Shaft_span{.span = stroke.curve->Domain()}};
}

// --- [STROKES]

auto draw_curve(CRhinoDisplayPipeline& pipeline, const ON_Curve& curve, const Ink& ink, const Resolved_style& style, std::optional<CRhinoCacheHandle&> cache) -> void {
    const auto pattern = style.dash.pixels(style.dpi) | std::ranges::to<std::vector>();
    const float cycle = std::ranges::fold_left(pattern, 0.0F, std::plus{});
    const bool dashed = cycle > 0.0F;
    const float thickness = pixel_length(style, style.width) + ink.spread;
    const rhino_style& row = style.row;
    const bool tapered = magic_enum::enum_flags_test(row.flags, rhino_style_flags_taper);
    const bool dots = dashed && std::ranges::any_of(pattern | std::views::stride(2), [](float length) static { return length <= 0.0F; });
    const rhino_pen stated{
        .pattern = nullptr,
        .pattern_count = 0U,
        .color = {.argb = values::argb_of(ink.color)},
        .halo = {.argb = ink.halo ? values::argb_of(*ink.halo->stroke) : 0U},
        .cap = std::to_underlying(dashed && !dots ? ON::LineCapStyle::Flat : ON::LineCapStyle::Round),
        .join = std::to_underlying(ON::LineJoinStyle::Round),
        .thickness_space = std::to_underlying(ON::coordinate_system::screen_cs),
        .pattern_offset = 0.0F,
        .pattern_scale = 1.0F,
        .thickness = thickness,
        .taper_position = row.taper_position,
        .taper_thickness = tapered ? pixel_length(style, double{row.taper_thickness}) + ink.spread : -1.0F,
        .end_thickness = tapered ? pixel_length(style, double{row.end_thickness}) + ink.spread : -1.0F,
        .halo_thickness = ink.halo ? ink.halo->spread : 0.0F,
        .pattern_by_segment = false,
        .pattern_autoscale = false,
        .pattern_world_lengths = false,
        .reserved = {}
    };
    const auto pen_of = [&](std::span<const float> lengths, float offset) {
        rhino_pen request = stated;
        request.pattern = lengths.empty() ? nullptr : lengths.data();
        request.pattern_count = lengths.size();
        request.pattern_offset = offset;
        auto pen = viewport::make_pen(request);
        return pen && *pen ? std::optional{std::move(*pen)} : std::nullopt;
    };
    const auto whole_pen = [&] { return pen_of(dashed ? std::span<const float>{pattern} : std::span<const float>{}, 0.0F) | std::views::as_rvalue | std::ranges::to<std::vector>(); };
    const auto dash_pens = [&] {
        const auto pairs = std::views::zip(pattern | std::views::stride(2), pattern | std::views::drop(1) | std::views::stride(2));
        std::vector<float> starts(pairs.size());
        std::transform_exclusive_scan(pairs.begin(), pairs.end(), starts.begin(), 0.0F, std::plus{}, [](const auto& pair) {
            const auto [dash, gap] = pair;
            return dash + gap;
        });
        return std::views::zip_transform([&](float dash, float at) { return pen_of(std::array{dash, cycle - dash}, -at); }, pattern | std::views::stride(2), starts)
               | std::views::join
               | std::views::as_rvalue
               | std::ranges::to<std::vector>();
    };
    constexpr std::size_t pen_capacity = 8U;
    const bool divided = dashed && pattern.size() > pen_capacity;
    const auto styled_pens = [&] { return divided ? dash_pens() : whole_pen(); };
    const auto engine = borrowed(pipeline.Engine());
    const auto pens = engine && (dashed || ink.halo || tapered) ? styled_pens() : decltype(styled_pens()){};
    auto* const handle = cache ? &*cache : nullptr;
    const auto draw_styled = [&] {
        std::ranges::for_each(engine, [&](CRhinoDisplayEngine& held) { std::ranges::for_each(pens, [&](const auto& pen) { held.DrawCurve(curve, *pen, divided ? nullptr : handle); }); });
    };
    const auto draw_plain = [&] { pipeline.DrawCurve(curve, ink.color, thickness, handle); };
    pens.empty() ? draw_plain() : draw_styled();
}

auto draw_span(const Stroke& stroke, const ON_Interval& span, std::invocable<const ON_Curve&> auto draw) -> void {
    span == stroke.curve->Domain() ? std::invoke(draw, *stroke.curve) : std::invoke(draw, ON_CurveProxy{stroke.curve.get(), span});
}

auto distances_of(std::span<const ON_Line> lines, std::invocable<const ON_Line&> auto measure) -> std::vector<double> {
    std::vector<double> distances(lines.size() + 1UZ);
    std::transform_inclusive_scan(lines.begin(), lines.end(), std::next(distances.begin()), std::plus{}, std::move(measure), 0.0);
    return distances;
}

auto draw_gradient(CRhinoDisplayPipeline& pipeline, Stroke& stroke, const Shaft_span& shaft, const Ink& ink, const Trace& trace, const Resolved_style& style) -> bool {
    const auto segments = trace.lines;
    const auto& gradient = *trace.gradient;
    const float thickness = pixel_length(style, style.width) + ink.spread;
    const auto stops = faded(gradient.stops, style.opacity);
    const auto draw_lines = [&](std::span<const ON_Line> lines, const ON_3dPoint& from, const ON_3dPoint& to, CRhinoCacheHandle* cache) {
        pipeline.DrawLines(static_cast<int>(lines.size()), lines.data(), thickness, stops.Count(), stops.Array(), from, to, gradient.type, static_cast<float>(gradient.repeat), cache);
    };
    const auto draw_flat = [&] {
        draw_span(stroke, shaft.span, [&](const ON_Curve& curve) { pipeline.DrawCurve(curve, stops[0].m_color, thickness, nullptr); });
        return true;
    };
    const auto draw_radial = [&] {
        draw_gradient_lines(pipeline, segments, thickness, gradient, stops, stroke.cache);
        return true;
    };
    const auto draw_along = [&] {
        const auto lengths = distances_of(segments, std::mem_fn(&ON_Line::Length));
        const double total = lengths.back();
        const auto measured = [&] {
            const auto parameters = lengths | std::views::transform([&](double length) { return shaft.fraction.ParameterAt(length / total); });
            std::ranges::for_each(std::views::zip(segments, parameters | std::views::pairwise), [&](const auto& entry) {
                const auto& [line, ends] = entry;
                const auto [start, end] = ends;
                const auto rate = end > start ? std::optional{line.Direction() / (end - start)} : std::nullopt;
                std::ranges::for_each(rate, [&](const ON_3dVector& pace) {
                    draw_lines(std::span{&line, 1U}, line.from - (start * pace), line.from + ((1.0 - start) * pace), segments.size() == 1U ? &stroke.cache : nullptr);
                });
            });
            return true;
        };
        return ON_IsValidPositiveNumber(total) && measured();
    };
    return stops.Count() == 1 ? draw_flat() : gradient.type == ON_GradientType::Radial ? draw_radial() : draw_along();
}

auto append_piece(Stroke_path path, const ON_Line& line, const ON_Xform& projection, const ON_2dVector& half, std::span<const ON_PlaneEquation> planes) -> Stroke_path {
    const double length = line.Length();
    const auto point = [&](double parameter) { return equal(parameter, 0.0) ? line.from : equal(parameter, 1.0) ? line.to : line.PointAt(parameter); };
    const auto at = [&](double parameter) { return projection * ON_4dPoint{point(parameter)}; };
    const auto screen = [&half](const ON_4dPoint& clip) { return ON_2dPoint{clip.x / clip.w * half.x, clip.y / clip.w * half.y}; };
    const auto visible = [&](const ON_Interval& frustum) {
        const ON_4dPoint first = at(frustum.Min());
        const ON_4dPoint last = at(frustum.Max());
        const double span = first.w > 0.0 && last.w > 0.0 ? screen(first).DistanceTo(screen(last)) : 0.0;
        const auto piece = [&](const ON_Interval& interval) -> std::optional<Stroke_buffers::Piece> {
            const auto node = [&](double parameter) {
                const ON_4dPoint clip = at(parameter);
                const double phase = path.phase + screen(first).DistanceTo(screen(clip));
                return Stroke_buffers::Piece::Node{.clip = clipped(clip), .at = point(parameter), .reach = path.distance + parameter * length, .along = static_cast<float>(phase)};
            };
            const Stroke_buffers::Piece cut{.head = node(interval.Min()), .tail = node(interval.Max())};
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

auto coord_of(const Trace& trace, const Stroke_buffers::Piece::Node& node, double distance) -> packed_float3 {
    const auto coord = trace.gradient.transform([&](const Gradient& gradient) {
        return gradient.type == ON_GradientType::Radial && gradient.stops.Count() > 1 ? ON_3dPoint{(node.at - gradient.from) / gradient.from.DistanceTo(gradient.to)}
                                                                                      : ON_3dPoint{trace.fraction.ParameterAt(distance > 0.0 ? node.reach / distance : 0.0), 0.0, 0.0};
    });
    return packed(coord.value_or(ON_3dPoint::Origin));
}

auto uniforms_of(const Trace& trace, const Resolved_style& resolved, const ON_2dVector& half, float total, std::span<const rhino_widget_dash_gap> gaps) -> rhino_widget_stroke_uniforms {
    const rhino_style& style = resolved.row;
    const bool tapered = magic_enum::enum_flags_test(style.flags, rhino_style_flags_taper);
    const float width = pixel_length(resolved, resolved.width);
    const float cycle = gaps.empty() ? 0.0F : gaps.back().ends.y;
    const double repeat = trace.gradient.transform(&Gradient::repeat).value_or(0.0);
    return {
        .color = trace.ink.transform(rgba).value_or(simd_float4{}),
        .halo = trace.halo.transform(rgba).value_or(simd_float4{}),
        .half_viewport = {static_cast<float>(half.x), static_cast<float>(half.y)},
        .width = width,
        .taper_width = tapered ? pixel_length(resolved, double{style.taper_thickness}) : width,
        .end_width = tapered ? pixel_length(resolved, double{style.end_thickness}) : width,
        .taper_position = style.taper_position,
        .total = total,
        .spread = trace.halo ? pixel_length(resolved, resolved.halo_width) : 0.0F,
        .dash_count = static_cast<std::uint32_t>(gaps.size()),
        .dash_cycle = cycle,
        .turns = static_cast<float>(std::max(std::abs(repeat), 1.0)),
        .stop_count = trace.gradient ? trace.gradient->stops.UnsignedCount() : 0U,
        .count = 0U,
        .ends = rhino_widget_stroke_ends_joined,
        .cap = cycle > 0.0F ? rhino_widget_stroke_cap_flat : rhino_widget_stroke_cap_round,
        .across = repeat > 1.0    ? shading_texture_wrap_mirror
                  : repeat < -1.0 ? shading_texture_wrap_periodic
                                  : shading_texture_wrap_clamp,
        .gradient = trace.gradient && trace.gradient->type == ON_GradientType::Radial ? vector_paint_kind_radial : vector_paint_kind_linear
    };
}

auto draw_windows(id<MTLRenderCommandEncoder> encoder, std::span<const rhino_widget_stroke_point> points, bool closed, rhino_widget_stroke_uniforms uniforms) -> void {
    const auto segments = points.size() - window_margin;
    std::ranges::for_each(std::views::indices(1U + (segments - 1U) / window_segments), [&](std::size_t index) {
        const auto first = index * window_segments;
        const auto count = std::min(window_segments, segments - first);
        const auto window = points.subspan(first, count + window_margin);
        uniforms.count = static_cast<std::uint32_t>(window.size());
        uniforms.ends = static_cast<rhino_widget_stroke_ends>((!closed && first == 0U ? rhino_widget_stroke_ends_start : rhino_widget_stroke_ends_joined)
                                                              | (!closed && first + count == segments ? rhino_widget_stroke_ends_finish : rhino_widget_stroke_ends_joined));
        [encoder setVertexBytes:window.data() length:window.size_bytes() atIndex:0U];
        [encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:1U];
        [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0U vertexCount:4U instanceCount:count];
    });
}

auto path_of(Stroke& stroke, id<MTLDevice> device, const ON_3dPoint& origin) -> std::shared_ptr<Path_vertices> {
    const auto prepare = [&]() -> std::shared_ptr<Path_vertices> {
        const std::span<const ON_Line> lines{stroke.segments};
        const auto continuous = [](const ON_Line& left, const ON_Line& right) static { return left.to == right.from; };
        const auto upload = [&] {
            const bool closed = lines.front().from == lines.back().to;
            const auto lengths = distances_of(lines, std::mem_fn(&ON_Line::Length));
            const auto point = [&](const ON_3dPoint& at, double reach) {
                const ON_3dVector delta = at - origin;
                return simd_float4{static_cast<float>(delta.x), static_cast<float>(delta.y), static_cast<float>(delta.z), static_cast<float>(reach / lengths.back())};
            };
            const auto ends = std::views::zip_transform([&](const ON_Line& line, double reach) { return point(line.to, reach); }, lines, lengths | std::views::drop(1));
            const auto points = std::views::concat(std::array{point(closed ? lines.back().from : lines.front().from, 0.0), point(lines.front().from, 0.0)},
                                    ends,
                                    std::views::single(point(closed ? lines.front().to : lines.back().to, lengths.back())))
                                | std::ranges::to<std::vector>();
            return graphics::scheduling::buffer({.device = device}, std::as_bytes(std::span{points}))
                .transform([](id<MTLBuffer> buffer) static { return std::make_shared<Path_vertices>(buffer); })
                .value_or(nullptr);
        };
        return std::ranges::adjacent_find(lines, std::not_fn(continuous)) == lines.end() ? upload() : nullptr;
    };
    return stroke.vertices && stroke.vertices->points.device == device ? stroke.vertices : (stroke.vertices = prepare());
}

auto measure_path(Path_vertices& path, std::span<const ON_Line> lines, const ON_Xform& projection, const ON_2dVector& half) -> bool {
    const auto measure = [&] {
        const auto distances = distances_of(lines, [&](const ON_Line& line) {
            const auto screen = [&](double t) {
                const ON_4dPoint clip = projection * ON_4dPoint{line.PointAt(t)};
                return ON_2dPoint{clip.x / clip.w * half.x, clip.y / clip.w * half.y};
            };
            return clip_interval(projection, line).transform([&](const ON_Interval& interval) { return screen(interval.Min()).DistanceTo(screen(interval.Max())); }).value_or(0.0);
        });
        const double total = distances.back();
        const auto phases = distances | std::views::transform([](double distance) static { return static_cast<float>(distance); }) | std::ranges::to<std::vector>();
        return total <= static_cast<double>(std::numeric_limits<float>::max())
               && graphics::scheduling::buffer({.device = path.points.device}, std::as_bytes(std::span{phases}))
                      .transform([&](id<MTLBuffer> buffer) { path.measured.emplace(projection, half, buffer, static_cast<float>(total)); })
                      .has_value();
    };
    return (path.measured && path.measured->projection == projection && path.measured->half == half) || measure();
}

auto project_path(const viewport::Pass& pass,
    Stroke& stroke,
    const Trace& trace,
    const ON_Xform& projection,
    const ON_Xform& biased,
    const ON_2dVector& half,
    std::span<const ON_PlaneEquation> planes,
    rhino_widget_stroke_uniforms uniforms,
    const std::invocable auto& bind) -> bool {
    const auto origin = stroke.bounds.Center();
    const ON_Xform local = ON_Xform::TranslationTransformation(origin - ON_3dPoint::Origin);
    const ON_Xform centered = projection * local;
    const auto resolved = [&] {
        const ON_3dVector extent = stroke.bounds.Diagonal();
        const ON_4dPoint middle = centered * ON_4dPoint{ON_3dPoint::Origin};
        const auto axis = [&](const ON_3dVector& delta) { return centered * ON_4dPoint{delta}; };
        const auto axes = std::array{axis(ON_3dVector{extent.x, 0.0, 0.0}), axis(ON_3dVector{0.0, extent.y, 0.0}), axis(ON_3dVector{0.0, 0.0, extent.z})};
        const auto reach = [&axes](double ON_4dPoint::* field) { return 0.5 * std::ranges::fold_left(axes, 0.0, [field](double total, const ON_4dPoint& at) { return total + std::abs(at.*field); }); };
        const double near = middle.w - reach(&ON_4dPoint::w);
        const double extent_pixels = std::max((std::abs(middle.x) + reach(&ON_4dPoint::x)) * half.x, (std::abs(middle.y) + reach(&ON_4dPoint::y)) * half.y);
        return near > 0.0 && extent_pixels * double{std::numeric_limits<float>::epsilon()} <= near / 32.0;
    };
    const bool measured = uniforms.dash_count != 0U || !equal(double{uniforms.width}, double{uniforms.taper_width}) || !equal(double{uniforms.width}, double{uniforms.end_width});
    const auto submit = [&](const Path_vertices& path) {
        const auto radial = [&](const Gradient& gradient) {
            const ON_3dVector delta = gradient.from - origin;
            return packed_float4{static_cast<float>(delta.x), static_cast<float>(delta.y), static_cast<float>(delta.z), static_cast<float>(1.0 / gradient.from.DistanceTo(gradient.to))};
        };
        rhino_widget_path view{
            .projection = packed(centered),
            .biased = packed(biased * local),
            .radial = trace.gradient && trace.gradient->type == ON_GradientType::Radial && trace.gradient->stops.Count() > 1 ? radial(*trace.gradient) : packed_float4{},
            .interval = {static_cast<float>(trace.fraction[0]), static_cast<float>(trace.fraction[1])},
            .plane_count = static_cast<std::uint32_t>(planes.size()),
            .measured = static_cast<std::uint32_t>(measured),
            .planes = {}
        };
        std::ranges::transform(planes, std::ranges::begin(view.planes), [&](const ON_PlaneEquation& plane) {
            return packed_float4{static_cast<float>(plane.x), static_cast<float>(plane.y), static_cast<float>(plane.z), static_cast<float>(plane.ValueAt(origin))};
        });
        uniforms.total = measured ? path.measured->total : 0.0F;
        const float zero{};
        [pass.encoder setVertexBuffer:path.points offset:0U atIndex:0U];
        [pass.encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:1U];
        [pass.encoder setVertexBytes:&view length:sizeof(view) atIndex:2U];
        measured ? [pass.encoder setVertexBuffer:path.measured->phases offset:0U atIndex:3U] : [pass.encoder setVertexBytes:&zero length:sizeof(zero) atIndex:3U];
        [pass.encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
        [pass.encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0U vertexCount:4U instanceCount:trace.lines.size()];
        return true;
    };
    const auto path = trace.lines.size() > window_segments && planes.size() <= rhino_widget_path_most_planes && resolved() ? path_of(stroke, pass.encoder.device, origin) : nullptr;
    return path && (!measured || measure_path(*path, trace.lines, projection, half)) && bind() && submit(*path);
}

auto draw_stroke(const Draw_pass& target, Stroke& source, const Trace& trace, const Resolved_style& style) -> std::expected<void, values::Rhino_error> {
    const View& view = target.view;
    const CRhinoDisplayPipeline& pipeline = target.pipeline;
    const auto stroke = [&](Shaders& shaders, const viewport::Pass& pass, const ON_Xform& clip, const ON_2dVector& half) {
        auto& [pieces, points, stops, ramp, dashes] = shaders.strokes();
        ON_Xform bias;
        const bool biased = view.viewport && view.viewport->GetClipCoordDepthBiasXform(CRhinoDisplayPipeline::RelativeDepthBias(), bias);
        const ON_Xform model = pipeline.ModelTransform();
        const ON_Xform projection = clip * model;
        const ON_Xform inverse = model.Inverse();
        const ON_SimpleArray<ON_PlaneEquation> clipping = clip_planes(pipeline, inverse);
        const auto pattern = style.dash.pixels(style.dpi);
        const auto count = pattern.size();
        dashes.clear();
        dashes.reserve(count / 2U);
        dashes = std::ranges::fold_left(std::views::indices(count / 2U), std::move(dashes), [&](std::vector<rhino_widget_dash_gap> gaps, std::size_t cell) {
            const std::size_t dash = 2U * cell;
            const float length = pattern[dash];
            const float start = (gaps.empty() ? 0.0F : gaps.back().ends.y) + length;
            gaps.push_back(rhino_widget_dash_gap{.ends = {start, start + pattern[dash + 1U]}, .dots = {float(length <= 0.0F), float(pattern[(dash + 2U) % count] <= 0.0F)}});
            return gaps;
        });
        ramp.clear();
        std::ranges::for_each(trace.gradient, [&](const Gradient& gradient) {
            stops.assign_range(std::span{gradient.stops} | std::views::transform([&style](const ON_ColorStop& stop) {
                const CColorVec color{with_opacity(stop.m_color, style.opacity)};
                return vector_stop{.color = {color.x, color.y, color.z, color.w}, .position = static_cast<float>(stop.m_position), .midpoint = 0.0F};
            }));
            ramp.resize(stops.size());
            vector_ramp_write(stops.data(), stops.size(), {shading_color_primaries_rec709, shading_color_transfer_srgb}, shading_color_mixing_encoded, 0.0F, ramp.data());
        });
        const auto bind_patterns = [&] {
            const rhino_widget_dash_gap solid{};
            const vector_ramp_stop plain{};
            const auto gaps = dashes.empty() ? std::span{&solid, 1UZ} : std::span<const rhino_widget_dash_gap>{dashes};
            const auto colors = ramp.empty() ? std::span{&plain, 1UZ} : std::span<const vector_ramp_stop>{ramp};
            return viewport::bind_bytes(pass.encoder, std::as_bytes(gaps), MTLRenderStageFragment, 2U).and_then([&] {
                return viewport::bind_bytes(pass.encoder, std::as_bytes(colors), MTLRenderStageFragment, 1U);
            });
        };
        const MTLBlendFactor destination = magic_enum::enum_flags_test(style.row.get().flags, rhino_style_flags_add) ? MTLBlendFactorOne : MTLBlendFactorOneMinusSourceAlpha;
        const auto bind = [&](bool projected) {
            return require(dashes.size() <= rhino_widget_stroke_most_gaps, values::Rhino_error::out_of_range)
                .and_then([&] { return shaders.pipelines().bind(pass, shaders.stroke(destination, projected), {.shown = target.shown}); })
                .and_then(bind_patterns);
        };
        const auto draw_clipped = [&] {
            pieces.clear();
            auto sampled = std::ranges::fold_left(trace.lines, Stroke_path{.pieces = std::move(pieces)}, [&](Stroke_path held, const ON_Line& line) {
                return append_piece(std::move(held), line, projection, half, std::span{clipping});
            });
            pieces = std::move(sampled.pieces);
            const auto draw_runs = [&] {
                const rhino_widget_stroke_uniforms uniforms = uniforms_of(trace, style, half, static_cast<float>(sampled.phase), dashes);
                const auto point_of = [&](const Stroke_buffers::Piece::Node& node) {
                    const auto position = biased ? clipped(bias * (projection * ON_4dPoint{node.at})) : node.clip;
                    return rhino_widget_stroke_point{.clip = position, .coord = coord_of(trace, node, sampled.distance), .along = node.along};
                };
                const auto joined = [](const Stroke_buffers::Piece& left, const Stroke_buffers::Piece& right) static { return left.tail.at == right.head.at; };
                std::ranges::for_each(pieces | std::views::chunk_by(joined), [&](const auto& run) {
                    const Stroke_buffers::Piece& first = run.front();
                    const Stroke_buffers::Piece& last = run.back();
                    const bool closed = std::ranges::size(run) > 1U && last.tail.at == first.head.at;
                    points.assign_range(std::views::concat(std::array{point_of(closed ? last.head : first.head), point_of(first.head)},
                        run | std::views::transform([&](const Stroke_buffers::Piece& piece) { return point_of(piece.tail); }),
                        std::views::single(point_of(closed ? first.tail : last.tail))));
                    draw_windows(pass.encoder, points, closed, uniforms);
                });
            };
            return pieces.empty() ? all<values::Rhino_error>() : bind(false).transform(draw_runs);
        };
        return project_path(
                   pass, source, trace, projection, biased ? bias * projection : projection, half, std::span{clipping}, uniforms_of(trace, style, half, 0.0F, dashes), [&] { return bind(true); })
                   ? all<values::Rhino_error>()
                   : draw_clipped();
    };
    const auto shade = [&](Shaders& shaders, const viewport::Pass& pass) {
        const rhino_region& port = pass.metadata.get().viewport_port;
        const ON_2dVector half{0.5 * port.width, 0.5 * port.height};
        return present(half.x > 0.0 && half.y > 0.0 ? pass.projection() : std::nullopt, values::Rhino_error::invalid).and_then([&](const ON_Xform& clip) { return stroke(shaders, pass, clip, half); });
    };
    return trace.lines.empty() ? all<values::Rhino_error>() : draw_shaded(target, shade);
}

}

auto draw_outline(const Draw_pass& target, Stroke& stroke, const Ink& ink, const Resolved_style& style) -> void {
    CRhinoDisplayPipeline& pipeline = target.pipeline;
    const bool comparative = target.shown == viewport::Depth_test::Shown::behind && magic_enum::enum_flags_test(style.row.get().flags, rhino_style_flags_xray);
    const bool additive = magic_enum::enum_flags_test(style.row.get().flags, rhino_style_flags_add);
    const bool styled = !style.dash.lengths.empty() || !style.dash.previous.empty() || magic_enum::enum_flags_test(style.row.get().flags, rhino_style_flags_taper);
    const auto host = [&](const ON_Interval& span) {
        const bool cached = span == stroke.curve->Domain();
        draw_span(stroke, span, [&](const ON_Curve& curve) { draw_curve(pipeline, curve, ink, style, cached ? borrowed(&stroke.cache) : std::nullopt); });
    };
    const auto unpainted = [&](const Shaft_span& shaft) -> std::optional<ON_Interval> {
        const bool haloed = ink.spread > 0.0F;
        const Trace trace{
            .lines = stroke.lines(shaft.span),
            .fraction = shaft.fraction,
            .ink = haloed ? std::nullopt : std::optional{ink.color},
            .gradient = ink.gradient,
            .halo = haloed ? std::optional{ink.color} : ink.halo.and_then(&Layer::stroke)
        };
        const bool rendered = !trace.lines.empty() && draw_stroke(target, stroke, trace, style).has_value();
        const auto graded = [&] { return !trace.lines.empty() && trace.gradient && !styled && draw_gradient(pipeline, stroke, shaft, ink, trace, style); };
        return rendered || comparative || graded() ? std::nullopt : std::optional{shaft.span};
    };
    std::ranges::for_each(shaft_of(stroke, heads_of(target, stroke, style)), [&](const Shaft_span& shaft) {
        const auto composited = [&] { std::ranges::for_each(unpainted(shaft), host); };
        const auto uniform = [&] { host(shaft.span); };
        const auto plain = [&] { ink.color.Alpha() > 0 ? draw_translucent(pipeline, uniform) : uniform(); };
        comparative || additive || styled || ink.gradient || ink.halo ? draw_translucent(pipeline, composited) : plain();
    });
}

auto draw_heads(const Draw_pass& target, Stroke& stroke, const Resolved_style& style, const std::function<std::optional<ON_Color>(double, const ON_3dPoint&)>& tint) -> void {
    const auto heads = heads_of(target, stroke, style);
    std::ranges::for_each(std::views::zip(std::views::indices(2), heads, stroke.heads, stroke.head_caches), [&](auto&& entry) {
        auto&& [end, held, type, cache] = entry;
        const auto color = held ? tint(end, stroke.curve->PointAt(stroke.curve->Domain()[end])) : std::nullopt;
        std::ranges::for_each(color, [&](const ON_Color& ink) {
            ON_Arrowhead arrowhead;
            arrowhead.SetArrowheadType(type);
            target.pipeline.get().DrawAnnotationArrowhead(arrowhead, held->transform, ink, &cache);
        });
    });
}

// --- [LAYERS]

auto halo_of(const Resolved_style& style) -> std::optional<Layer> {
    const float spread = pixel_length(style, 2.0 * style.halo_width);
    return painted(style.halo, spread > 0.0F ? style.opacity : 0.0).transform([spread](const ON_Color& color) { return Layer{.spread = spread, .stroke = color, .accent = color}; });
}

// --- [GRADIENTS]

namespace {

auto repeated_position(double along, double repeat) -> double {
    const double turn = along * std::abs(repeat);
    return repeat > 1.0 ? std::abs(std::remainder(turn, 2.0)) : repeat < -1.0 ? turn - std::floor(turn) : along;
}

}

auto sample_gradient(const Gradient& gradient, double along, const ON_3dPoint& point, double opacity) -> ON_Color {
    const double coord = gradient.type == ON_GradientType::Radial ? point.DistanceTo(gradient.from) / gradient.from.DistanceTo(gradient.to) : along;
    const double position = repeated_position(coord, gradient.repeat);
    const std::span<const ON_ColorStop> stops{gradient.stops};
    const auto found = std::ranges::lower_bound(stops, position, {}, &ON_ColorStop::m_position);
    const auto blended = [&] {
        const ON_ColorStop& lower = *std::prev(found);
        return lerp(lower.m_color, found->m_color, (position - lower.m_position) / (found->m_position - lower.m_position));
    };
    const ON_Color base = found == stops.begin() ? stops.front().m_color : found == stops.end() ? stops.back().m_color : blended();
    return with_opacity(base, opacity);
}

auto faded(ON_SimpleArray<ON_ColorStop> stops, double opacity) -> ON_SimpleArray<ON_ColorStop> {
    std::ranges::for_each(stops, [opacity](ON_ColorStop& stop) { stop.m_color = with_opacity(stop.m_color, opacity); });
    return stops;
}

auto draw_gradient_lines(
    CRhinoDisplayPipeline& pipeline, std::span<const ON_Line> lines, float width, const Gradient& gradient, const ON_SimpleArray<ON_ColorStop>& stops, std::optional<CRhinoCacheHandle&> cache)
    -> void {
    pipeline.DrawLines(
        static_cast<int>(lines.size()), lines.data(), width, stops.Count(), stops.Array(), gradient.from, gradient.to, gradient.type, static_cast<float>(gradient.repeat), cache ? &*cache : nullptr);
}

// --- [PANELS]

namespace {

auto region_of(const ON_4fRect& rectangle) -> rhino_region {
    const ON_4iRect pixels = pixels_of(rectangle);
    return {.x = pixels.left, .y = pixels.top, .width = pixels.Width(), .height = pixels.Height()};
}

}

auto draw_rounded_rectangle(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, std::optional<double> spread, const Resolved_style& style, std::optional<ON_Color> fill) -> void {
    struct Paint {
        std::optional<ON_Color> border;
        std::optional<ON_Color> face{};
        float width{};
        float margin{};
    };

    const float width = pixel_length(style, style.width);
    const float halo = pixel_length(style, style.halo_width);
    const auto stroke = width > 0.0F ? painted(style.stroke, style.opacity) : std::nullopt;
    const std::array paints{
        (halo > 0.0F ? painted(style.halo, style.opacity) : std::nullopt).transform([&](const ON_Color& color) { return Paint{.border = color, .width = width + (2.0F * halo), .margin = halo}; }),
        stroke || fill ? std::optional{Paint{.border = stroke, .face = fill, .width = stroke ? width : 0.0F}} : std::nullopt
    };
    std::ranges::for_each(spread, [&](double amount) {
        std::ranges::for_each(paints | std::views::join, [&](const Paint& paint) {
            const float outset = pixel_length(style, amount) + paint.margin;
            const auto radius = [&](double corner) { return std::max(0.0F, pixel_length(style, corner) + outset); };
            ON_4fRect box = rectangle;
            box.InflateRect(outset, outset);
            const auto rounded = [&](auto... corners) {
                pipeline.DrawRoundedRectangle(
                    box.CenterPoint(), box.Width(), box.Height(), radius(corners)..., paint.border.value_or(ON_Color::UnsetColor), paint.width, paint.face.value_or(ON_Color::UnsetColor));
            };
            std::apply(rounded, style.corners);
        });
    });
}

auto blit(const Rows& rows, const rhino_image& image, CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Resolved_style& style) -> void {
    const bool rendered = rows.drawing(image.image).transform([&](viewport::Drawing& drawing) { return viewport::draw(drawing, pipeline, region_of(rectangle)).has_value(); }).value_or(false);
    draw_rounded_rectangle(pipeline, rectangle, rendered ? std::nullopt : std::optional{style.inner}, style);
}

auto draw_panel(CRhinoDisplayPipeline& pipeline, const ON_4fRect& box, const Resolved_style& style, std::optional<const Rows&> rows) -> void {
    const auto fill = painted(style.fill, style.opacity);
    const rhino_shadow& shadow = style.row.get().shadow;
    const auto cast = [&](viewport::Drawing& held) -> std::optional<values::Rhino_error> {
        const float blur = pixel_length(style, shadow.blur);
        ON_4fRect thrown = box;
        thrown.InflateRect(blur, blur);
        thrown.OffsetRect(ON_2fVector{std::bit_cast<ON_2dVector>(shadow.offset) * style.dpi});
        const float corner = pixel_length(style, std::ranges::max(style.corners));
        const auto result = viewport::draw_framed(held, pipeline, region_of(thrown), static_cast<int>(std::ceil(blur + corner)));
        return result ? std::nullopt : std::optional{result.error()};
    };
    const auto refusal = (fill ? rows : std::nullopt).and_then([&](const Rows& held) { return held.drawing(shadow.image); }).and_then(cast);
    std::ranges::for_each(refusal, [](values::Rhino_error reason) static { os_log_error(OS_LOG_DEFAULT, "viewport shadow draw refused: %u", static_cast<unsigned int>(reason)); });
    draw_rounded_rectangle(pipeline, box, 0.0, style, fill);
}

}
