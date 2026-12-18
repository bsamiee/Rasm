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

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto skip = [] static noexcept {};

// --- [MODELS] --------------------------------------------------------------------------

struct Halo {
    ON_Color color;
    float spread;
};

struct Layer {
    float spread;
    std::optional<ON_Color> stroke;
    std::optional<ON_Color> accent;
};

struct Ink {
    ON_Color color;
    float spread;
    std::optional<Halo> halo;
};

struct Head {
    ON_Xform transform;
    double trim{};
};

struct Shaft_span {
    ON_Interval span;
    ON_Interval fraction;
};

struct Leader {
    ON_2dPoint origin;
    ON_Color color;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GRADIENTS]

auto active_gradient(const std::optional<Primitive_cache::Gradient>& gradient) -> std::optional<const Primitive_cache::Gradient&> {
    return gradient.and_then([](const Primitive_cache::Gradient& held) -> std::optional<const Primitive_cache::Gradient&> {
        const bool linear = held.type == ON_GradientType::Linear;
        const bool radial = held.type == ON_GradientType::Radial && held.from.IsValid() && held.to.IsValid() && held.from != held.to;
        return (linear || radial) && held.stops.Count() > 0 ? std::optional<const Primitive_cache::Gradient&>{held} : std::nullopt;
    });
}

auto repeated_position(double along, double repeat) -> double {
    const double factor = std::abs(repeat);
    const auto folded = [&] {
        const double period = repeat > 0.0 ? 2.0 : 1.0;
        const double turn = std::fmod(along * factor, period);
        const double span = std::abs(turn);
        return repeat > 0.0 ? std::min(span, period - span) : turn < 0.0 ? turn + period : turn;
    };
    return factor > 1.0 ? folded() : along;
}

auto sample_gradient(const Primitive_cache::Gradient& gradient, double along, const ON_3dPoint& point, double opacity) -> ON_Color {
    const double coord = gradient.type == ON_GradientType::Radial ? point.DistanceTo(gradient.from) / gradient.from.DistanceTo(gradient.to) : along;
    const double position = repeated_position(coord, gradient.repeat);
    const std::span<const ON_ColorStop> stops{gradient.stops};
    const auto found = std::ranges::partition_point(stops, [position](const ON_ColorStop& stop) { return stop.m_position < position; });
    const auto blended = [&] {
        const ON_ColorStop& lower = *std::prev(found);
        const ON_ColorStop& upper = *found;
        const double span = upper.m_position - lower.m_position;
        const double ratio = span > 0.0 ? std::clamp((position - lower.m_position) / span, 0.0, 1.0) : 0.0;
        ON_4fColor mixed{lower.m_color};
        mixed.BlendTo(static_cast<float>(ratio), ON_4fColor{upper.m_color});
        return static_cast<ON_Color>(mixed);
    };
    const ON_Color base = found == stops.begin() ? stops.front().m_color : found == stops.end() ? stops.back().m_color : blended();
    return with_opacity(base, opacity);
}

// --- [HEADS]

auto base_of(Scene& state, ON_Arrowhead::arrow_type type) -> std::optional<double> {
    const auto measure = [type] {
        ON_2dPointArray outline;
        const auto corners = static_cast<int>(ON_Arrowhead::GetPoints(type, outline));
        return std::ranges::fold_left(std::views::indices(corners), std::optional<double>{}, [&](std::optional<double> base, int at) {
            const ON_Line edge{outline[at], outline[(at + 1) % corners]};
            double along = 0.0;
            return ON_Intersect(edge, ON_zx_plane, &along) && ON_Interval::ZeroToOne.Includes(along) ? std::optional{std::min(edge.PointAt(along).x, base.value_or(0.0))} : base;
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
        const ON_3dVector side = ON_CrossProduct(pipeline.VP().CameraZ(), along);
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
    const bool headed = ON_IsValidPositiveNumber(extent) && stroke.length && ON_IsValidPositiveNumber(*stroke.length);
    const auto head = [&](unsigned int end) { return headed ? head_at(state, pipeline, stroke, end, extent) : std::nullopt; };
    return {head(0U), head(1U)};
}

auto shaft_of(Stroke& stroke, const std::array<std::optional<Head>, 2>& heads) -> std::optional<Shaft_span> {
    const auto trim = [](const std::optional<Head>& head) static { return static_cast<float>(head.value_or(Head{}).trim); };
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
    return heads[0] || heads[1] ? trimmed_shaft() : std::optional{Shaft_span{.span = stroke.curve->Domain(), .fraction = ON_Interval::ZeroToOne}};
}

// --- [DRAWING]

auto thickness_of(const Ink& ink, const Look& look) -> float { return static_cast<float>(look.width * look.dpi) + ink.spread; }

auto trace_of(std::span<const ON_Line> lines, ON_Interval fraction, const Ink& ink, std::optional<const Primitive_cache::Gradient&> gradient) -> Trace {
    const bool haloed = ink.spread > 0.0F;
    return {
        .lines = lines,
        .fraction = fraction,
        .ink = haloed ? std::nullopt : std::optional{ink.color},
        .gradient = haloed ? std::nullopt : gradient,
        .halo = haloed ? std::optional{ink.color} : ink.halo.transform(&Halo::color)
    };
}

auto halo_of(const Look& look) -> std::optional<Halo> {
    const auto spread = static_cast<float>(2.0 * look.halo_width * look.dpi);
    return painted(look.halo, spread > 0.0F ? look.opacity : 0.0).transform([spread](const ON_Color& color) { return Halo{.color = color, .spread = spread}; });
}

auto draw_layers(CRhinoDisplayPipeline& pipeline, const std::optional<Halo>& halo, const Layer& base, std::invocable<const Layer&> auto drawn) -> void {
    std::ranges::for_each(halo, [&](const Halo& held) {
        pipeline.PushDepthWriting(false);
        const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopDepthWriting(); }};
        std::invoke(drawn, Layer{.spread = held.spread, .stroke = held.color, .accent = held.color});
    });
    std::invoke(drawn, base);
}

auto draw_fill(CRhinoDisplayPipeline& pipeline, const ON_Hatch& hatch, ON_Color fill, double opacity, CRhinoCacheHandle& cache) -> void {
    const ON_GradientType type = hatch.GetGradientType();
    const auto flat = [&](ON_Color color) { pipeline.DrawHatch(hatch, 0.0F, color, ON_Color::UnsetColor, &cache); };
    const auto gradient = [&] {
        ON_SimpleArray<ON_ColorStop> stops;
        ON_3dPoint from = ON_3dPoint::UnsetPoint;
        ON_3dPoint to = ON_3dPoint::UnsetPoint;
        hatch.GetGradientColors(stops);
        hatch.GetGradientEndPoints(from, to);
        const auto shaded = [&] {
            std::ranges::for_each(stops, [opacity](ON_ColorStop& stop) { stop.m_color = with_opacity(stop.m_color, opacity); });
            pipeline.DrawHatch(hatch, 0.0F, stops.Count(), stops.Array(), from, to, type, static_cast<float>(hatch.GetGradientRepeat()), ON_Color::UnsetColor, &cache);
        };
        stops.Count() >= 2 && from.IsValid() && to.IsValid() && from != to ? shaded() : flat(stops.Count() == 0 ? fill : with_opacity(stops[0].m_color, opacity));
    };
    type == ON_GradientType::Linear || type == ON_GradientType::Radial ? gradient() : flat(fill);
}

auto point_style(const Look& look, bool visible) -> std::optional<ERhinoPointStyle> {
    const auto style = point_styles.decode(look.row.get().point_style);
    return visible && style ? std::optional{*style} : std::nullopt;
}

auto draw_curve(CRhinoDisplayPipeline& pipeline, const ON_Curve& curve, const Ink& ink, const Look& look, std::optional<CRhinoCacheHandle&> cache) -> void {
    const std::array pattern{static_cast<float>(look.dash_on * look.dpi), static_cast<float>(look.dash_off * look.dpi)};
    const bool dashed = pattern[0] > 0.0F && pattern[1] > 0.0F;
    const float thickness = thickness_of(ink, look);
    const rhino_style& row = look.row;
    const bool tapered = magic_enum::enum_flags_test(row.flags, rhino_style_flags_taper);
    const auto scale = static_cast<float>(look.dpi);
    const rhino_pen stated{
        .pattern = dashed ? pattern.data() : nullptr,
        .pattern_count = dashed ? pattern.size() : 0U,
        .color = {.argb = values::argb_of(ink.color)},
        .halo = {.argb = ink.halo ? values::argb_of(ink.halo->color) : 0U},
        .cap = std::to_underlying(dashed ? ON::LineCapStyle::Flat : ON::LineCapStyle::Round),
        .join = std::to_underlying(ON::LineJoinStyle::Round),
        .thickness_space = std::to_underlying(ON::coordinate_system::screen_cs),
        .pattern_offset = 0.0F,
        .pattern_scale = 1.0F,
        .thickness = thickness,
        .taper_position = row.taper_position,
        .taper_thickness = tapered ? (scale * row.taper_thickness) + ink.spread : -1.0F,
        .end_thickness = tapered ? (scale * row.end_thickness) + ink.spread : -1.0F,
        .halo_thickness = ink.halo ? ink.halo->spread : 0.0F,
        .pattern_by_segment = false,
        .pattern_autoscale = false,
        .pattern_world_lengths = false,
        .reserved = {}
    };
    const auto styled = (dashed || ink.halo || tapered) && pipeline.Engine() != nullptr ? viewport::make_pen(stated).value_or(nullptr) : nullptr;
    auto* const handle = cache ? &*cache : nullptr;
    styled ? pipeline.Engine()->DrawCurve(curve, *styled, handle) : pipeline.DrawCurve(curve, ink.color, thickness, handle);
}

auto draw_gradient_fallback(CRhinoDisplayPipeline& pipeline, Stroke& stroke, const Shaft_span& shaft, const Ink& ink, const Primitive_cache::Gradient& grad, const Look& look) -> bool {
    const std::span<const ON_Line> segments = stroke.lines(shaft.span);
    const float thickness = thickness_of(ink, look);
    const auto render = [&] -> bool {
        ON_SimpleArray<ON_ColorStop> stops{grad.stops};
        std::ranges::for_each(stops, [&look](ON_ColorStop& stop) { stop.m_color = with_opacity(stop.m_color, look.opacity); });
        const auto draw_flat = [&] {
            const ON_Color solid = stops[0].m_color;
            shaft.span == stroke.curve->Domain() ? pipeline.DrawCurve(*stroke.curve, solid, thickness, nullptr)
                                                 : pipeline.DrawCurve(ON_CurveProxy{stroke.curve.get(), shaft.span}, solid, thickness, nullptr);
            return true;
        };
        const auto draw_single = [&] {
            pipeline.DrawLines(
                static_cast<int>(segments.size()), segments.data(), thickness, stops.Count(), stops.Array(), grad.from, grad.to, grad.type, static_cast<float>(grad.repeat), &stroke.cache);
            return true;
        };
        const auto draw_along = [&] {
            std::vector<double> lengths(segments.size() + 1U);
            std::transform_inclusive_scan(segments.begin(), segments.end(), std::next(lengths.begin()), std::plus{}, [](const ON_Line& line) { return line.Length(); }, 0.0);
            const double total = lengths.back();
            const auto emit_chords = [&] {
                const auto parameters = lengths | std::views::transform([&](double length) { return std::lerp(shaft.fraction.Min(), shaft.fraction.Max(), length / total); });
                std::ranges::for_each(std::views::zip(segments, parameters | std::views::pairwise) | std::views::filter([](const auto& entry) static {
                    const auto& [line, span] = entry;
                    const auto [start_u, end_u] = span;
                    return end_u > start_u && line.Length() > ON_ZERO_TOLERANCE;
                }),
                    [&](const auto& entry) {
                        const auto& [line, span] = entry;
                        const auto [start_u, end_u] = span;
                        const double delta_u = end_u - start_u;
                        const ON_3dVector delta = line.to - line.from;
                        const ON_3dPoint from = line.from - ((start_u / delta_u) * delta);
                        const ON_3dPoint to = line.from + (((1.0 - start_u) / delta_u) * delta);
                        pipeline.DrawLines(
                            1, &line, thickness, stops.Count(), stops.Array(), from, to, ON_GradientType::Linear, static_cast<float>(grad.repeat), segments.size() == 1U ? &stroke.cache : nullptr);
                    });
                return true;
            };
            return total > 0.0 && std::isfinite(total) && emit_chords();
        };
        return stops.Count() == 1 ? draw_flat() : grad.type == ON_GradientType::Radial ? draw_single() : draw_along();
    };
    return !segments.empty() && render();
}

auto draw_cache(Scene& state, const Reader& reader, std::uint32_t primitive, const Look& look, Occlusion occlusion, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    Primitive_cache& built = reader.cache(primitive);
    const double extent = look.extent * look.dpi;
    const auto halo = halo_of(look);
    const auto fill = built.fill ? painted(look.fill, look.opacity) : std::nullopt;
    const bool patterned = built.hatch != nullptr && pipeline.Engine() != nullptr;
    const auto gradient = fill && !patterned ? std::nullopt : active_gradient(built.gradient);
    const auto base_stroke = painted(look.stroke, look.opacity).or_else([&] {
        return gradient.and_then([&](const Primitive_cache::Gradient& grad) -> std::optional<ON_Color> {
            const bool shown = std::ranges::any_of(std::span{grad.stops}, [&](const ON_ColorStop& stop) { return visible(with_opacity(stop.m_color, look.opacity)); });
            return shown ? std::optional{with_opacity(grad.stops[0].m_color, look.opacity)} : std::nullopt;
        });
    });
    const Layer base{.spread = 0.0F, .stroke = base_stroke, .accent = painted(look.ink, look.opacity)};
    const auto ruler = as<rhino_ruler>(reader.rows().primitives[primitive]);
    const bool grid = ruler && magic_enum::enum_flags_test(ruler->flags, rhino_ruler_flags_grid);
    const auto ruler_marks = ruler ? std::optional<const Marks&>{marks_of(reader, primitive, view, pipeline)} : std::nullopt;
    const auto ruler_ticks = ruler_marks.and_then([](const Marks& held) -> std::optional<const Marks&> { return !held.lines.empty() ? std::optional<const Marks&>{held} : std::nullopt; });
    const bool additive = magic_enum::enum_flags_test(look.row.get().flags, rhino_style_flags_add);
    const bool layered = additive || gradient.has_value() || built.strokes.size() > 1U || ruler_ticks.has_value();
    const auto heads_for = [&](const Stroke& stroke) { return heads_of(state, pipeline, stroke, extent); };
    const auto trace = [&](const Layer& layer) {
        const auto inked = [&](const ON_Color& color) { return Ink{.color = color, .spread = layer.spread, .halo = layered ? std::nullopt : halo}; };
        const auto ink_for = [&](bool accent, const std::optional<ON_Color>& color) {
            return !grid && std::ranges::contains(built.strokes, accent, &Stroke::inked) ? color.transform(inked) : std::nullopt;
        };
        const std::array inks{ink_for(false, layer.stroke), ink_for(true, layer.accent)};
        const auto outline = [&](Stroke& stroke, const Ink& ink) {
            const ON_Interval domain = stroke.curve->Domain();
            std::ranges::for_each(shaft_of(stroke, heads_for(stroke)), [&](const Shaft_span& shaft) {
                const auto shaded = layer.spread == 0.0F ? gradient : std::nullopt;
                const bool drawn = draw_stroke(state, trace_of(stroke.lines(shaft.span), shaft.fraction, ink, shaded), look, occlusion, view, pipeline)
                                   || (shaded && draw_gradient_fallback(pipeline, stroke, shaft, ink, *shaded, look));
                const auto plain = [&] {
                    shaft.span == domain ? draw_curve(pipeline, *stroke.curve, ink, look, shaded ? std::nullopt : std::optional<CRhinoCacheHandle&>{stroke.cache})
                                         : draw_curve(pipeline, ON_CurveProxy{stroke.curve.get(), shaft.span}, ink, look, std::nullopt);
                };
                drawn ? skip() : plain();
            });
        };
        std::ranges::for_each(ruler_ticks, [&](const Marks& held) {
            const float thickness = static_cast<float>(look.width * look.dpi) + layer.spread;
            std::ranges::for_each(values::borrowed(pipeline.Engine()), [&](CRhinoDisplayEngine& engine) {
                const auto draw_gradient_ticks = [&](const Primitive_cache::Gradient& grad) {
                    std::ranges::for_each(std::views::zip(held.lines, held.line_positions), [&](const auto& entry) {
                        const auto& [line, along] = entry;
                        engine.DrawLinesNoClip(1, &line, sample_gradient(grad, along, line.from, look.opacity), thickness);
                    });
                };
                const auto draw_solid_ticks = [&] {
                    std::ranges::for_each(layer.stroke, [&](const ON_Color& color) { engine.DrawLinesNoClip(static_cast<int>(held.lines.size()), held.lines.data(), color, thickness); });
                };
                const auto draw_grid = [&] {
                    const ON_Xform screen = view.device * pipeline.ModelTransform();
                    const auto pointer = reader.list().interaction.pointer;
                    std::ranges::for_each(std::views::zip(held.lines, held.major), [&](const auto& tick) {
                        const auto& [line, major] = tick;
                        const double radius = (major ? ruler->major_reach : ruler->minor_reach) * look.dpi;
                        const float width = major ? thickness : static_cast<float>(ruler->minor_width * look.dpi) + layer.spread;
                        const double length = ON_2dPoint{screen * line.from}.DistanceTo(ON_2dPoint{screen * line.to});
                        const int segments = pointer ? static_cast<int>(std::clamp(std::ceil(length / (ruler->tick_spacing * look.dpi)), 1.0, 64.0)) : 1;
                        std::ranges::for_each(major ? layer.stroke : layer.accent, [&](const ON_Color& color) {
                            std::ranges::for_each(std::views::indices(segments), [&](int index) {
                                const ON_Line piece{line.PointAt(static_cast<double>(index) / segments), line.PointAt(static_cast<double>(index + 1) / segments)};
                                const double distance = pointer.transform([&](const ON_2dPoint& at) { return at.DistanceTo(ON_2dPoint{screen * piece.PointAt(0.5)}) / radius; }).value_or(0.0);
                                std::ranges::for_each(painted(color, std::exp(-distance * distance)), [&](const ON_Color& tint) { engine.DrawLinesNoClip(1, &piece, tint, width); });
                            });
                        });
                    });
                };
                grid ? draw_grid() : layer.spread == 0.0F && gradient ? draw_gradient_ticks(*gradient) : draw_solid_ticks();
            });
        });
        std::ranges::for_each(built.strokes, [&](Stroke& stroke) { std::ranges::for_each(inks[stroke.inked ? 1U : 0U], [&](const Ink& ink) { outline(stroke, ink); }); });
    };
    const auto draw_heads = [&](Stroke& stroke, const std::optional<ON_Color>& fallback) {
        const auto heads = heads_for(stroke);
        std::ranges::for_each(std::views::indices(heads.size()), [&](std::size_t end) {
            std::ranges::for_each(heads[end], [&](const Head& head) {
                const auto color = gradient
                                       .transform([&](const Primitive_cache::Gradient& grad) {
                                           return sample_gradient(grad, static_cast<double>(end), stroke.curve->PointAt(stroke.curve->Domain()[static_cast<int>(end)]), look.opacity);
                                       })
                                       .or_else([&] { return fallback; });
                std::ranges::for_each(color, [&](const ON_Color& tint) {
                    ON_Arrowhead arrowhead;
                    arrowhead.SetArrowheadType(stroke.heads[end]);
                    pipeline.DrawAnnotationArrowhead(arrowhead, head.transform, tint, &stroke.head_caches[end]);
                });
            });
        });
    };
    const auto draw_hatched = [&] {
        std::ranges::for_each(values::borrowed(pipeline.Engine()), [&](CRhinoDisplayEngine& engine) {
            double pixels{};
            const ON_Xform model = pipeline.ModelTransform();
            const ON_Plane& plane = built.fill->Plane();
            const double scale = (model * plane.yaxis).Length();
            const auto pitch = pipeline.VP().GetWorldToScreenScale(model * plane.origin, &pixels) && ON_IsValidPositiveNumber(pixels * scale)
                                   ? std::optional{reader.rows().primitives[primitive].hatch_pitch * look.dpi / (pixels * scale)}
                                   : std::nullopt;
            std::ranges::for_each(pitch, [&](double spacing) {
                const auto rescale = [&] {
                    built.filled.Reset();
                    built.fill->SetPatternScale(spacing);
                };
                equal(spacing, built.fill->PatternScale()) ? skip() : rescale();
                std::ranges::for_each(fill.or_else([&] { return base.stroke; }),
                    [&](const ON_Color& color) { engine.DrawHatch(*built.fill, built.hatch.get(), static_cast<float>(look.width * look.dpi), color, ON_Color::UnsetColor, &built.filled); });
            });
        });
    };
    const auto draw_solid_fill = [&] { std::ranges::for_each(fill, [&](const ON_Color& color) { draw_fill(pipeline, *built.fill, color, look.opacity, built.filled); }); };
    patterned ? draw_hatched() : draw_solid_fill();
    std::ranges::for_each(ruler_marks, [&](const Marks& held) {
        std::ranges::for_each(held.cells, [&](const Ruler_cell& cell) {
            const ON_3dPoint center = 0.25 * (cell.corners[0] + cell.corners[1] + cell.corners[2] + cell.corners[3]);
            const auto tint = gradient.transform([&](const Primitive_cache::Gradient& grad) { return sample_gradient(grad, cell.along, center, look.opacity); }).or_else([&] { return base.stroke; });
            std::ranges::for_each(tint, [&](const ON_Color& color) { pipeline.DrawPolygon(cell.corners.data(), static_cast<int>(cell.corners.size()), color, true); });
        });
    });
    draw_layers(pipeline, layered ? halo : std::nullopt, base, trace);
    std::ranges::for_each(built.strokes, [&](Stroke& stroke) { draw_heads(stroke, stroke.inked ? base.accent : base.stroke); });
}

auto draw_geometry(
    Scene& state, const Reader& reader, const rhino_geometry_primitive& row, Primitive_cache& built, const Look& look, Occlusion occlusion, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    const Geometry& geometry = reader.rows().geometries[row.geometry];
    const ON_Color fill = with_opacity(look.fill, look.opacity);
    const ON_Color stroke = with_opacity(look.stroke, look.opacity);
    const ON_Color ink = with_opacity(look.ink, look.opacity);
    const auto outline = look.width > 0.0 ? painted(look.stroke, look.opacity) : std::nullopt;
    const auto solid = values::borrowed(built.solid.get());
    const auto drew_silhouette = [&] {
        const auto draw = [&](Solid& held, const ON_Color& color) {
            const auto create = [&] {
                const auto prior = held.rendered.transform([](const Render_form& rendered) { return rendered.parameters; });
                const auto form = render_form(held, built.filled, document_of(reader.evaluation()));
                const auto current = held.rendered.transform([](const Render_form& rendered) { return rendered.parameters; });
                const auto renew = [&](const ON_Brep& source) {
                    auto object = std::make_unique<CRhinoBrepObject>();
                    auto copy = std::make_unique<ON_Brep>(source);
                    object->SetBrep(copy.release());
                    held.silhouette = std::move(object);
                };
                !held.silhouette || prior != current ? static_cast<void>(std::ranges::for_each(form, renew)) : static_cast<void>(0);
            };
            held.form ? create() : static_cast<void>(0);
            const auto drawn = [&](const Layer& layer) {
                const auto period = static_cast<unsigned int>(std::clamp(std::round((look.dash_on + look.dash_off) * look.dpi), 2.0, 32.0));
                const auto dash = static_cast<unsigned int>(std::clamp(std::round(look.dash_on * look.dpi), 1.0, static_cast<double>(period - 1U)));
                const unsigned int all = std::numeric_limits<unsigned int>::max();
                const unsigned int pattern =
                    look.dash_on > 0.0 && look.dash_off > 0.0
                        ? std::ranges::fold_left(std::views::indices(32U), 0U, [&](unsigned int bits, unsigned int index) { return bits | ((index % period < dash ? 1U : 0U) << index); })
                        : all;
                pipeline.DrawSilhouette(held.silhouette.get(), static_cast<float>(look.width * look.dpi) + layer.spread, *layer.stroke, pattern);
            };
            held.silhouette ? draw_layers(pipeline, halo_of(look), Layer{.spread = 0.0F, .stroke = color, .accent = color}, drawn) : static_cast<void>(0);
        };
        std::ranges::for_each(solid, [&](Solid& held) { std::ranges::for_each(outline, [&](const ON_Color& color) { draw(held, color); }); });
    };
    const auto material = solid.and_then([&](Solid& held) -> std::optional<CDisplayPipelineMaterial&> {
        return held.material && shades(*held.material, fill, pipeline.ModelTransform()) ? std::optional<CDisplayPipelineMaterial&>{*held.material} : std::nullopt;
    });
    std::ranges::for_each(material, [&](CDisplayPipelineMaterial& prepared) {
        prepared.m_FrontMaterial.SetDiffuse(prepared.m_FrontMaterial.m_textures.Count() > 0 ? ON_Color::White : ON_Color{fill.Red(), fill.Green(), fill.Blue()});
        prepared.m_FrontMaterial.SetTransparency(fill.FractionAlpha());
    });
    const auto shaded = [&](std::invocable auto draw) {
        const auto translucent = [&] {
            pipeline.PushDepthWriting(false);
            const boost::scope::scope_exit depth{[&pipeline] noexcept { pipeline.PopDepthWriting(); }};
            std::invoke(draw);
        };
        fill.FractionAlpha() > 0.0 ? translucent() : std::invoke(draw);
    };
    const bool faces = row.display == rhino_geometry_display_faces;
    const std::optional<ON_Color> wires = faces ? std::nullopt : outline;
    const auto draw_form = [&](Solid& held) {
        const auto rendered = material ? render_form(held, built.filled, document_of(reader.evaluation())) : std::nullopt;
        std::ranges::for_each(rendered, [&](const ON_Brep& brep) { shaded([&] { pipeline.DrawShadedBrep(&brep, &*material, &built.filled); }); });
        std::ranges::for_each(
            values::borrowed(held.form.get()), [&](const ON_Brep& form) { std::ranges::for_each(wires, [&](const ON_Color& wire) { pipeline.DrawBrep(&form, wire, 1, false, &held.wires); }); });
    };
    const auto colored = [&](std::invocable auto drawn) {
        pipeline.PushObjectColor(stroke);
        const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopObjectColor(); }};
        std::invoke(drawn);
    };
    const auto drew_model = [&] {
        geometry.visit(values::Overloaded{
            [&](const std::shared_ptr<const ON_PointCloud>& cloud) {
                std::ranges::for_each(
                    point_style(look, outline.has_value()), [&](ERhinoPointStyle shape) { pipeline.DrawPointCloud(*cloud, static_cast<float>(look.extent * look.dpi), shape, stroke, &built.filled); });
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
    const auto drew_edges = [&] {
        const int bias = pipeline.ZBiasMode();
        pipeline.SetZBiasMode(ZBM_TOWARDS_CAMERA);
        const boost::scope::scope_exit restored{[&pipeline, bias] noexcept { pipeline.SetZBiasMode(bias); }};
        std::ranges::for_each(outline, [&](const ON_Color& color) {
            const Ink pen{.color = color, .spread = 0.0F, .halo = halo_of(look)};
            std::ranges::for_each(built.strokes, [&](Stroke& edge) {
                const ON_Interval domain = edge.curve->Domain();
                draw_stroke(state, trace_of(edge.lines(domain), ON_Interval::ZeroToOne, pen, std::nullopt), look, occlusion, view, pipeline) ? skip()
                                                                                                                                             : draw_curve(pipeline, *edge.curve, pen, look, edge.cache);
            });
        });
    };
    switch (row.display) {
    case rhino_geometry_display_default:
    case rhino_geometry_display_faces:
        drew_model();
        break;
    case rhino_geometry_display_silhouette:
        drew_silhouette();
        break;
    case rhino_geometry_display_edges:
    case rhino_geometry_display_boundary:
    case rhino_geometry_display_features:
        drew_edges();
        break;
    }
}

}

// --- [PRIMITIVES]

auto draw(Scene& state, const Reader& reader, std::uint32_t primitive, std::uint32_t copy, const Look& look, Occlusion occlusion, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    Primitive_cache& built = reader.cache(primitive);
    reader.rows().primitives[primitive].shape.visit(values::Overloaded{
        [&](const rhino_geometry_primitive& geometry) {
            geometry.display == rhino_geometry_display_default ? draw_cache(state, reader, primitive, look, occlusion, view, pipeline) : skip();
            draw_geometry(state, reader, geometry, built, look, occlusion, view, pipeline);
        },
        [&](const rhino_label&) {
            const bool backed = std::ranges::any_of(indices_of(reader.row().primitives), [&reader](std::uint32_t sibling) { return reader.cache(sibling).fill != nullptr; });
            std::ranges::for_each(accepted(reader, primitive, Claim::label), [&](const Candidate& candidate) {
                const Run& run = *built.text->run;
                const ON_BoundingBox& box = candidate.anchor.box;
                const auto led = candidate.origin.and_then([&](const ON_2dPoint& origin) {
                    return box.MinimumDistanceTo(ON_3dPoint{origin}) > look.row.get().gap * look.dpi
                               ? painted(look.ink, 0.55 * look.opacity).transform([&](const ON_Color& color) { return Leader{.origin = origin, .color = color}; })
                               : std::nullopt;
                });
                std::ranges::for_each(led, [&](const Leader& lead) {
                    const ON_2fPoint from{lead.origin};
                    const ON_2fPoint to{ON_2dPoint{box.ClosestPoint(ON_3dPoint{lead.origin})}};
                    pipeline.Draw2dLine(from.x, from.y, to.x, to.y, lead.color, static_cast<float>(look.dpi), RhinoDashStyle::Solid, false);
                });
                backed ? write(pipeline, run, candidate.anchor, look) : label(pipeline, run, candidate.anchor, look, reader.list().interaction.focused == reader.part(), reader.rows());
            });
        },
        [&](const rhino_field& field) { draw_effect(state, reader, field, look, occlusion, view, pipeline); },
        [&](const rhino_burst& burst) { draw_effect(state, reader, burst, look, view, pipeline); },
        [&](const rhino_inset& inset) {
            std::ranges::for_each(accepted(reader, primitive, Claim::inset) | std::views::filter([copy](const Candidate& held) { return held.run == copy; }),
                [&](const Candidate& held) { draw_effect(state, reader, inset, held, look, view, pipeline); });
        },
        [&](const rhino_image& image) {
            std::ranges::for_each(values::borrowed(pipeline.Engine()),
                [&](const CRhinoDisplayEngine& engine) { blit(reader.rows(), image, pipeline, rectangle_of(image_box_of(reader, image, engine.WorldToScreen(true))), look); });
        },
        [&](const rhino_uuid& item) {
            std::ranges::for_each(object_of(values::borrowed<const CRhinoDoc>(pipeline.GeometrySource()), item), [&](const CRhinoObject& object) {
                const ON_Xform placed = pipeline.ModelTransform();
                pipeline.DrawObject(&object, &placed, painted(look.stroke, look.opacity).value_or(ON_Color::UnsetColor));
            });
        },
        [](const rhino_place&) static { __builtin_verbose_trap("scene", "points draw in batches"); },
        [&](const rhino_path& path) {
            ON_BoundingBox box = built.bounds;
            const bool panel = magic_enum::enum_flags_test(path.flags, rhino_path_flags_screen_rectangle) && box.Transform(view.device * pipeline.ModelTransform()) && box.IsValid();
            panel ? draw_panel(pipeline, rectangle_of(box), look, reader.rows()) : draw_cache(state, reader, primitive, look, occlusion, view, pipeline);
        },
        [&](const values::One_of<rhino_sector, rhino_ruler, rhino_shape> auto&) { draw_cache(state, reader, primitive, look, occlusion, view, pipeline); }
    });
}

auto draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> points, const Look& look) -> void {
    const auto diameter = static_cast<float>(look.extent * look.dpi);
    const auto width = static_cast<float>(look.width * look.dpi);
    const auto inner = static_cast<float>(look.inner * look.dpi);
    const ON_Color clear{0, 0, 0, 255};
    const auto paint = [&](const Layer& layer) {
        const auto draw_points = [&](ERhinoPointStyle shape) {
            pipeline.DrawPoints(static_cast<int>(points.size()),
                points.data(),
                shape,
                layer.stroke.value_or(clear),
                layer.accent.value_or(clear),
                diameter + layer.spread,
                width + layer.spread,
                std::max(inner - layer.spread, 0.0F),
                look.row.get().point_rotation,
                true,
                false);
        };
        std::ranges::for_each(point_style(look, layer.stroke || layer.accent), draw_points);
    };
    draw_layers(pipeline, halo_of(look), {.spread = 0.0F, .stroke = painted(look.stroke, look.opacity), .accent = painted(look.fill, look.opacity)}, paint);
}

}
