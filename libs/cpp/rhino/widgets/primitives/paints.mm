#include "paints.hxx"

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

#import <Metal/Metal.h>
#include <magic_enum/magic_enum_flags.hpp>
#include <os/log.h>
#include <simd/vector_types.h>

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

namespace rhino::widgets {

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr std::size_t window_margin = 3UZ;
constexpr std::size_t window_segments = viewport::inline_bytes / sizeof(Stroke_point) - window_margin;

}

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

namespace {

struct Head {
    ON_Xform transform;
    double trim{};
};

struct Stroke_path {
    double distance{};
    double phase{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAYERS]

auto halo_of(const Resolved_style& style) -> std::optional<Layer> {
    const float spread = pixel_length(style, 2.0 * style.halo_width);
    return painted(style.halo, spread > 0.0F ? style.opacity : 0.0).transform([spread](const ON_Color& color) { return Layer{.spread = spread, .stroke = color, .accent = color}; });
}

namespace {

auto repeated_position(double along, double repeat) -> double {
    const double turn = along * std::abs(repeat);
    return repeat > 1.0 ? std::abs(std::remainder(turn, 2.0)) : repeat < -1.0 ? turn - std::floor(turn) : along;
}

}

auto Layer::tint(double along, const ON_3dPoint& point, double opacity, bool inked) const -> std::optional<ON_Color> {
    const auto sample = [&](const Gradient& ramp) {
        const double coord = ramp.stops.Count() > 1 && ramp.type == ON_GradientType::Radial ? point.DistanceTo(ramp.axis.from) / ramp.axis.Length() : along;
        const double position = repeated_position(coord, ramp.repeat);
        const std::span<const ON_ColorStop> stops{ramp.stops};
        const auto found = std::ranges::lower_bound(stops, position, {}, &ON_ColorStop::m_position);
        const auto blended = [&] {
            const ON_ColorStop& lower = *std::prev(found);
            return lerp(lower.m_color, found->m_color, (position - lower.m_position) / (found->m_position - lower.m_position));
        };
        const ON_Color base = found == stops.begin() ? stops.front().m_color : found == stops.end() ? stops.back().m_color : blended();
        return painted(base, opacity);
    };
    return gradient.transform(sample).value_or(inked ? accent : stroke);
}

// --- [CURVES]

auto nurbs_of(const ON_Curve& curve) -> std::optional<ON_NurbsCurve> {
    ON_NurbsCurve converted;
    return curve.GetNurbForm(converted) != 0 ? std::optional{std::move(converted)} : std::nullopt;
}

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

auto Stroke::lines(ON_Interval span) -> std::span<const ON_Line> {
    const auto rebuild = [&] -> std::span<const ON_Line> {
        const auto chords = [&] {
            const auto sampled = polyline_of(*curve, span);
            const auto segment = [&](int index) { return sampled->m_pline.Segment(index); };
            segments.assign_range(std::views::indices(sampled ? sampled->m_pline.SegmentCount() : 0) | std::views::transform(segment) | std::views::filter(&ON_Line::IsValid));
        };
        curve->IsLinear() ? segments.assign(1UZ, ON_Line{curve->PointAt(span.Min()), curve->PointAt(span.Max())}) : chords();
        segmented = span;
        vertices.reset();
        cache.Reset();
        return segments;
    };
    return segmented == span ? std::span<const ON_Line>{segments} : rebuild();
}

// --- [GRADIENTS]

auto Gradient::faded(double opacity) const -> Gradient {
    Gradient paint = *this;
    std::ranges::for_each(paint.stops, [opacity](ON_ColorStop& stop) { stop.m_color = with_opacity(stop.m_color, opacity); });
    return paint;
}

auto Gradient::draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_Line> lines, float width, std::optional<CRhinoCacheHandle&> cache, std::optional<ON_Line> along) const -> void {
    const auto& direction = along ? *along : axis;
    pipeline.DrawLines(static_cast<int>(lines.size()), lines.data(), width, stops.Count(), stops.Array(), direction.from, direction.to, type, static_cast<float>(repeat), cache ? &*cache : nullptr);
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

auto shaft_of(Stroke& stroke, const std::array<std::optional<Head>, 2>& heads) -> std::optional<Shaft> {
    const auto trim = [&](std::size_t end) { return heads[end] ? heads[end]->trim / *stroke.length : 0.0; };
    const ON_Interval fraction{trim(0UZ), 1.0 - trim(1UZ)};
    const auto measure = [&] -> std::optional<Shaft> {
        ON_Interval span;
        const bool found = fraction.IsIncreasing() && stroke.curve->GetNormalizedArcLengthPoints(2, std::data(fraction.m_t), std::data(span.m_t));
        return found ? std::optional{Shaft{.fraction = fraction, .span = span}} : std::nullopt;
    };
    return !heads[0] && !heads[1]                               ? std::optional{Shaft{.fraction = fraction, .span = stroke.curve->Domain()}}
           : stroke.shaft && stroke.shaft->fraction == fraction ? stroke.shaft
                                                                : (stroke.shaft = measure());
}

// --- [STROKES]

auto draw_pen(const CRhinoDisplayPipeline& pipeline, const ON_Curve& curve, const Ink& ink, const Resolved_style& style, std::optional<CRhinoCacheHandle&> cache) -> std::optional<float> {
    const auto pattern = style.dash.pixels(style.dpi) | std::ranges::to<std::vector>();
    const float cycle = std::ranges::fold_left(pattern, 0.0F, std::plus{});
    const bool dashed = cycle > 0.0F;
    const float thickness = pixel_length(style, style.width) + ink.spread;
    const rhino_style& row = style.row;
    const bool tapered = magic_enum::enum_flags_test(row.flags, rhino_style_flags_taper);
    const bool dots = dashed && std::ranges::any_of(pattern | std::views::stride(2), [](float length) static { return length <= 0.0F; });
    constexpr std::size_t pen_capacity = 8U;
    const bool divided = dashed && pattern.size() > pen_capacity;
    auto* const handle = cache ? &*cache : nullptr;
    const auto styled = [&](CRhinoDisplayEngine& engine) {
        const auto draw = [&](std::span<const float> lengths, float offset) {
            const auto pen = viewport::make_pen(
                {.pattern = lengths.data(),
                    .pattern_count = lengths.size(),
                    .color = {.argb = values::argb_of(ink.color)},
                    .halo = {.argb = ink.halo ? values::argb_of(*ink.halo->stroke) : 0U},
                    .cap = std::to_underlying(dashed && !dots ? ON::LineCapStyle::Flat : ON::LineCapStyle::Round),
                    .join = std::to_underlying(ON::LineJoinStyle::Round),
                    .thickness_space = std::to_underlying(ON::coordinate_system::screen_cs),
                    .pattern_offset = offset,
                    .pattern_scale = 1.0F,
                    .thickness = thickness,
                    .taper_position = row.taper_position,
                    .taper_thickness = tapered ? pixel_length(style, double{row.taper_thickness}) + ink.spread : -1.0F,
                    .end_thickness = tapered ? pixel_length(style, double{row.end_thickness}) + ink.spread : -1.0F,
                    .halo_thickness = ink.halo ? 0.5F * ink.halo->spread : 0.0F});
            const auto ready = borrowed(pen && *pen ? &*pen : nullptr);
            std::ranges::for_each(ready, [&](const auto& held) { engine.DrawCurve(curve, *held, divided ? nullptr : handle); });
            return ready.has_value();
        };
        const auto paint_dash = [&](std::pair<float, bool> prior, const auto& pair) {
            const auto [offset, drawn] = prior;
            const auto [dash, gap] = pair;
            return std::pair{offset + (dash + gap), draw(std::array{dash, cycle - dash}, -offset) || drawn};
        };
        const auto pairs = std::views::zip(pattern | std::views::stride(2), pattern | std::views::drop(1) | std::views::stride(2));
        return divided ? std::ranges::fold_left(pairs, std::pair{0.0F, false}, paint_dash).second : draw(dashed ? std::span<const float>{pattern} : std::span<const float>{}, 0.0F);
    };
    const bool drawn = borrowed(dashed || ink.halo || tapered ? pipeline.Engine() : nullptr).transform(styled).value_or(false);
    return drawn ? std::nullopt : std::optional{thickness};
}

auto distances_of(std::span<const ON_Line> lines, std::invocable<const ON_Line&> auto measure) -> std::vector<double> {
    std::vector<double> distances(lines.size() + 1UZ);
    std::transform_inclusive_scan(lines.begin(), lines.end(), std::next(distances.begin()), std::plus{}, std::move(measure), 0.0);
    return distances;
}

auto append_piece(std::vector<Stroke_buffers::Piece>& pieces,
    Stroke_path& path,
    const ON_Line& line,
    const ON_Xform& projection,
    const ON_2dVector& half,
    std::span<const ON_PlaneEquation> planes,
    std::optional<const ON_Xform&> window = {}) -> void {
    const double length = line.Length();
    const auto at = [&](double parameter) { return projection * ON_4dPoint{line.PointAt(parameter)}; };
    const auto screen = [&half](const ON_4dPoint& clip) { return ON_2dPoint{clip.x / clip.w * half.x, clip.y / clip.w * half.y}; };
    const auto visible = [&](const ON_Interval& frustum) {
        const ON_4dPoint first = at(frustum.Min());
        const ON_4dPoint last = at(frustum.Max());
        const double span = first.w > 0.0 && last.w > 0.0 ? screen(first).DistanceTo(screen(last)) : 0.0;
        const auto piece = [&](const ON_Interval& interval) -> std::optional<Stroke_buffers::Piece> {
            const auto node = [&](double parameter) {
                const ON_3dPoint point = line.PointAt(parameter);
                const ON_4dPoint clip = parameter <= frustum.Min() ? first : parameter >= frustum.Max() ? last : projection * ON_4dPoint{point};
                const double phase = path.phase + screen(first).DistanceTo(screen(clip));
                return Stroke_buffers::Piece::Node{.clip = viewport::metal_clip(clip), .at = point, .reach = path.distance + parameter * length, .along = phase};
            };
            const Stroke_buffers::Piece cut{.head = node(interval.Min()), .tail = node(interval.Max())};
            return cut.head.along < cut.tail.along ? std::optional{cut} : std::nullopt;
        };
        const auto stage = [&] {
            const auto visible_span = window ? clip_interval(*window, line, planes, true) : section_interval(line, planes, frustum);
            pieces.append_range(visible_span.and_then(piece));
            return span;
        };
        return span > 0.0 && path.phase + span <= static_cast<double>(std::numeric_limits<float>::max()) ? stage() : 0.0;
    };
    path.phase += clip_interval(projection, line).transform(visible).value_or(0.0);
    path.distance += length;
}

auto uniforms_of(const Ink& ink, const Resolved_style& resolved, const ON_2dVector& half, std::span<const Dash_gap> gaps) -> Stroke_uniforms {
    const rhino_style& style = resolved.row;
    const bool tapered = magic_enum::enum_flags_test(style.flags, rhino_style_flags_taper);
    const float width = pixel_length(resolved, resolved.width);
    const double repeat = ink.gradient.transform(&Gradient::repeat).value_or(0.0);
    const bool haloed = ink.spread > 0.0F;
    const auto halo = haloed ? std::optional{ink.color} : ink.halo.and_then(&Layer::stroke);
    return {
        .color = haloed ? simd_float4{} : rgba(ink.color),
        .halo = halo.transform(rgba).value_or(simd_float4{}),
        .half_viewport = {static_cast<float>(half.x), static_cast<float>(half.y)},
        .width = width,
        .taper_width = tapered ? pixel_length(resolved, double{style.taper_thickness}) : width,
        .end_width = tapered ? pixel_length(resolved, double{style.end_thickness}) : width,
        .taper_position = style.taper_position,
        .total = 0.0F,
        .spread = halo ? pixel_length(resolved, resolved.halo_width) : 0.0F,
        .dash_count = static_cast<std::uint32_t>(gaps.size()),
        .dash_cycle = gaps.empty() ? 0.0F : gaps.back().ends.y,
        .turns = static_cast<float>(std::max(std::abs(repeat), 1.0)),
        .stop_count = ink.gradient ? ink.gradient->stops.UnsignedCount() : 0U,
        .count = 0U,
        .ends = std::to_underlying(Stroke_ends::joined),
        .across = repeat > 1.0    ? shading_texture_wrap_mirror
                  : repeat < -1.0 ? shading_texture_wrap_periodic
                                  : shading_texture_wrap_clamp,
        .gradient = ink.gradient && ink.gradient->type == ON_GradientType::Radial ? vector_paint_kind_radial : vector_paint_kind_linear,
        .reserved = 0U
    };
}

auto draw_gradient(const Draw_pass& target, Stroke& stroke, const Shaft& shaft, const Ink& ink, const Resolved_style& style) -> bool {
    CRhinoDisplayPipeline& pipeline = target.pipeline;
    const View& view = target.view;
    const auto pattern = style.dash.pixels<double>(style.dpi);
    std::vector<double> distances(pattern.size() + 1UZ);
    std::inclusive_scan(pattern.begin(), pattern.end(), std::next(distances.begin()));
    const double period = distances.back();
    const bool tapered = magic_enum::enum_flags_test(style.row.get().flags, rhino_style_flags_taper);
    const bool dense = period > 0.0 && period < 1.0;
    const auto duty = [&] {
        const auto occupied = [width = style.width * style.dpi](double length) { return length > 0.0 ? length : width; };
        return std::min(1.0, std::ranges::fold_left(pattern | std::views::stride(2) | std::views::transform(occupied), 0.0, std::plus{}) / period);
    };
    const auto gradient = ink.gradient->faded(style.opacity * (dense ? duty() : 1.0));
    const bool radial = gradient.type == ON_GradientType::Radial;
    const float width = pixel_length(style, style.width) + ink.spread;
    const auto continuous = [&] {
        gradient.draw(pipeline, stroke.segments, width, stroke.cache);
        return true;
    };
    const auto paint = [&](const ON_Xform& clip) {
        const ON_Xform model = pipeline.ModelTransform();
        const ON_Xform projection = clip * model;
        const ON_Xform inverse = model.Inverse();
        const auto planes = viewport::clip_planes(pipeline, inverse);
        const ON_2dVector half{0.5 * std::abs(view.drawn.Width()), 0.5 * std::abs(view.drawn.Height())};
        std::vector<Stroke_buffers::Piece> pieces;
        Stroke_path path{};
        const auto widths = uniforms_of(ink, style, half, {});
        const double reach = 0.5 * double{std::max({width, widths.taper_width, widths.end_width})} + double{widths.spread} + 1.0;
        const ON_Xform window = ON_Xform::DiagonalTransformation(half.x / (half.x + reach), half.y / (half.y + reach), 1.0) * projection;
        std::ranges::for_each(stroke.segments, [&](const ON_Line& line) { append_piece(pieces, path, line, projection, half, std::span{planes}, window); });
        const double peak = tapered ? double{widths.taper_position} * path.phase : 0.0;
        const auto thickness = [&](double at) {
            return !tapered            ? width
                   : at < peak         ? std::lerp(widths.width, widths.taper_width, static_cast<float>(at / peak))
                   : peak < path.phase ? std::lerp(widths.taper_width, widths.end_width, static_cast<float>((at - peak) / (path.phase - peak)))
                                       : widths.taper_width;
        };
        const auto draw = [&](const Stroke_buffers::Piece& piece) {
            const auto& [first, last] = piece;
            const ON_Line chord{first.at, last.at};
            const ON_Interval screen{first.along, last.along};
            const auto local = [&](double at) {
                const double t = screen.ClampedNormalizedParameterAt(at);
                return t * double{first.clip.w} / std::lerp(double{last.clip.w}, double{first.clip.w}, t);
            };
            const double start = shaft.fraction.ParameterAt(first.reach / path.distance);
            const double finish = shaft.fraction.ParameterAt(last.reach / path.distance);
            const auto axis = [&] {
                const ON_3dVector unit = chord.Direction() / (finish - start);
                return ON_Line{chord.from - start * unit, chord.from + (1.0 - start) * unit};
            };
            const ON_Line direction = radial || finish <= start ? gradient.axis : axis();
            const auto band = [&](double from, double to) {
                const auto count = static_cast<std::size_t>(std::max(1.0, std::ceil(std::min(to - from, std::abs(double{thickness(to)} - double{thickness(from)})))));
                const auto at = [&](std::size_t index) { return std::lerp(from, to, static_cast<double>(index) / static_cast<double>(count)); };
                std::ranges::for_each(std::views::indices(count + 1U) | std::views::transform(at) | std::views::pairwise, [&](const auto& span) {
                    const auto& [begin, end] = span;
                    const ON_Line line{chord.PointAt(local(begin)), chord.PointAt(local(end))};
                    gradient.draw(pipeline, std::span{&line, 1UZ}, thickness(std::midpoint(begin, end)), {}, direction);
                });
            };
            const auto mark = [&](const ON_Interval& segment) {
                const std::array cuts{segment.Min(), std::clamp(peak, segment.Min(), segment.Max()), segment.Max()};
                std::ranges::for_each(cuts | std::views::pairwise_transform([](double begin, double end) static { return ON_Interval{begin, end}; }) | std::views::filter(&ON_Interval::IsIncreasing),
                    [&](const ON_Interval& interval) { band(interval.Min(), interval.Max()); });
            };
            const auto dot = [&](double at) {
                const double t = local(at);
                const ON_3dPoint point = chord.PointAt(t);
                const Layer layer{.spread = 0.0F, .stroke = {}, .accent = {}, .gradient = gradient};
                std::ranges::for_each(layer.tint(std::lerp(start, finish, t), point, 1.0),
                    [&](const ON_Color& tint) { pipeline.DrawPoint(point, RPS_ROUND_DOT, tint, tint, thickness(at), 0.0F, 0.0F, 0.0F, true, false); });
            };
            const auto dashed = [&] {
                const double offset = screen.Min() - std::fmod(screen.Min(), period);
                const auto cycles = std::views::indices(static_cast<std::size_t>(std::ceil((screen.Max() - offset) / period)));
                const auto cells = std::views::zip(distances, pattern) | std::views::stride(2);
                std::ranges::for_each(cycles, [&](std::size_t cycle) {
                    const double base = offset + static_cast<double>(cycle) * period;
                    const auto fragment = [&](const auto& cell) -> std::optional<ON_Interval> {
                        const auto& [position, length] = cell;
                        const double at = base + position;
                        ON_Interval segment{at, at + length};
                        return segment.Intersection(screen) && (length > 0.0 ? segment.IsIncreasing() : at < screen.Max()) ? std::optional{segment} : std::nullopt;
                    };
                    auto marks = cells | std::views::transform(fragment) | std::views::join;
                    std::ranges::for_each(marks, [&](const ON_Interval& part) { part.IsSingleton() ? dot(part.Min()) : mark(part); });
                });
            };
            period >= 1.0 ? dashed() : mark(screen);
        };
        std::ranges::for_each(pieces, draw);
        return true;
    };
    return radial && !tapered && period < 1.0 ? continuous() : view.projection.clip.transform(paint).value_or(false);
}

auto draw_windows(const viewport::Pass& pass, std::span<const Stroke_point> points, bool closed, Stroke_uniforms uniforms) -> void {
    const auto segments = points.size() - window_margin;
    std::ranges::for_each(std::views::indices(segments) | std::views::stride(window_segments), [&](std::size_t first) {
        const auto count = std::min(window_segments, segments - first);
        const auto window = points.subspan(first, count + window_margin);
        uniforms.count = static_cast<std::uint32_t>(window.size());
        uniforms.ends = std::to_underlying(values::held_flags(
            std::array{values::Row{.encoded = Stroke_ends::start, .decoded = !closed && first == 0U}, values::Row{.encoded = Stroke_ends::finish, .decoded = !closed && first + count == segments}}));
        [pass.encoder setVertexBytes:window.data() length:window.size_bytes() atIndex:0U];
        [pass.encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:1U];
        [pass.encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0U vertexCount:4U instanceCount:count];
    });
}

template <std::ranges::sized_range Values>
auto path_buffer(id<MTLDevice> device, Values& values) {
    const auto count = std::ranges::size(values);
    return graphics::scheduling::buffer({.device = device}, count * sizeof(std::ranges::range_value_t<Values>), MTLResourceStorageModeShared).transform([&](id<MTLBuffer> buffer) {
        std::ranges::copy(values, borrowed(static_cast<std::ranges::range_value_t<Values>*>(buffer.contents), count).begin());
        return buffer;
    });
}

auto path_of(Stroke& stroke, id<MTLDevice> device, const ON_3dPoint& origin) -> std::shared_ptr<Path_vertices> {
    const auto prepare = [&] {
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
            auto points = std::views::concat(std::array{point(closed ? lines.back().from : lines.front().from, 0.0), point(lines.front().from, 0.0)},
                ends,
                std::views::single(point(closed ? lines.front().to : lines.back().to, lengths.back())));
            return path_buffer(device, points).transform([](id<MTLBuffer> buffer) static { return std::make_shared<Path_vertices>(buffer); }).value_or(nullptr);
        };
        return std::ranges::adjacent_find(lines, std::not_fn(continuous)) == lines.end() ? upload() : nullptr;
    };
    return stroke.vertices && stroke.vertices->points.device == device ? stroke.vertices : (stroke.vertices = prepare());
}

auto measure_path(Path_vertices& path, std::span<const ON_Line> lines, const ON_Xform& projection, const ON_2dVector& half) -> bool {
    const auto measure = [&] {
        const ON_Xform screen = ON_Xform::DiagonalTransformation(half.x, half.y, 1.0) * projection;
        const auto distances =
            distances_of(lines, [&screen, clip = std::optional{projection}](const ON_Line& line) { return screen_line(screen, line, clip).transform(&ON_Line::Length).value_or(0.0); });
        const double total = distances.back();
        auto phases = distances | std::views::transform([](double distance) static { return static_cast<float>(distance); });
        return total <= static_cast<double>(std::numeric_limits<float>::max())
               && path_buffer(path.points.device, phases).transform([&](id<MTLBuffer> buffer) { path.measured.emplace(projection, half, buffer, static_cast<float>(total)); }).has_value();
    };
    return (path.measured && path.measured->projection == projection && path.measured->half == half) || measure();
}

auto project_path(const viewport::Pass& pass,
    Stroke& stroke,
    const ON_Interval& fraction,
    std::optional<const ON_Line&> radial,
    const ON_Xform& projection,
    const ON_Xform& biased,
    const ON_2dVector& half,
    std::span<const ON_PlaneEquation> planes,
    Stroke_uniforms uniforms,
    const std::invocable auto& bind) -> bool {
    const auto origin = stroke.bounds.Center();
    const ON_Xform local = ON_Xform::TranslationTransformation(origin - ON_3dPoint::Origin);
    const ON_Xform centered = projection * local;
    const auto resolved = [&] {
        const ON_3dVector extent = stroke.bounds.Diagonal();
        const auto& [x, y, z, w] = centered.m_xform;
        const auto reach = [&extent](const auto& row) { return 0.5 * (std::abs(row[0] * extent.x) + std::abs(row[1] * extent.y) + std::abs(row[2] * extent.z)); };
        const double near = w[3] - reach(w);
        const double extent_pixels = std::max((std::abs(x[3]) + reach(x)) * half.x, (std::abs(y[3]) + reach(y)) * half.y);
        return near > 0.0 && extent_pixels * double{std::numeric_limits<float>::epsilon()} <= near / 32.0;
    };
    const bool measured = uniforms.dash_count != 0U || !equal(double{uniforms.width}, double{uniforms.taper_width}) || !equal(double{uniforms.width}, double{uniforms.end_width});
    const auto submit = [&](const Path_vertices& path) {
        const auto centered_axis = [&](const ON_Line& axis) {
            const ON_3dVector delta = axis.from - origin;
            return packed_float4{static_cast<float>(delta.x), static_cast<float>(delta.y), static_cast<float>(delta.z), static_cast<float>(1.0 / axis.Length())};
        };
        Path_uniforms view{
            .projection = viewport::metal_clip(centered),
            .biased = viewport::metal_clip(biased * local),
            .radial = radial.transform(centered_axis).value_or(packed_float4{}),
            .interval = {static_cast<float>(fraction[0]), static_cast<float>(fraction[1])},
            .plane_count = static_cast<std::uint32_t>(planes.size()),
            .measured = static_cast<std::uint32_t>(measured),
            .planes = {}
        };
        std::ranges::transform(planes, view.planes.begin(), [&](const ON_PlaneEquation& plane) {
            return Path_uniforms::Plane{.equation = {static_cast<float>(plane.x), static_cast<float>(plane.y), static_cast<float>(plane.z), static_cast<float>(plane.ValueAt(origin))}};
        });
        uniforms.total = measured ? path.measured->total : 0.0F;
        [pass.encoder setVertexBuffer:path.points offset:0U atIndex:0U];
        [pass.encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:1U];
        [pass.encoder setVertexBytes:&view length:sizeof(view) atIndex:2U];
        measured ? [pass.encoder setVertexBuffer:path.measured->phases offset:0U atIndex:3U] : [pass.encoder setVertexBytes:&uniforms.total length:sizeof(uniforms.total) atIndex:3U];
        [pass.encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
        [pass.encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0U vertexCount:4U instanceCount:stroke.segments.size()];
        return true;
    };
    const auto path = stroke.segments.size() > window_segments && planes.size() <= path_most_planes && resolved() ? path_of(stroke, pass.encoder.device, origin) : nullptr;
    return path && (!measured || measure_path(*path, stroke.segments, projection, half)) && bind() && submit(*path);
}

auto draw_stroke(const Draw_pass& target, Stroke& source, const Shaft& shaft, const Ink& ink, const Resolved_style& style) -> std::expected<void, values::Rhino_error> {
    const View& view = target.view;
    const CRhinoDisplayPipeline& pipeline = target.pipeline;
    const auto stroke = [&](Shaders& shaders, const viewport::Pass& pass, const ON_Xform& clip, const ON_2dVector& half) {
        auto& [pieces, points, stops, ramp, dashes] = shaders.strokes();
        ON_Xform bias;
        const bool biased = view.viewport && view.viewport->GetClipCoordDepthBiasXform(CRhinoDisplayPipeline::RelativeDepthBias(), bias);
        const ON_Xform model = pipeline.ModelTransform();
        const ON_Xform projection = clip * model;
        const ON_Xform inverse = model.Inverse();
        const ON_SimpleArray<ON_PlaneEquation> clipping = viewport::clip_planes(pipeline, inverse);
        const auto pattern = style.dash.pixels(style.dpi);
        const auto count = pattern.size();
        dashes.clear();
        dashes.reserve(count / 2U);
        std::ranges::for_each(std::views::indices(count / 2U), [&](std::size_t cell) {
            const std::size_t dash = 2U * cell;
            const float length = pattern[dash];
            const float start = (dashes.empty() ? 0.0F : dashes.back().ends.y) + length;
            dashes.push_back(Dash_gap{.ends = {start, start + pattern[dash + 1U]}, .dots = {float(length <= 0.0F), float(pattern[(dash + 2U) % count] <= 0.0F)}});
        });
        ramp.clear();
        std::ranges::for_each(ink.gradient, [&](const Gradient& gradient) {
            stops.assign_range(std::span{gradient.stops} | std::views::transform([&style](const ON_ColorStop& stop) {
                const CColorVec color{with_opacity(stop.m_color, style.opacity)};
                return vector_stop{.color = {color.x, color.y, color.z, color.w}, .position = static_cast<float>(stop.m_position), .midpoint = 0.0F};
            }));
            ramp.resize(stops.size());
            vector_ramp_write(stops.data(), stops.size(), {.primaries = shading_color_primaries_rec709, .transfer = shading_color_transfer_srgb}, shading_color_mixing_encoded, 0.0F, ramp.data());
        });
        const auto bind_pattern = [&]<typename Element>(const std::vector<Element>& entries, NSUInteger index) {
            constexpr Element empty{};
            return pass.bind(std::as_bytes(entries.empty() ? std::span{&empty, 1UZ} : std::span{entries}), MTLRenderStageFragment, index);
        };
        const MTLBlendFactor destination = magic_enum::enum_flags_test(style.row.get().flags, rhino_style_flags_add) ? MTLBlendFactorOne : MTLBlendFactorOneMinusSourceAlpha;
        const auto bind = [&](bool projected) {
            return shaders.bind(pass, shaders.stroke(destination, projected), {.shown = target.shown}).and_then([&] { return bind_pattern(ramp, 1U); }).and_then([&] {
                return bind_pattern(dashes, 2U);
            });
        };
        auto uniforms = uniforms_of(ink, style, half, dashes);
        const auto radial = borrowed(uniforms.gradient == vector_paint_kind_radial && uniforms.stop_count > 1U ? &ink.gradient->axis : nullptr);
        const auto draw_clipped = [&] {
            pieces.clear();
            Stroke_path sampled{};
            std::ranges::for_each(source.segments, [&](const ON_Line& line) { append_piece(pieces, sampled, line, projection, half, std::span{clipping}); });
            const auto draw_runs = [&] {
                uniforms.total = static_cast<float>(sampled.phase);
                [pass.encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
                const auto point_of = [&](const Stroke_buffers::Piece::Node& node) {
                    const auto position = biased ? viewport::metal_clip(bias * (projection * ON_4dPoint{node.at})) : node.clip;
                    const auto along = [&] { return ON_3dPoint{shaft.fraction.ParameterAt(sampled.distance > 0.0 ? node.reach / sampled.distance : 0.0), 0.0, 0.0}; };
                    const auto coord = radial ? ON_3dPoint{(node.at - radial->from) / radial->Length()} : ink.gradient ? along() : ON_3dPoint::Origin;
                    return Stroke_point{.clip = position, .coord = viewport::packed(coord), .along = static_cast<float>(node.along)};
                };
                const auto joined = [](const Stroke_buffers::Piece& left, const Stroke_buffers::Piece& right) static { return left.tail.at == right.head.at; };
                std::ranges::for_each(pieces | std::views::chunk_by(joined), [&](const auto& run) {
                    const Stroke_buffers::Piece& first = run.front();
                    const Stroke_buffers::Piece& last = run.back();
                    const bool closed = std::ranges::size(run) > 1U && last.tail.at == first.head.at;
                    points.assign_range(std::views::concat(std::array{point_of(closed ? last.head : first.head), point_of(first.head)},
                        run | std::views::transform([&](const Stroke_buffers::Piece& piece) { return point_of(piece.tail); }),
                        std::views::single(point_of(closed ? first.tail : last.tail))));
                    draw_windows(pass, points, closed, uniforms);
                });
            };
            return pieces.empty() ? all<values::Rhino_error>() : bind(false).transform(draw_runs);
        };
        const bool drawn = project_path(pass, source, shaft.fraction, radial, projection, biased ? bias * projection : projection, half, std::span{clipping}, uniforms, [&] { return bind(true); });
        return drawn ? all<values::Rhino_error>() : draw_clipped();
    };
    const auto shade = [&](Shaders& shaders, const viewport::Pass& pass) {
        const rhino_region& port = pass.metadata.get().viewport_port;
        const ON_2dVector half{0.5 * port.width, 0.5 * port.height};
        return present(half.x > 0.0 && half.y > 0.0 ? pass.projection() : std::nullopt, values::Rhino_error::invalid).and_then([&](const ON_Xform& clip) { return stroke(shaders, pass, clip, half); });
    };
    return draw_shaded(target, shade);
}

}

auto draw_outline(const Draw_pass& target, Stroke& stroke, const Ink& ink, const Resolved_style& style) -> void {
    CRhinoDisplayPipeline& pipeline = target.pipeline;
    const bool comparative = target.shown == viewport::Depth_test::Shown::behind && magic_enum::enum_flags_test(style.row.get().flags, rhino_style_flags_xray);
    const bool additive = magic_enum::enum_flags_test(style.row.get().flags, rhino_style_flags_add);
    const bool styled = !style.dash.lengths.empty() || !style.dash.previous.empty() || magic_enum::enum_flags_test(style.row.get().flags, rhino_style_flags_taper);
    const bool composited = comparative || additive || styled || ink.gradient || ink.halo;
    const auto paint = [&] {
        const auto native = [&](const ON_Curve& curve, std::optional<CRhinoCacheHandle&> cache) {
            std::ranges::for_each(draw_pen(pipeline, curve, ink, style, cache), [&](float thickness) { pipeline.DrawCurve(curve, ink.color, thickness, cache ? &*cache : nullptr); });
        };
        const auto fallback = [&](const Shaft& shaft) -> std::optional<ON_Interval> {
            const bool sampled = composited && !stroke.lines(shaft.span).empty();
            const bool rendered = sampled && draw_stroke(target, stroke, shaft, ink, style);
            const bool graded = sampled && !rendered && !comparative && ink.gradient && ink.gradient->stops.Count() > 1 && draw_gradient(target, stroke, shaft, ink, style);
            return rendered || comparative || graded ? std::nullopt : std::optional{shaft.span};
        };
        std::ranges::for_each(shaft_of(stroke, heads_of(target, stroke, style)).and_then(fallback),
            [&](const ON_Interval& span) { span == stroke.curve->Domain() ? native(*stroke.curve, stroke.cache) : native(ON_CurveProxy{stroke.curve.get(), span}, {}); });
    };
    composited || ink.color.Alpha() > 0 ? draw_translucent(pipeline, paint) : paint();
}

auto draw_heads(const Draw_pass& target, Stroke& stroke, const Resolved_style& style, const Layer& layer) -> void {
    const auto heads = heads_of(target, stroke, style);
    std::ranges::for_each(std::views::zip(std::views::indices(2), heads, stroke.heads, stroke.head_caches), [&](auto&& entry) {
        auto&& [end, held, type, cache] = entry;
        const auto color = held ? layer.tint(end, stroke.curve->PointAt(stroke.curve->Domain()[end]), style.opacity, stroke.inked) : std::nullopt;
        std::ranges::for_each(color, [&](const ON_Color& ink) {
            ON_Arrowhead arrowhead;
            arrowhead.SetArrowheadType(type);
            target.pipeline.get().DrawAnnotationArrowhead(arrowhead, held->transform, ink, &cache);
        });
    });
}

// --- [PANELS]

namespace {

auto region_of(const ON_4fRect& rectangle) -> rhino_region {
    const ON_4iRect pixels = pixels_of(rectangle);
    return {.x = pixels.left, .y = pixels.top, .width = pixels.Width(), .height = pixels.Height()};
}

}

auto draw_rounded_rectangle(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, std::optional<double> spread, const Resolved_style& style, std::optional<ON_Color> fill) -> void {
    const auto stroke = style.outline();
    const auto paint = [&](double amount) {
        const auto layer = [&](const Layer& coat) {
            const float margin = 0.5F * coat.spread;
            const float outset = pixel_length(style, amount) + margin;
            const float width = coat.stroke ? pixel_length(style, style.width) + coat.spread : 0.0F;
            ON_4fRect box = rectangle;
            box.InflateRect(outset, outset);
            std::apply(
                [&](auto... corner) {
                    pipeline.DrawRoundedRectangle(box.CenterPoint(),
                        box.Width(),
                        box.Height(),
                        std::max(0.0F, pixel_length(style, corner) + outset)...,
                        coat.stroke.value_or(ON_Color::UnsetColor),
                        width,
                        margin > 0.0F ? ON_Color::UnsetColor : coat.accent.value_or(ON_Color::UnsetColor));
                },
                style.corners);
        };
        const Layer face{.spread = 0.0F, .stroke = stroke, .accent = fill};
        const auto visible = [](const Layer& coat) static { return coat.stroke || coat.accent; };
        std::ranges::for_each(std::views::concat(halo_of(style), std::views::single(face)) | std::views::filter(visible), layer);
    };
    std::ranges::for_each(spread, paint);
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
        const auto result = viewport::draw(held, pipeline, region_of(thrown), static_cast<int>(std::ceil(blur + corner)));
        return result ? std::nullopt : std::optional{result.error()};
    };
    const auto refusal = (fill ? rows : std::nullopt).and_then([&](const Rows& held) { return held.drawing(shadow.image); }).and_then(cast);
    std::ranges::for_each(refusal, [](values::Rhino_error reason) static { os_log_error(OS_LOG_DEFAULT, "viewport shadow draw refused: %u", static_cast<unsigned int>(reason)); });
    draw_rounded_rectangle(pipeline, box, 0.0, style, fill);
}

}
