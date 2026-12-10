#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/interactive/scene/screen.hpp"

namespace rasm::rhino::scene {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Shaft {
    std::array<std::optional<ON_Xform>, 2> heads;
    std::optional<ON_Interval> span;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HEADS]

auto base_of(State& state, ON_Arrowhead::arrow_type type) -> std::optional<double> {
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

auto head_at(State& state, const CRhinoDisplayPipeline& pipeline, const Stroke& stroke, unsigned int end, double extent) -> std::optional<ON_Xform> {
    return base_of(state, stroke.heads[end]).and_then([&](double) {
        const ON_Xform& placed = pipeline.ModelTransform();
        const double parameter = stroke.curve->Domain()[end];
        const ON_3dPoint point = placed * stroke.curve->PointAt(parameter);
        const ON_3dVector along = (end == 0U ? -1.0 : 1.0) * (placed * stroke.curve->TangentAt(parameter)).UnitVector();
        const ON_3dVector side = ON_CrossProduct(pipeline.VP().CameraZ(), along);
        const ON_3dVector across = (side.IsNotZero() ? side : along.Perpendicular(side)).UnitVector();
        double pixels = 0.0;
        return along.IsNotZero() && pipeline.VP().GetWorldToScreenScale(point, &pixels) && pixels > 0.0
                   ? std::optional{placed.Inverse() * ON_Xform{point, along, across, ON_CrossProduct(along, across)} * ON_Xform::DiagonalTransformation(extent / pixels)}
                   : std::nullopt;
    });
}

auto shaft_of(State& state, const CRhinoDisplayPipeline& pipeline, const Stroke& stroke, double extent) -> Shaft {
    const std::array heads{head_at(state, pipeline, stroke, 0U, extent), head_at(state, pipeline, stroke, 1U, extent)};
    const auto trim = [&](std::size_t end) { return (heads[end].value_or(ON_Xform::ZeroTransformation) * ON_3dVector{base_of(state, stroke.heads[end]).value_or(0.0), 0.0, 0.0}).Length(); };
    const double start = trim(0U);
    const double end = trim(1U);
    double length = 0.0;
    ON_Interval span;
    const bool trimmed = (heads[0] || heads[1]) && stroke.curve->GetLength(&length) && start + end < length
                         && stroke.curve->GetNormalizedArcLengthPoints(static_cast<int>(std::size(span.m_t)), std::array{start / length, 1.0 - (end / length)}.data(), std::data(span.m_t));
    return Shaft{.heads = heads, .span = trimmed ? std::optional{span} : std::nullopt};
}

// --- [DRAWING]

auto draw_halo(CRhinoDisplayPipeline& pipeline, const Look& look, std::invocable<float, ON_Color, ON_Color> auto drawn) -> void {
    const ON_Color halo = with_opacity(look.halo, look.opacity);
    const auto spread = static_cast<float>(2.0 * look.halo_width * look.dpi);
    const bool tested = pipeline.DepthMode() != DM_ALWAYS_IN_FRONT;
    if (spread > 0.0F && visible(halo)) {
        if (tested) {
            pipeline.PushDepthWriting(false);
        }
        const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopDepthWriting(); }, tested};
        std::invoke(drawn, spread, halo, halo);
    }
}

auto draw_fill(CRhinoDisplayPipeline& pipeline, const ON_Hatch& hatch, ON_Color fill, double opacity, CRhinoCacheHandle& cache) -> void {
    if (const ON_GradientType type = hatch.GetGradientType(); type == ON_GradientType::Linear || type == ON_GradientType::Radial) {
        ON_SimpleArray<ON_ColorStop> stops;
        ON_3dPoint from;
        ON_3dPoint to;
        hatch.GetGradientColors(stops);
        hatch.GetGradientEndPoints(from, to);
        std::ranges::transform(stops, stops.begin(), [opacity](const ON_ColorStop& stop) { return ON_ColorStop{with_opacity(stop.m_color, opacity), stop.m_position}; });
        pipeline.DrawHatch(hatch, 0.0F, stops.Count(), stops.Array(), from, to, type, static_cast<float>(hatch.GetGradientRepeat()), ON_Color::UnsetColor, &cache);
    } else {
        pipeline.DrawHatch(hatch, 0.0F, fill, ON_Color::UnsetColor, &cache);
    }
}

auto draw_shaft(CRhinoDisplayPipeline& pipeline, Stroke& stroke, const Shaft& shaft, ON_Color color, float width) -> void {
    if (visible(color) && shaft.span) {
        pipeline.DrawCurve(ON_CurveProxy{stroke.curve.get(), *shaft.span}, color, width, nullptr);
    } else if (visible(color) && !shaft.heads[0] && !shaft.heads[1]) {
        pipeline.DrawCurve(*stroke.curve, color, width, &stroke.cache);
    }
}

auto draw_heads(CRhinoDisplayPipeline& pipeline, const Stroke& stroke, const Shaft& shaft, ON_Color color) -> void {
    for (const auto [head, type] : std::views::zip(shaft.heads, stroke.heads)) {
        if (head && visible(color)) {
            ON_Arrowhead arrowhead;
            arrowhead.SetArrowheadType(type);
            pipeline.DrawAnnotationArrowhead(arrowhead, *head, color, nullptr);
        }
    }
}

auto draw_cache(State& state, const Reader& reader, std::uint32_t primitive, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    Primitive_cache& built = reader.cache(primitive);
    const bool dashed = look.dash_on > 0.0;
    const ON_Color plain = with_opacity(look.stroke, look.opacity);
    const ON_Color ink = with_opacity(look.ink, look.opacity);
    if (const ON_Color fill = with_opacity(look.fill, look.opacity); built.fill && visible(fill)) {
        draw_fill(pipeline, *built.fill, fill, look.opacity, built.filled);
    }
    const auto shafts = built.strokes | std::views::transform([&](const Stroke& stroke) { return shaft_of(state, pipeline, stroke, look.extent * look.dpi); }) | std::ranges::to<std::vector>();
    const bool ruled = as<rasm_rhino_ruler>(reader.rows().primitives[primitive]).has_value();
    const Marks& marks = dashed || ruled ? marks_of(reader, primitive, look, view, pipeline, shafts | std::views::transform(&Shaft::span) | std::ranges::to<std::vector>()) : built.marks;
    const std::array marked{std::span{marks.lines}.first(ruled ? marks.lines.size() : 0U), std::span{marks.dashes}.first(dashed ? marks.dashes.size() : 0U)};
    const auto trace = [&](float spread, ON_Color stroked, ON_Color inked) {
        const float width = static_cast<float>(look.width * look.dpi) + spread;
        if (CRhinoDisplayEngine* const engine = pipeline.Engine(); engine != nullptr && visible(stroked)) {
            for (const std::span<const ON_Line> lines : marked | std::views::filter(std::not_fn(std::ranges::empty))) {
                engine->DrawLinesNoClip(static_cast<int>(lines.size()), lines.data(), stroked, width);
            }
        }
        for (const auto [stroke, shaft] : std::views::zip(dashed ? std::span<Stroke>{} : std::span{built.strokes}, shafts)) {
            draw_shaft(pipeline, stroke, shaft, stroke.inked ? inked : stroked, width);
        }
    };
    draw_halo(pipeline, look, trace);
    trace(0.0F, plain, ink);
    for (const auto [stroke, shaft] : std::views::zip(built.strokes, shafts)) {
        draw_heads(pipeline, stroke, shaft, stroke.inked ? ink : plain);
    }
}

auto draw_geometry(CRhinoDisplayPipeline& pipeline, const Geometry& geometry, Primitive_cache& built, const Look& look) -> void {
    const ON_Color fill = with_opacity(look.fill, look.opacity);
    const ON_Color stroke = with_opacity(look.stroke, look.opacity);
    const ON_Color ink = with_opacity(look.ink, look.opacity);
    const bool textured = built.material && built.material->m_FrontMaterial.m_textures.Count() > 0;
    const bool shades = built.material && visible(fill) && (!textured || pipeline.ModelTransform().IsSimilarity() != 0);
    if (shades) {
        built.material->m_FrontMaterial.SetDiffuse(textured ? ON_Color::White : ON_Color{fill.Red(), fill.Green(), fill.Blue()});
        built.material->m_FrontMaterial.SetTransparency(fill.FractionAlpha());
    }
    const CDisplayPipelineMaterial* const material = shades ? &*built.material : nullptr;
    if (built.form && shades) {
        pipeline.DrawShadedBrep(built.form.get(), material, &built.filled);
    }
    if (built.form && visible(stroke)) {
        pipeline.DrawBrep(built.form.get(), stroke, 1, false, &built.wires);
    }
    const auto colored = [&](std::invocable auto drawn) {
        pipeline.PushObjectColor(stroke);
        const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopObjectColor(); }};
        std::invoke(drawn);
    };
    geometry.visit(Overloaded{
        [&](const std::shared_ptr<const ON_PointCloud>& cloud) {
            if (const std::expected<ERhinoPointStyle, Refusal> style = point_styles.decode(look.row.get().point_style); style && visible(stroke)) {
                pipeline.DrawPointCloud(*cloud, static_cast<float>(look.extent * look.dpi), *style, stroke, &built.wires);
            }
        },
        [&](const std::shared_ptr<const ON_Mesh>& mesh) {
            if (shades) {
                pipeline.DrawShadedMeshes(std::array{mesh.get()}.data(), 1, material, std::array{&built.filled}.data());
            }
            if (visible(stroke)) {
                pipeline.DrawWireframeMesh(*mesh, stroke, &built.wires);
            }
        },
        [&](const std::shared_ptr<const ON_SubD>&) {
            CRhinoSubDDisplayAttributes attributes;
            attributes.m_bDrawEdges = visible(stroke);
            attributes.m_bDrawSurface = shades;
            attributes.SetMaterialOverride(material);
            colored([&] { pipeline.DrawSubD(built.subd, attributes); });
        },
        [&](const std::shared_ptr<const ON_Annotation>&) {
            if (built.annotation && visible(ink)) {
                pipeline.DrawAnnotation(*built.annotation, ink, nullptr, &built.filled);
            }
        },
        [&](const std::shared_ptr<const ON_TextDot>& dot) { pipeline.DrawDot(*dot, fill, ink, stroke, &built.filled); },
        [&](const std::shared_ptr<const ON_Light>& light) { pipeline.DrawLight(*light, stroke); },
        [&](const std::shared_ptr<const ON_NurbsCage>& cage) { colored([&] { pipeline.DrawNurbsCage(*cage); }); },
        []<One_of<ON_Curve, ON_Hatch, ON_Brep, ON_Surface, ON_Viewport> Built>(const std::shared_ptr<const Built>&) {},
    });
}

}

// --- [PRIMITIVES]

auto draw(List& list, State& state, const Reader& reader, std::uint32_t primitive, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    Primitive_cache& built = reader.cache(primitive);
    list.rows->primitives[primitive].shape.visit(Overloaded{
        [&](const rasm_rhino_geometry_primitive& geometry) {
            draw_cache(state, reader, primitive, look, view, pipeline);
            draw_geometry(pipeline, list.rows->geometries[geometry.geometry], built, look);
        },
        [&](const rasm_rhino_place& point) { draw(pipeline, std::array{place_of(reader, point)}, look); },
        [&](const rasm_rhino_label&) {
            const bool backed = std::ranges::any_of(indices_of(reader.row().primitives), [&reader](std::uint32_t sibling) { return reader.cache(sibling).fill.has_value(); });
            for (const Candidate& candidate : accepted_labels(reader, primitive)) {
                if (backed) {
                    write(pipeline, built.runs[candidate.run], candidate.anchor.at, candidate.anchor.angle, look);
                } else {
                    label(pipeline, built.runs[candidate.run], candidate.anchor, look, list.interaction.focused == reader.part());
                }
            }
        },
        [&](const rasm_rhino_image& image) {
            for (const CRhinoDisplayEngine& engine : borrowed(pipeline.Engine())) {
                blit(list, *state.viewport, image, pipeline, rectangle_of(image_box_of(reader, image, engine.WorldToScreen(true))), look);
            }
        },
        [&](const rasm_rhino_uuid& item) {
            for (const CRhinoObject& object : object_of(borrowed<const CRhinoDoc>(pipeline.GeometrySource()), item)) {
                const ON_Xform placed = pipeline.ModelTransform();
                const ON_Color stroke = with_opacity(look.stroke, look.opacity);
                pipeline.DrawObject(&object, &placed, visible(stroke) ? stroke : ON_Color::UnsetColor);
            }
        },
        [&](const One_of<rasm_rhino_sector, rasm_rhino_path, rasm_rhino_ruler, rasm_rhino_shape> auto&) { draw_cache(state, reader, primitive, look, view, pipeline); },
    });
}

auto draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> points, const Look& look) -> void {
    const std::expected<ERhinoPointStyle, Refusal> style = point_styles.decode(look.row.get().point_style);
    const auto diameter = static_cast<float>(look.extent * look.dpi);
    const auto width = static_cast<float>(look.width * look.dpi);
    const auto inner = static_cast<float>(look.inner * look.dpi);
    const auto paint = [&](float spread, ON_Color stroke, ON_Color fill) {
        if (style && (visible(stroke) || visible(fill))) {
            pipeline.DrawPoints(static_cast<int>(points.size()), points.data(), *style, stroke, fill, diameter + spread, width + spread, std::max(inner - spread, 0.0F), 0.0F, true, false);
        }
    };
    draw_halo(pipeline, look, paint);
    paint(0.0F, with_opacity(look.stroke, look.opacity), with_opacity(look.fill, look.opacity));
}

}
