#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <limits>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/primitive_builds.hpp"
#include "rhino/interactive/scene/projections.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/drawings.h"

namespace rhino::interactive::scene {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Layer {
    float spread;
    std::optional<ON_Color> stroke;
    std::optional<ON_Color> accent;
};

struct Ink {
    ON_Color color;
    float spread;
    std::optional<Layer> halo{};
    std::optional<const Primitive_cache::Gradient&> gradient{};
};

struct Head {
    ON_Xform transform;
    double trim{};
};

struct Shaft_span {
    ON_Interval span;
    ON_Interval fraction{ON_Interval::ZeroToOne};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GRADIENTS]

auto repeated_position(double along, double repeat) -> double {
    const double turn = along * std::abs(repeat);
    return repeat > 1.0 ? std::abs(std::remainder(turn, 2.0)) : repeat < -1.0 ? turn - std::floor(turn) : along;
}

auto sample_gradient(const Primitive_cache::Gradient& gradient, double along, const ON_3dPoint& point, double opacity) -> ON_Color {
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

auto draw_gradient_lines(CRhinoDisplayPipeline& pipeline,
    std::span<const ON_Line> lines,
    float width,
    const Primitive_cache::Gradient& gradient,
    const ON_SimpleArray<ON_ColorStop>& stops,
    std::optional<CRhinoCacheHandle&> cache = std::nullopt) -> void {
    pipeline.DrawLines(
        static_cast<int>(lines.size()), lines.data(), width, stops.Count(), stops.Array(), gradient.from, gradient.to, gradient.type, static_cast<float>(gradient.repeat), cache ? &*cache : nullptr);
}

// --- [HEADS]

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

auto head_at(Scene& state, const CRhinoDisplayPipeline& pipeline, const Stroke& stroke, unsigned int end, double extent) -> std::optional<Head> {
    return base_of(state, stroke.heads[end]).and_then([&](double base) -> std::optional<Head> {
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
        return along.IsNotZero() && point.IsValid() && inverse.Invert() && pipeline.VP().GetWorldToScreenScale(point, &pixels) && ON_IsValidPositiveNumber(pixels) ? std::optional{shaped()}
                                                                                                                                                                   : std::nullopt;
    });
}

auto heads_of(Scene& state, const CRhinoDisplayPipeline& pipeline, const Stroke& stroke, double extent) -> std::array<std::optional<Head>, 2> {
    const bool headed = stroke.length && ON_IsValidPositiveNumber(extent);
    const auto head = [&](unsigned int end) { return headed && stroke.heads[end] != ON_Arrowhead::arrow_type::None ? head_at(state, pipeline, stroke, end, extent) : std::nullopt; };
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

// --- [LAYERS]

auto halo_of(const Look& look) -> std::optional<Layer> {
    const float spread = pixel_length(look, 2.0 * look.halo_width);
    return painted(look.halo, spread > 0.0F ? look.opacity : 0.0).transform([spread](const ON_Color& color) { return Layer{.spread = spread, .stroke = color, .accent = color}; });
}

auto draw_translucent(CRhinoDisplayPipeline& pipeline, std::invocable auto draw) -> decltype(std::invoke(draw)) {
    pipeline.PushDepthWriting(false);
    const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopDepthWriting(); }};
    return std::invoke(draw);
}

auto draw_layers(CRhinoDisplayPipeline& pipeline, const std::optional<Layer>& halo, const Layer& base, std::invocable<const Layer&> auto draw) -> void {
    std::ranges::for_each(halo, [&](const Layer& layer) { draw_translucent(pipeline, [&] { std::invoke(draw, layer); }); });
    std::invoke(draw, base);
}

// --- [FILLS]

auto draw_fill(CRhinoDisplayPipeline& pipeline, Primitive_cache& built, std::optional<const Primitive_cache::Gradient&> ramp, const Look& look) -> void {
    const auto flat = [&](const ON_Color& color) {
        const auto draw = [&] { pipeline.DrawHatch(*built.fill, 0.0F, color, ON_Color::UnsetColor, &built.filled); };
        color.Alpha() > 0 ? draw_translucent(pipeline, draw) : draw();
    };
    const auto gradient = [&](const Primitive_cache::Gradient& paint) {
        const auto stops = faded(paint.stops, look.opacity);
        const auto draw = [&] {
            pipeline.DrawHatch(*built.fill, 0.0F, stops.Count(), stops.Array(), paint.from, paint.to, paint.type, static_cast<float>(paint.repeat), ON_Color::UnsetColor, &built.filled);
        };
        std::ranges::any_of(stops, [](const ON_ColorStop& stop) static { return stop.m_color.Alpha() > 0; }) ? draw_translucent(pipeline, draw) : draw();
    };
    const auto solid = [&] {
        const auto color =
            ramp.transform([&](const Primitive_cache::Gradient& paint) { return with_opacity(paint.stops[0].m_color, look.opacity); }).or_else([&] { return painted(look.fill, look.opacity); });
        std::ranges::for_each(color, flat);
    };
    ramp && ramp->stops.Count() > 1 ? gradient(*ramp) : solid();
}

auto pattern_lines(const ON_HatchPattern& pattern, const ON_Hatch& hatch) -> std::optional<ON_SimpleArray<ON_Line>> {
    ON_SimpleArray<ON_NurbsCurve*> boundaries;
    ON_SimpleArray<ON_Line> lines;
    ON_Brep* surface = nullptr;
    const boost::scope::scope_exit release{[&boundaries, &surface] noexcept {
        const std::unique_ptr<ON_Brep> plate{surface};
        std::ranges::for_each(boundaries, [](ON_NurbsCurve* boundary) static { const std::unique_ptr<ON_NurbsCurve> owned{boundary}; });
    }};
    const bool displayed = CRhinoHatchPattern::CreateDisplay(&pattern, &hatch, boundaries, lines, surface);
    return displayed && lines.Count() > 0 ? std::optional{std::move(lines)} : std::nullopt;
}

auto hatch_at(Primitive_cache& built [[clang::lifetimebound]], double pitch) -> const ON_Hatch& {
    const auto rescaled = [&] -> const ON_Hatch& {
        built.filled.Reset();
        built.fill->SetPatternScale(pitch);
        return *built.fill;
    };
    return ON_IsValidPositiveNumber(pitch) && !equal(pitch, built.fill->PatternScale()) ? rescaled() : *built.fill;
}

auto draw_hatch(CRhinoDisplayPipeline& pipeline, Primitive_cache& built, const Primitive& row, std::optional<const Primitive_cache::Gradient&> ramp, const Look& look, const View& view) -> void {
    const ON_Plane& plane = built.fill->Plane();
    const ON_Xform device = view.device * pipeline.ModelTransform();
    const double cosine = std::cos(row.hatch_angle);
    const double sine = std::sin(row.hatch_angle);
    const float width = pixel_length(look, look.width);
    const auto pitch_at = [&](const ON_3dPoint& screen) {
        const ON_2dVector tangent = screen_rate(device, plane.origin, screen, cosine * plane.xaxis + sine * plane.yaxis).UnitVector();
        const ON_2dVector normal{tangent.y, -tangent.x};
        const ON_2dVector across = screen_rate(device, plane.origin, screen, cosine * plane.yaxis - sine * plane.xaxis);
        const double scale = std::abs(normal * across);
        return ON_IsValidPositiveNumber(scale) ? std::optional{row.hatch_pitch * look.dpi / scale} : std::nullopt;
    };
    const auto graded = [&](const ON_Hatch& hatch, const Primitive_cache::Gradient& paint) {
        std::ranges::for_each(
            pattern_lines(*built.hatch, hatch), [&](const ON_SimpleArray<ON_Line>& lines) { draw_gradient_lines(pipeline, std::span{lines}, width, paint, faded(paint.stops, look.opacity)); });
    };
    const auto plain = [&](const ON_Hatch& hatch) {
        const auto ink = ramp.transform([&](const Primitive_cache::Gradient& paint) { return with_opacity(paint.stops[0].m_color, look.opacity); })
                             .or_else([&] { return painted(look.fill, look.opacity); })
                             .or_else([&] { return painted(look.stroke, look.opacity); });
        std::ranges::for_each(ink, [&](const ON_Color& color) { pipeline.Engine()->DrawHatch(hatch, built.hatch.get(), width, color, ON_Color::UnsetColor, &built.filled); });
    };
    const auto spacing = width > 0.0F ? projected(device, plane.origin).and_then(pitch_at) : std::nullopt;
    std::ranges::for_each(spacing, [&](double pitch) {
        const ON_Hatch& hatch = hatch_at(built, pitch);
        draw_translucent(pipeline, [&] { ramp && ramp->stops.Count() > 1 ? graded(hatch, *ramp) : plain(hatch); });
    });
}

// --- [STROKES]

auto draw_curve(CRhinoDisplayPipeline& pipeline, const ON_Curve& curve, const Ink& ink, const Look& look, std::optional<CRhinoCacheHandle&> cache) -> void {
    const auto pattern = look.dash.pixels(look.dpi) | std::ranges::to<std::vector>();
    const float cycle = std::ranges::fold_left(pattern, 0.0F, std::plus{});
    const bool dashed = cycle > 0.0F;
    const float thickness = pixel_length(look, look.width) + ink.spread;
    const rhino_style& row = look.row;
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
        .taper_thickness = tapered ? pixel_length(look, double{row.taper_thickness}) + ink.spread : -1.0F,
        .end_thickness = tapered ? pixel_length(look, double{row.end_thickness}) + ink.spread : -1.0F,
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
    const auto engine = values::borrowed(pipeline.Engine());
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

auto draw_gradient(CRhinoDisplayPipeline& pipeline, Stroke& stroke, const Shaft_span& shaft, const Ink& ink, const Trace& trace, const Look& look) -> bool {
    const auto segments = trace.lines;
    const auto& gradient = *trace.gradient;
    const float thickness = pixel_length(look, look.width) + ink.spread;
    const auto stops = faded(gradient.stops, look.opacity);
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
        std::vector<double> lengths(segments.size() + 1U);
        std::transform_inclusive_scan(segments.begin(), segments.end(), std::next(lengths.begin()), std::plus{}, [](const ON_Line& line) static { return line.Length(); }, 0.0);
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

auto draw_outline(Scene& state, Stroke& stroke, const Shaft_span& shaft, const Ink& ink, const Look& look, Occlusion occlusion, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    const bool comparative = occlusion == Occlusion::hidden && magic_enum::enum_flags_test(look.row.get().flags, rhino_style_flags_xray);
    const bool additive = magic_enum::enum_flags_test(look.row.get().flags, rhino_style_flags_add);
    const bool styled = !look.dash.lengths.empty() || !look.dash.previous.empty() || magic_enum::enum_flags_test(look.row.get().flags, rhino_style_flags_taper);
    const auto host = [&](const ON_Interval& span) {
        const bool cached = span == stroke.curve->Domain();
        draw_span(stroke, span, [&](const ON_Curve& curve) { draw_curve(pipeline, curve, ink, look, cached ? values::borrowed(&stroke.cache) : std::nullopt); });
    };
    const auto unpainted = [&] -> std::optional<ON_Interval> {
        const bool haloed = ink.spread > 0.0F;
        const Trace trace{
            .lines = stroke.lines(shaft.span),
            .fraction = shaft.fraction,
            .ink = haloed ? std::nullopt : std::optional{ink.color},
            .gradient = ink.gradient,
            .halo = haloed ? std::optional{ink.color} : ink.halo.and_then(&Layer::stroke)
        };
        const bool rendered = !trace.lines.empty() && draw_stroke(state, trace, look, occlusion, view, pipeline);
        const auto graded = [&] { return !trace.lines.empty() && trace.gradient && !styled && draw_gradient(pipeline, stroke, shaft, ink, trace, look); };
        return rendered || comparative || graded() ? std::nullopt : std::optional{shaft.span};
    };
    const auto composited = [&] { std::ranges::for_each(unpainted(), host); };
    const auto uniform = [&] { host(shaft.span); };
    const auto plain = [&] { ink.color.Alpha() > 0 ? draw_translucent(pipeline, uniform) : uniform(); };
    comparative || additive || styled || ink.gradient || ink.halo ? draw_translucent(pipeline, composited) : plain();
}

// --- [PRIMITIVES]

auto point_style(const Look& look, bool visible) -> std::optional<ERhinoPointStyle> {
    const auto style = point_styles.decode(look.row.get().point_style);
    return visible && style ? std::optional{*style} : std::nullopt;
}

auto draw_cache(Scene& state, const Reader& reader, std::uint32_t primitive, const Look& look, Occlusion occlusion, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    Primitive_cache& built = reader.cache(primitive);
    const Primitive& row = reader.rows().primitives[primitive];
    const auto engine = values::borrowed(pipeline.Engine());
    const bool comparative = occlusion == Occlusion::hidden && magic_enum::enum_flags_test(look.row.get().flags, rhino_style_flags_xray);
    const auto halo = halo_of(look);
    const auto ramp = ramp_of(built, look);
    const auto gradient = built.fill ? std::nullopt : ramp;
    const auto tinted = [&](double along, const ON_3dPoint& point, const std::optional<ON_Color>& plain) {
        return gradient.transform([&](const Primitive_cache::Gradient& held) { return sample_gradient(held, along, point, look.opacity); }).or_else([&] { return plain; });
    };
    const auto first_stop = [&] {
        return gradient.and_then([&](const Primitive_cache::Gradient& held) {
            auto colors = held.stops | std::views::transform([&](const ON_ColorStop& stop) { return painted(stop.m_color, look.opacity); }) | std::views::join;
            const auto first = colors.begin();
            return first == colors.end() ? std::nullopt : std::optional{*first};
        });
    };
    const Layer base{.spread = 0.0F, .stroke = painted(look.stroke, look.opacity).or_else(first_stop), .accent = painted(look.ink, look.opacity)};
    const auto ruler = as<rhino_ruler>(row);
    const bool grid = ruler && magic_enum::enum_flags_test(ruler->flags, rhino_ruler_flags_grid);
    const Evaluation& evaluation = reader.evaluation();
    const bool placed = reader.source() == Source::current && evaluation.labeled && evaluation.labeled->refreshes == evaluation.refreshes;
    const auto marks = ruler ? std::optional<const Marks&>{placed ? built.marks : marks_of(reader, primitive, view, pipeline)} : std::nullopt;
    const auto ticks = marks && !marks->lines.empty() ? engine : std::nullopt;
    const bool layered = magic_enum::enum_flags_test(look.row.get().flags, rhino_style_flags_add) || gradient || built.strokes.size() > 1U || ticks;
    const auto heads_for = [&](const Stroke& stroke) { return heads_of(state, pipeline, stroke, look.extent * look.dpi); };
    const auto draw_grid = [&](CRhinoDisplayEngine& held, const Layer& layer) {
        const ON_Xform screen = view.device * pipeline.ModelTransform();
        const auto pointer = reader.pointer();
        const double diagonal = std::hypot(view.port.Width(), view.port.Height());
        const double pitch = std::max(ruler->tick_spacing * look.dpi, 1.0);
        std::ranges::for_each(std::views::zip(marks->lines, marks->major), [&](const auto& tick) {
            const auto& [line, major] = tick;
            const double radius = (major ? ruler->major_reach : ruler->minor_reach) * look.dpi;
            const float width = pixel_length(look, major ? look.width : ruler->minor_width) + layer.spread;
            std::ranges::for_each(major ? layer.stroke : layer.accent, [&](const ON_Color& color) {
                const auto fade_line = [&] {
                    const double length = ON_2dPoint{screen * line.from}.DistanceTo(ON_2dPoint{screen * line.to});
                    const double count = std::max(1.0, std::ceil(std::min(diagonal, length) / pitch));
                    const auto at = [&](std::size_t index) { return line.PointAt(static_cast<double>(index) / count); };
                    std::ranges::for_each(std::views::indices(static_cast<std::size_t>(count) + 1U) | std::views::transform(at) | std::views::pairwise, [&](const auto& ends) {
                        const auto& [from, to] = ends;
                        const ON_Line piece{from, to};
                        const double squared = pointer->DistanceToSquared(ON_2dPoint{screen * piece.PointAt(0.5)});
                        std::ranges::for_each(painted(color, std::exp(-squared / (radius * radius))), [&](const ON_Color& tint) { held.DrawLinesNoClip(1, &piece, tint, width); });
                    });
                };
                pointer&& radius > 0.0 ? fade_line() : held.DrawLinesNoClip(1, &line, color, width);
            });
        });
    };
    const auto draw_layer = [&](const Layer& layer) {
        const auto shaded = layer.spread == 0.0F ? gradient : std::nullopt;
        const auto draw_ticks = [&](CRhinoDisplayEngine& held) {
            const float thickness = pixel_length(look, look.width) + layer.spread;
            const auto draw_shaded = [&] {
                std::ranges::for_each(std::views::zip(marks->lines, marks->line_positions), [&](const auto& entry) {
                    const auto& [line, along] = entry;
                    std::ranges::for_each(tinted(along, line.from, std::nullopt), [&](const ON_Color& tint) { held.DrawLinesNoClip(1, &line, tint, thickness); });
                });
            };
            const auto draw_plain = [&] {
                std::ranges::for_each(layer.stroke, [&](const ON_Color& color) { held.DrawLinesNoClip(static_cast<int>(marks->lines.size()), marks->lines.data(), color, thickness); });
            };
            shaded ? draw_shaded() : draw_plain();
        };
        const auto draw_stroke_layer = [&](Stroke& stroke) {
            std::ranges::for_each(stroke.inked ? layer.accent : layer.stroke, [&](const ON_Color& color) {
                const Ink ink{.color = color, .spread = layer.spread, .halo = layered ? std::nullopt : halo, .gradient = shaded};
                std::ranges::for_each(shaft_of(stroke, heads_for(stroke)), [&](const Shaft_span& shaft) { draw_outline(state, stroke, shaft, ink, look, occlusion, view, pipeline); });
            });
        };
        const auto draw_paths = [&] {
            std::ranges::for_each(ticks, draw_ticks);
            std::ranges::for_each(built.strokes, draw_stroke_layer);
        };
        const auto draw_lattice = [&] { std::ranges::for_each(ticks, [&](CRhinoDisplayEngine& held) { draw_grid(held, layer); }); };
        grid ? draw_lattice() : draw_paths();
    };
    const auto region = !comparative ? values::borrowed(built.fill.get()) : std::nullopt;
    std::ranges::for_each(region, [&](const ON_Hatch&) { built.hatch&& engine ? draw_hatch(pipeline, built, row, ramp, look, view) : draw_fill(pipeline, built, ramp, look); });
    const auto filled_marks = comparative ? std::nullopt : marks;
    std::ranges::for_each(filled_marks | std::views::transform([](const Marks& held) static { return std::span{held.cells}; }) | std::views::join, [&](const Ruler_cell& cell) {
        const ON_3dPoint center = 0.25 * (cell.corners[0] + cell.corners[1] + cell.corners[2] + cell.corners[3]);
        std::ranges::for_each(tinted(cell.along, center, base.stroke), [&](const ON_Color& color) {
            const auto paint = [&] { pipeline.DrawPolygon(cell.corners.data(), static_cast<int>(cell.corners.size()), color, true); };
            color.Alpha() > 0 ? draw_translucent(pipeline, paint) : paint();
        });
    });
    draw_layers(pipeline, layered ? halo : std::nullopt, base, draw_layer);
    std::ranges::for_each(built.strokes | std::views::filter([](const Stroke& stroke) static { return stroke.length.has_value(); }), [&](Stroke& stroke) {
        const auto heads = heads_for(stroke);
        std::ranges::for_each(std::views::zip(std::views::indices(2), heads, stroke.heads, stroke.head_caches), [&](auto&& entry) {
            auto&& [end, held, type, cache] = entry;
            const auto tint = held ? tinted(end, stroke.curve->PointAt(stroke.curve->Domain()[end]), stroke.inked ? base.accent : base.stroke) : std::nullopt;
            std::ranges::for_each(tint, [&](const ON_Color& color) {
                ON_Arrowhead arrowhead;
                arrowhead.SetArrowheadType(type);
                pipeline.DrawAnnotationArrowhead(arrowhead, held->transform, color, &cache);
            });
        });
    });
}

auto draw_geometry(Scene& state,
    const Reader& reader,
    const rhino_geometry_primitive& row,
    std::uint32_t primitive,
    const Look& look,
    Occlusion occlusion,
    const View& view,
    CRhinoDisplayPipeline& pipeline,
    std::optional<const List&> live) -> void {
    const Geometry& geometry = reader.rows().geometries[row.geometry];
    Primitive_cache& built = reader.cache(primitive);
    const ON_Color fill = with_opacity(look.fill, look.opacity);
    const ON_Color stroke = with_opacity(look.stroke, look.opacity);
    const ON_Color ink = with_opacity(look.ink, look.opacity);
    const auto outline = look.width > 0.0 ? painted(look.stroke, look.opacity) : std::nullopt;
    const auto solid = values::borrowed(built.solid.get());
    const auto draw_silhouette = [&](Solid& held, const ON_Color& color) {
        const auto form = render_form(held, built.filled, document_of(reader.evaluation().view));
        const auto created = [&held](const ON_Brep& source) {
            auto object = std::make_unique<CRhinoBrepObject>();
            object->SetBrep(std::make_unique<ON_Brep>(source).release());
            held.silhouette = std::move(object);
            return values::borrowed(held.silhouette.get());
        };
        const auto silhouette = held.silhouette ? values::borrowed(held.silhouette.get()) : form.and_then(created);
        std::ranges::for_each(silhouette, [&](const CRhinoObject& object) {
            auto lengths = look.dash.pixels<double>(1.0);
            auto spans = lengths | std::ranges::to<std::vector>();
            std::partial_sum(spans.begin(), spans.end(), spans.begin());
            const double cycle = spans.empty() ? 0.0 : spans.back();
            const auto rasterized = [&] {
                constexpr unsigned int width = std::numeric_limits<UINT>::digits;
                const auto period = static_cast<unsigned int>(std::clamp(std::round(cycle * look.dpi), 2.0, static_cast<double>(width)));
                const auto pixel = [&](double at) { return static_cast<UINT>(std::round(at / cycle * static_cast<double>(period))); };
                auto intervals = std::views::zip(lengths | std::views::stride(2), spans | std::views::stride(2));
                const UINT mask = std::ranges::fold_left(intervals, 0U, [&](UINT bits, const auto& interval) {
                    const auto& [span, end] = interval;
                    const UINT from = std::min(pixel(end - span), period - 1U);
                    const UINT to = std::clamp(pixel(end), from + 1U, period);
                    return bits | ((std::numeric_limits<UINT>::max() >> (width - (to - from))) << from);
                });
                return std::ranges::fold_left(std::views::indices(width) | std::views::stride(period), 0U, [mask](UINT bits, UINT index) { return bits | (mask << index); });
            };
            const UINT pattern = cycle > 0.0 ? rasterized() : std::numeric_limits<UINT>::max();
            draw_layers(pipeline, halo_of(look), Layer{.spread = 0.0F, .stroke = color, .accent = color}, [&](const Layer& layer) {
                pipeline.DrawSilhouette(&object, pixel_length(look, look.width) + layer.spread, *layer.stroke, pattern);
            });
        });
    };
    const bool faces = row.display == rhino_geometry_display_faces;
    const bool patterned = faces && solid && visible(fill) && magic_enum::enum_flags_test(row.flags, rhino_geometry_primitive_flags_pattern);
    const auto attached = [&](const List& list) { return state.lists.find(list.handle).transform([&list](const std::shared_ptr<List>& current) { return current.get() == &list; }).value_or(false); };
    const bool submitted = (patterned ? live : std::nullopt)
                               .transform([&](const List& list) {
                                   return attached(list) && draw_translucent(pipeline, [&] {
                                       return list.registration.ask(&rhino_display_callbacks::paint, reader.list().defined, reader.part(), primitive, values::argb_of(fill), &pipeline).has_value();
                                   });
                               })
                               .value_or(false);
    const auto material = solid.and_then([&](Solid& held) -> std::optional<CDisplayPipelineMaterial&> {
        return !submitted && held.material && shades(*held.material, fill, pipeline.ModelTransform()) ? std::optional<CDisplayPipelineMaterial&>{*held.material} : std::nullopt;
    });
    std::ranges::for_each(material, [&](CDisplayPipelineMaterial& prepared) {
        prepared.m_FrontMaterial.SetDiffuse(prepared.m_FrontMaterial.m_textures.Count() > 0 ? ON_Color::White : ON_Color{fill.Red(), fill.Green(), fill.Blue()});
        prepared.m_FrontMaterial.SetTransparency(fill.FractionAlpha());
    });
    const auto shaded = [&](std::invocable auto draw) { fill.FractionAlpha() > 0.0 ? draw_translucent(pipeline, draw) : std::invoke(draw); };
    const std::optional<ON_Color> wires = faces ? std::nullopt : outline;
    const auto draw_form = [&](Solid& held) {
        const auto rendered = material ? render_form(held, built.filled, document_of(reader.evaluation().view)) : std::nullopt;
        std::ranges::for_each(rendered, [&](const ON_Brep& brep) { shaded([&] { pipeline.DrawShadedBrep(&brep, &*material, &built.filled); }); });
        std::ranges::for_each(
            values::borrowed(held.form.get()), [&](const ON_Brep& form) { std::ranges::for_each(wires, [&](const ON_Color& wire) { pipeline.DrawBrep(&form, wire, 1, false, &held.wires); }); });
    };
    const auto colored = [&](std::invocable auto drawn) {
        pipeline.PushObjectColor(stroke);
        const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopObjectColor(); }};
        std::invoke(drawn);
    };
    const auto draw_model = [&] {
        geometry.visit(values::Overloaded{
            [&](const std::shared_ptr<const ON_PointCloud>& cloud) {
                std::ranges::for_each(
                    point_style(look, outline.has_value()), [&](ERhinoPointStyle shape) { pipeline.DrawPointCloud(*cloud, pixel_length(look, look.extent), shape, stroke, &built.filled); });
            },
            [&](const std::shared_ptr<const ON_Mesh>& mesh) {
                std::ranges::for_each(material,
                    [&](const CDisplayPipelineMaterial& prepared) { shaded([&] { pipeline.DrawShadedMeshes(std::array{mesh.get()}.data(), 1, &prepared, std::array{&built.filled}.data()); }); });
                std::ranges::for_each(solid, [&](Solid& held) { std::ranges::for_each(wires, [&](const ON_Color& wire) { pipeline.DrawWireframeMesh(*mesh, wire, &held.wires); }); });
            },
            [&](const std::shared_ptr<const ON_SubD>&) {
                CRhinoSubDDisplayAttributes attributes;
                std::ranges::for_each(solid, [&](const Solid& held) {
                    const auto surface = [&](const CDisplayPipelineMaterial& prepared) {
                        attributes.m_bDrawEdges = false;
                        attributes.m_bDrawSurface = true;
                        attributes.SetMaterialOverride(&prepared);
                        shaded([&] { pipeline.DrawSubD(held.subd, attributes); });
                    };
                    const auto trace = [&](const ON_Color&) {
                        attributes.m_bDrawEdges = true;
                        attributes.m_bDrawSurface = false;
                        attributes.SetMaterialOverride(nullptr);
                        colored([&] { pipeline.DrawSubD(held.subd, attributes); });
                    };
                    std::ranges::for_each(material, surface);
                    std::ranges::for_each(wires, trace);
                });
            },
            [&](const std::shared_ptr<const ON_Annotation>&) {
                std::ranges::for_each(solid, [&](const Solid& held) {
                    std::ranges::for_each(painted(look.ink, look.opacity), [&](const ON_Color& written) { pipeline.DrawAnnotation(*held.annotation, written, nullptr, &built.filled); });
                });
            },
            [&](const std::shared_ptr<const ON_TextDot>& dot) { pipeline.DrawDot(*dot, fill, ink, stroke, &built.filled); },
            [&](const std::shared_ptr<const ON_Light>& light) { pipeline.DrawLight(*light, stroke); },
            [&](const std::shared_ptr<const ON_NurbsCage>& cage) { colored([&] { pipeline.DrawNurbsCage(*cage); }); },
            [&]<values::One_of<ON_Brep, ON_Surface> Built>(const std::shared_ptr<const Built>&) { std::ranges::for_each(solid, draw_form); },
            []<values::One_of<ON_Curve, ON_Hatch> Built>(const std::shared_ptr<const Built>&) {}
        });
    };
    const auto draw_edges = [&] {
        const int bias = pipeline.ZBiasMode();
        pipeline.SetZBiasMode(ZBM_TOWARDS_CAMERA);
        const boost::scope::scope_exit restored{[&pipeline, bias] noexcept { pipeline.SetZBiasMode(bias); }};
        std::ranges::for_each(outline, [&](const ON_Color& color) {
            const Ink pen{.color = color, .spread = 0.0F, .halo = halo_of(look)};
            std::ranges::for_each(built.strokes, [&](Stroke& edge) { draw_outline(state, edge, {.span = edge.curve->Domain()}, pen, look, occlusion, view, pipeline); });
        });
    };
    const auto silhouette = [&] { std::ranges::for_each(solid, [&](Solid& held) { std::ranges::for_each(outline, [&](const ON_Color& color) { draw_silhouette(held, color); }); }); };
    const bool standard = row.display == rhino_geometry_display_default;
    const bool cached = standard && (!built.strokes.empty() || built.fill);
    cached ? draw_cache(state, reader, primitive, look, occlusion, view, pipeline) : standard || faces ? draw_model() : row.display == rhino_geometry_display_silhouette ? silhouette() : draw_edges();
}

}

auto draw(Scene& state,
    const Reader& reader,
    std::uint32_t primitive,
    std::uint32_t copy,
    const Look& look,
    Occlusion occlusion,
    const View& view,
    CRhinoDisplayPipeline& pipeline,
    std::optional<const List&> live) -> bool {
    Primitive_cache& built = reader.cache(primitive);
    return reader.rows().primitives[primitive].shape.visit(values::Overloaded{
        [&](const rhino_geometry_primitive& geometry) {
            draw_geometry(state, reader, geometry, primitive, look, occlusion, view, pipeline, live);
            return true;
        },
        [&](const rhino_label&) {
            const auto siblings = reader.rows().facts[reader.part()].primitives_on(copy);
            const bool backed = std::ranges::any_of(siblings, [&](std::uint32_t sibling) { return fills(reader.cache(sibling), look); });
            std::ranges::for_each(accepted(reader, primitive, Claim::label) | std::views::filter([copy](const Candidate& held) { return held.run == copy; }), [&](const Candidate& candidate) {
                const Run& run = *built.text->run;
                const ON_BoundingBox& box = candidate.anchor.box;
                const auto led = candidate.origin.and_then(
                    [&](const ON_2dPoint& origin) { return box.MinimumDistanceTo(ON_3dPoint{origin}) > look.row.get().gap * look.dpi ? painted(look.ink, 0.55 * look.opacity) : std::nullopt; });
                std::ranges::for_each(led, [&](const ON_Color& color) {
                    const ON_2fPoint from{*candidate.origin};
                    const ON_2fPoint to{ON_2dPoint{box.ClosestPoint(ON_3dPoint{*candidate.origin})}};
                    pipeline.Draw2dLine(from.x, from.y, to.x, to.y, color, static_cast<float>(look.dpi), RhinoDashStyle::Solid, false);
                });
                backed ? write(pipeline, run, candidate.anchor, look) : label(pipeline, run, candidate.anchor, look, reader.list().interaction.focused == reader.part(), reader.rows());
            });
            return true;
        },
        [&](const rhino_field& field) { return draw_effect(state, reader, field, look, occlusion, view, pipeline); },
        [&](const rhino_burst& burst) { return draw_effect(state, reader, burst, built.anchor, look, view, pipeline); },
        [&](const rhino_inset& inset) {
            return std::ranges::fold_left(accepted(reader, primitive, Claim::inset) | std::views::filter([copy](const Candidate& held) { return held.run == copy; }),
                true,
                [&](bool drawn, const Candidate& held) { return draw_effect(state, reader, inset, held, look, view, pipeline) && drawn; });
        },
        [&](const rhino_image& image) {
            blit(reader.rows(), image, pipeline, rectangle_of(built.image_box(view.device * pipeline.ModelTransform(), look.dpi)), look);
            return true;
        },
        [&](const rhino_uuid& item) {
            std::ranges::for_each(object_of(document_of(view), item), [&](const CRhinoObject& object) {
                const ON_Xform placed = pipeline.ModelTransform();
                pipeline.DrawObject(&object, &placed, painted(look.stroke, look.opacity).value_or(ON_Color::UnsetColor));
            });
            return true;
        },
        [](const Aperture_marker&) static { return false; },
        [](const rhino_place&) static -> bool { __builtin_verbose_trap("scene", "points draw in batches"); },
        [&](const rhino_path& path) {
            const auto panel = panel_box_of(path, built, look, view.device * pipeline.ModelTransform());
            panel ? draw_panel(pipeline, rectangle_of(*panel), look, reader.rows()) : draw_cache(state, reader, primitive, look, occlusion, view, pipeline);
            return true;
        },
        [&](const values::One_of<rhino_sector, rhino_ruler, rhino_shape> auto&) {
            draw_cache(state, reader, primitive, look, occlusion, view, pipeline);
            return true;
        }
    });
}

auto draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> points, const Look& look) -> void {
    const ON_Color clear{0, 0, 0, 255};
    const auto paint = [&](const Layer& layer) {
        const auto draw_points = [&](ERhinoPointStyle shape) {
            pipeline.DrawPoints(static_cast<int>(points.size()),
                points.data(),
                shape,
                layer.stroke.value_or(clear),
                layer.accent.value_or(clear),
                pixel_length(look, look.extent) + layer.spread,
                pixel_length(look, look.width) + layer.spread,
                std::max(pixel_length(look, look.inner) - layer.spread, 0.0F),
                look.row.get().point_rotation,
                true,
                false);
        };
        std::ranges::for_each(point_style(look, layer.stroke || layer.accent), draw_points);
    };
    draw_layers(pipeline, halo_of(look), {.spread = 0.0F, .stroke = painted(look.stroke, look.opacity), .accent = painted(look.fill, look.opacity)}, paint);
}

}
