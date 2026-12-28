#include "fills.hpp"

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <cmath>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "layers.hpp"
#include "primitives.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/geometry.hpp"
#include "rhino/identities.h"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/motion/scalars.hpp"
#include "rhino/widgets/styles/styles.hpp"
#include "strokes.hpp"

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILLS]

auto gradient_of(const Reader& reader, rhino_range fill) -> std::optional<Gradient> {
    const std::span<const rhino_gradient> stated = slice(reader.rows().gradients, fill);
    const auto decoded = [&reader](const rhino_gradient& gradient) {
        auto stops = values::simple_array_of(slice(reader.rows().stops, gradient.stops),
            [&reader](const rhino_stop& stop) { return ON_ColorStop{color_at(reader, stop.color_components, stop.color), evaluate(reader, stop.position)}; });
        const auto sorted = [&] {
            std::ranges::stable_sort(std::span{*stops}, {}, &ON_ColorStop::m_position);
            return Gradient{
                .type = static_cast<ON_GradientType>(gradient.type),
                .stops = std::move(*stops),
                .from = place_of(reader, gradient.from),
                .to = place_of(reader, gradient.to),
                .repeat = evaluate(reader, gradient.repeat)
            };
        };
        return stops && stops->Count() > 0 && std::ranges::all_of(*stops, ON_IsValid, &ON_ColorStop::m_position) ? std::optional{sorted()} : std::nullopt;
    };
    return stated.empty() ? std::nullopt : decoded(stated.front());
}

auto gradient_of(const ON_Hatch& hatch) -> std::optional<Gradient> {
    Gradient gradient{.type = hatch.GetGradientType(), .stops = {}, .from = ON_3dPoint::UnsetPoint, .to = ON_3dPoint::UnsetPoint, .repeat = hatch.GetGradientRepeat()};
    const auto read = [&] {
        hatch.GetGradientColors(gradient.stops);
        hatch.GetGradientEndPoints(gradient.from, gradient.to);
        const bool ordered = std::ranges::all_of(gradient.stops, ON_IsValid, &ON_ColorStop::m_position) && std::ranges::is_sorted(gradient.stops, {}, &ON_ColorStop::m_position);
        return ordered && gradient.stops.Count() > 0 ? std::optional{std::move(gradient)} : std::nullopt;
    };
    return gradient.type == ON_GradientType::Linear || gradient.type == ON_GradientType::Radial ? read() : std::nullopt;
}

auto fill_of(const ON_Plane& plane, std::span<const Stroke> loops) -> std::unique_ptr<ON_Hatch, std::default_delete<ON_Object>> {
    ON_SimpleArray<const ON_Curve*> curves;
    std::unique_ptr<ON_Hatch, std::default_delete<ON_Object>> hatch = std::make_unique<ON_Hatch>();
    hatch->SetPlane(plane);
    return values::assign_range(curves, loops | std::views::transform(&Stroke::curve), &decltype(Stroke::curve)::get) && hatch->ReplaceLoops(curves) ? std::move(hatch) : nullptr;
}

auto ramp_of(const Primitive_cache& built [[clang::lifetimebound]], const Resolved_style& style) -> std::optional<const Gradient&> {
    const auto shown = [&](const Gradient& ramp) {
        const bool radial = ramp.type == ON_GradientType::Radial;
        const bool supported = radial || ramp.type == ON_GradientType::Linear;
        const bool spatial = ramp.from.IsValid() && ramp.to.IsValid() && ON_IsValidPositiveNumber(ramp.from.DistanceTo(ramp.to));
        const bool usable = ramp.stops.Count() == 1 || spatial || (!built.fill && !radial);
        const auto visible_stop = [&](const ON_ColorStop& stop) { return painted(stop.m_color, style.opacity).has_value(); };
        return supported && usable && std::isfinite(static_cast<float>(ramp.repeat)) && std::ranges::any_of(ramp.stops, visible_stop);
    };
    return built.gradient && shown(*built.gradient) ? std::optional<const Gradient&>{*built.gradient} : std::nullopt;
}

auto panel_box_of(const rhino_path& path, const Primitive_cache& built, const Resolved_style& style, const ON_Xform& device) -> std::optional<ON_BoundingBox> {
    ON_BoundingBox box = built.bounds;
    const bool screen = magic_enum::enum_flags_test(path.flags, rhino_path_flags_screen_rectangle) && !ramp_of(built, style);
    return screen && box.Transform(device) ? valid(box) : std::nullopt;
}

auto fills(const Primitive_cache& built, const Resolved_style& style) -> bool { return built.fill && (painted(style.fill, style.opacity) || ramp_of(built, style)); }

auto outlined(std::optional<Stroke> stroke) -> Primitive_cache {
    ON_Plane plane;
    const bool planar = stroke && stroke->curve->IsClosed() && stroke->curve->IsPlanar(&plane);
    std::vector<Stroke> strokes = gathered(std::move(stroke));
    auto fill = planar ? fill_of(plane, strokes) : nullptr;
    return {.strokes = std::move(strokes), .fill = std::move(fill)};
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

// --- [DRAWING]

auto draw_fill(CRhinoDisplayPipeline& pipeline, Primitive_cache& built, std::optional<const Gradient&> ramp, const Resolved_style& style) -> void {
    const auto flat = [&](const ON_Color& color) {
        const auto draw = [&] { pipeline.DrawHatch(*built.fill, 0.0F, color, ON_Color::UnsetColor, &built.filled); };
        color.Alpha() > 0 ? draw_translucent(pipeline, draw) : draw();
    };
    const auto gradient = [&](const Gradient& paint) {
        const auto stops = faded(paint.stops, style.opacity);
        const auto draw = [&] {
            pipeline.DrawHatch(*built.fill, 0.0F, stops.Count(), stops.Array(), paint.from, paint.to, paint.type, static_cast<float>(paint.repeat), ON_Color::UnsetColor, &built.filled);
        };
        std::ranges::any_of(stops, [](const ON_ColorStop& stop) static { return stop.m_color.Alpha() > 0; }) ? draw_translucent(pipeline, draw) : draw();
    };
    const auto solid = [&] {
        const auto color = ramp.transform([&](const Gradient& paint) { return with_opacity(paint.stops[0].m_color, style.opacity); }).or_else([&] { return painted(style.fill, style.opacity); });
        std::ranges::for_each(color, flat);
    };
    ramp && ramp->stops.Count() > 1 ? gradient(*ramp) : solid();
}

namespace {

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

}

auto draw_hatch(CRhinoDisplayPipeline& pipeline, Primitive_cache& built, const Primitive& row, std::optional<const Gradient&> ramp, const Resolved_style& style, const View& view) -> void {
    const ON_Plane& plane = built.fill->Plane();
    const ON_Xform device = view.device * pipeline.ModelTransform();
    const double cosine = std::cos(row.hatch_angle);
    const double sine = std::sin(row.hatch_angle);
    const float width = pixel_length(style, style.width);
    const auto pitch_at = [&](const ON_3dPoint& screen) {
        const ON_2dVector tangent = screen_rate(device, plane.origin, screen, cosine * plane.xaxis + sine * plane.yaxis).UnitVector();
        const ON_2dVector normal{tangent.y, -tangent.x};
        const ON_2dVector across = screen_rate(device, plane.origin, screen, cosine * plane.yaxis - sine * plane.xaxis);
        const double scale = std::abs(normal * across);
        return ON_IsValidPositiveNumber(scale) ? std::optional{row.hatch_pitch * style.dpi / scale} : std::nullopt;
    };
    const auto graded = [&](const ON_Hatch& hatch, const Gradient& paint) {
        std::ranges::for_each(
            pattern_lines(*built.hatch, hatch), [&](const ON_SimpleArray<ON_Line>& lines) { draw_gradient_lines(pipeline, std::span{lines}, width, paint, faded(paint.stops, style.opacity)); });
    };
    const auto plain = [&](const ON_Hatch& hatch) {
        const auto ink =
            ramp.transform([&](const Gradient& paint) { return with_opacity(paint.stops[0].m_color, style.opacity); }).or_else([&] { return painted(style.fill, style.opacity); }).or_else([&] {
                return painted(style.stroke, style.opacity);
            });
        std::ranges::for_each(ink, [&](const ON_Color& color) { pipeline.Engine()->DrawHatch(hatch, built.hatch.get(), width, color, ON_Color::UnsetColor, &built.filled); });
    };
    const auto spacing = width > 0.0F ? projected(device, plane.origin).and_then(pitch_at) : std::nullopt;
    std::ranges::for_each(spacing, [&](double pitch) {
        const ON_Hatch& hatch = hatch_at(built, pitch);
        draw_translucent(pipeline, [&] { ramp && ramp->stops.Count() > 1 ? graded(hatch, *ramp) : plain(hatch); });
    });
}

}
