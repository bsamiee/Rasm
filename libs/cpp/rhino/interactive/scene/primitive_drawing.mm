#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/records.h"
#include "rhino/viewport/drawings.h"
#include "rhino/viewport/state.hpp"

namespace rhino::interactive::scene {

namespace {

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
    float thickness;
    std::unique_ptr<CRhinoDisplayPen, viewport::Release_pen> pen;
};

struct Head {
    ON_Xform transform;
    double trim{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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

auto shaft_of(Stroke& stroke, const std::array<std::optional<Head>, 2>& heads) -> std::optional<ON_Interval> {
    const auto trim = [](const std::optional<Head>& head) static { return static_cast<float>(head.value_or(Head{}).trim); };
    const auto trimmed = [&stroke](const std::array<float, 2>& trims) {
        const double length = *stroke.length;
        const std::array fractions{static_cast<double>(trims[0]) / length, 1.0 - (static_cast<double>(trims[1]) / length)};
        ON_Interval span;
        const bool found = fractions[0] < fractions[1] && stroke.curve->GetNormalizedArcLengthPoints(static_cast<int>(fractions.size()), fractions.data(), std::data(span.m_t));
        return found ? std::optional{span} : std::nullopt;
    };
    return heads[0] || heads[1] ? current(stroke.shaft, std::array{trim(heads[0]), trim(heads[1])}, trimmed).span : std::optional{stroke.curve->Domain()};
}

// --- [DRAWING]

auto ink_of(ON_Color color, const Look& look, float spread, const std::optional<Halo>& halo) -> Ink {
    const std::array pattern{static_cast<float>(look.dash_on * look.dpi), static_cast<float>(look.dash_off * look.dpi)};
    const bool dashed = pattern[0] > 0.0F && pattern[1] > 0.0F;
    const float thickness = static_cast<float>(look.width * look.dpi) + spread;
    const rasm_rhino_pen stated{
        .pattern = dashed ? pattern.data() : nullptr,
        .pattern_count = dashed ? pattern.size() : 0U,
        .color = {.argb = values::argb_of(color)},
        .halo = {.argb = halo ? values::argb_of(halo->color) : 0U},
        .cap = std::to_underlying(dashed ? ON::LineCapStyle::Flat : ON::LineCapStyle::Round),
        .join = std::to_underlying(ON::LineJoinStyle::Round),
        .thickness_space = std::to_underlying(ON::coordinate_system::screen_cs),
        .pattern_offset = 0.0F,
        .pattern_scale = 1.0F,
        .thickness = thickness,
        .taper_position = 0.5F,
        .taper_thickness = -1.0F,
        .end_thickness = -1.0F,
        .halo_thickness = halo ? halo->spread : 0.0F,
        .pattern_by_segment = false,
        .pattern_autoscale = false,
        .pattern_world_lengths = false,
        .reserved = {}
    };
    return {.color = color, .thickness = thickness, .pen = dashed || halo ? viewport::make_pen(stated).value_or(nullptr) : nullptr};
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

auto draw_curve(CRhinoDisplayPipeline& pipeline, const ON_Curve& curve, const Ink& ink, std::optional<CRhinoCacheHandle&> cache) -> void {
    auto* const handle = cache ? &*cache : nullptr;
    ink.pen ? pipeline.Engine()->DrawCurve(curve, *ink.pen, handle) : pipeline.DrawCurve(curve, ink.color, ink.thickness, handle);
}

auto draw_cache(Scene& state, const Reader& reader, std::uint32_t primitive, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    Primitive_cache& built = reader.cache(primitive);
    const double extent = look.extent * look.dpi;
    const auto halo = halo_of(look);
    const Layer base{.spread = 0.0F, .stroke = painted(look.stroke, look.opacity), .accent = painted(look.ink, look.opacity)};
    const auto ticks = as<rasm_rhino_ruler>(reader.rows().primitives[primitive]) ? std::span<const ON_Line>{marks_of(reader, primitive, view, pipeline).lines} : std::span<const ON_Line>{};
    const auto marks = ticks.empty() ? std::nullopt : std::optional{ticks};
    const bool layered = built.strokes.size() > 1U || marks.has_value();
    const auto trace = [&](const Layer& layer) {
        const auto inked = [&](const ON_Color& color) { return ink_of(color, look, layer.spread, layered ? std::nullopt : halo); };
        const std::array inks{layer.stroke.transform(inked), layer.accent.transform(inked)};
        const auto outline = [&](Stroke& stroke, const Ink& ink) {
            const ON_Interval domain = stroke.curve->Domain();
            std::ranges::for_each(shaft_of(stroke, heads_of(state, pipeline, stroke, extent)), [&](const ON_Interval& span) {
                span == domain ? draw_curve(pipeline, *stroke.curve, ink, stroke.cache) : draw_curve(pipeline, ON_CurveProxy{stroke.curve.get(), span}, ink, std::nullopt);
            });
        };
        std::ranges::for_each(marks, [&](std::span<const ON_Line> lines) {
            std::ranges::for_each(layer.stroke,
                [&](const ON_Color& color) { pipeline.Engine()->DrawLinesNoClip(static_cast<int>(lines.size()), lines.data(), color, static_cast<float>(look.width * look.dpi) + layer.spread); });
        });
        std::ranges::for_each(built.strokes, [&](Stroke& stroke) { std::ranges::for_each(inks[stroke.inked ? 1U : 0U], std::bind_front(outline, std::ref(stroke))); });
    };
    const auto draw_heads = [&](Stroke& stroke, const ON_Color& color) {
        const auto heads = heads_of(state, pipeline, stroke, extent);
        std::ranges::for_each(std::views::indices(heads.size()), [&](std::size_t end) {
            std::ranges::for_each(heads[end], [&](const Head& head) {
                ON_Arrowhead arrowhead;
                arrowhead.SetArrowheadType(stroke.heads[end]);
                pipeline.DrawAnnotationArrowhead(arrowhead, head.transform, color, &stroke.head_caches[end]);
            });
        });
    };
    const auto fill = built.fill ? painted(look.fill, look.opacity) : std::nullopt;
    std::ranges::for_each(fill, [&](const ON_Color& color) { draw_fill(pipeline, *built.fill, color, look.opacity, built.filled); });
    draw_layers(pipeline, layered ? halo : std::nullopt, base, trace);
    std::ranges::for_each(built.strokes, [&](Stroke& stroke) { std::ranges::for_each(stroke.inked ? base.accent : base.stroke, std::bind_front(draw_heads, std::ref(stroke))); });
}

auto draw_geometry(CRhinoDisplayPipeline& pipeline, const Reader& reader, const Geometry& geometry, Primitive_cache& built, const Look& look) -> void {
    const ON_Color fill = with_opacity(look.fill, look.opacity);
    const ON_Color stroke = with_opacity(look.stroke, look.opacity);
    const ON_Color ink = with_opacity(look.ink, look.opacity);
    const auto outline = painted(look.stroke, look.opacity);
    const auto solid = values::borrowed(built.solid.get());
    const auto material = solid.and_then([&](Solid& held) -> std::optional<CDisplayPipelineMaterial&> {
        return held.material && shades(*held.material, fill, pipeline.ModelTransform()) ? std::optional<CDisplayPipelineMaterial&>{*held.material} : std::nullopt;
    });
    std::ranges::for_each(material, [&](CDisplayPipelineMaterial& prepared) {
        prepared.m_FrontMaterial.SetDiffuse(prepared.m_FrontMaterial.m_textures.Count() > 0 ? ON_Color::White : ON_Color{fill.Red(), fill.Green(), fill.Blue()});
        prepared.m_FrontMaterial.SetTransparency(fill.FractionAlpha());
    });
    const auto draw_form = [&](Solid& held) {
        const auto rendered = material ? render_form(held, built.filled, document_of(reader.evaluation())) : std::nullopt;
        std::ranges::for_each(rendered, [&](const ON_Brep& shaded) { pipeline.DrawShadedBrep(&shaded, &*material, &built.filled); });
        std::ranges::for_each(
            values::borrowed(held.form.get()), [&](const ON_Brep& form) { std::ranges::for_each(outline, [&](const ON_Color& wire) { pipeline.DrawBrep(&form, wire, 1, false, &held.wires); }); });
    };
    const auto colored = [&](std::invocable auto drawn) {
        pipeline.PushObjectColor(stroke);
        const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopObjectColor(); }};
        std::invoke(drawn);
    };
    geometry.visit(values::Overloaded{
        [&](const std::shared_ptr<const ON_PointCloud>& cloud) {
            std::ranges::for_each(
                point_style(look, outline.has_value()), [&](ERhinoPointStyle shape) { pipeline.DrawPointCloud(*cloud, static_cast<float>(look.extent * look.dpi), shape, stroke, &built.filled); });
        },
        [&](const std::shared_ptr<const ON_Mesh>& mesh) {
            std::ranges::for_each(
                material, [&](const CDisplayPipelineMaterial& prepared) { pipeline.DrawShadedMeshes(std::array{mesh.get()}.data(), 1, &prepared, std::array{&built.filled}.data()); });
            std::ranges::for_each(solid, [&](Solid& held) { std::ranges::for_each(outline, [&](const ON_Color& wire) { pipeline.DrawWireframeMesh(*mesh, wire, &held.wires); }); });
        },
        [&](const std::shared_ptr<const ON_SubD>&) {
            CRhinoSubDDisplayAttributes attributes;
            attributes.m_bDrawEdges = outline.has_value();
            attributes.m_bDrawSurface = material.has_value();
            attributes.SetMaterialOverride(material ? &*material : nullptr);
            std::ranges::for_each(solid, [&](const Solid& held) { colored([&] { pipeline.DrawSubD(held.subd, attributes); }); });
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
}

}

// --- [PRIMITIVES]

auto draw(List& list, Scene& state, const Reader& reader, std::uint32_t primitive, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    Primitive_cache& built = reader.cache(primitive);
    list.rows->primitives[primitive].shape.visit(values::Overloaded{
        [&](const rasm_rhino_geometry_primitive& geometry) {
            draw_cache(state, reader, primitive, look, view, pipeline);
            draw_geometry(pipeline, reader, list.rows->geometries[geometry.geometry], built, look);
        },
        [&](const rasm_rhino_label&) {
            const bool backed = std::ranges::any_of(indices_of(reader.row().primitives), [&reader](std::uint32_t sibling) { return reader.cache(sibling).fill != nullptr; });
            std::ranges::for_each(accepted_labels(reader, primitive), [&](const Candidate& candidate) {
                const Run& run = *built.text->run;
                const ON_BoundingBox& box = candidate.anchor.box;
                const auto led = candidate.origin.and_then([&](const ON_2dPoint& origin) {
                    return box.MinimumDistanceTo(ON_3dPoint{origin}) > look.row.get().gap * look.dpi ? painted(look.ink, 0.55 * look.opacity).transform([&](const ON_Color& color) { return std::pair{origin, color}; })
                                                                                                    : std::nullopt;
                });
                std::ranges::for_each(led, [&](const auto& lead) {
                    const auto& [origin, color] = lead;
                    const ON_2fPoint from{origin};
                    const ON_2fPoint to{ON_2dPoint{box.ClosestPoint(ON_3dPoint{origin})}};
                    pipeline.Draw2dLine(from.x, from.y, to.x, to.y, color, static_cast<float>(look.dpi), RhinoDashStyle::Solid, false);
                });
                backed ? write(pipeline, run, candidate.anchor.at, candidate.anchor.angle, look) : label(pipeline, run, candidate.anchor, look, list.interaction.focused == reader.part(), *state.viewport);
            });
        },
        [&](const rasm_rhino_image& image) {
            std::ranges::for_each(values::borrowed(pipeline.Engine()),
                [&](const CRhinoDisplayEngine& engine) { blit(*state.viewport, image, pipeline, rectangle_of(image_box_of(reader, image, engine.WorldToScreen(true))), look); });
        },
        [&](const rasm_rhino_uuid& item) {
            std::ranges::for_each(object_of(values::borrowed<const CRhinoDoc>(pipeline.GeometrySource()), item), [&](const CRhinoObject& object) {
                const ON_Xform placed = pipeline.ModelTransform();
                pipeline.DrawObject(&object, &placed, painted(look.stroke, look.opacity).value_or(ON_Color::UnsetColor));
            });
        },
        [&](const rasm_rhino_place& point) { draw(pipeline, std::array{place_of(reader, point)}, look); },
        [&](const values::One_of<rasm_rhino_sector, rasm_rhino_path, rasm_rhino_ruler, rasm_rhino_shape> auto&) { draw_cache(state, reader, primitive, look, view, pipeline); }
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
                0.0F,
                true,
                false);
        };
        std::ranges::for_each(point_style(look, layer.stroke || layer.accent), draw_points);
    };
    draw_layers(pipeline, halo_of(look), {.spread = 0.0F, .stroke = painted(look.stroke, look.opacity), .accent = painted(look.fill, look.opacity)}, paint);
}

}
