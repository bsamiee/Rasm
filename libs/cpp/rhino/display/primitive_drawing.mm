#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Head {
    ON_Xform xform;
    double trim;
};

struct Shaft {
    std::array<std::optional<Head>, 2> heads;
    std::optional<ON_Interval> span;
};

struct Pen {
    ON_Color halo;
    float width;
    float spread;
    bool dashed;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HEADS]

auto base_of(State& state, ON_Arrowhead::arrow_type type) -> double {
    if (const auto found = state.arrowhead_bases.find(type); found != state.arrowhead_bases.end()) {
        return found->second;
    }
    ON_2dPointArray outline;
    ON_Arrowhead::GetPoints(type, outline);
    const ON_Line axis{ON_3dPoint::Origin, ON_3dPoint{-1.0, 0.0, 0.0}};
    const double computed = -std::ranges::fold_left(std::views::iota(0, outline.Count()), 0.0, [&](double nearest, int at) {
        const ON_Line edge{ON_3dPoint{outline[at]}, ON_3dPoint{outline[(at + 1) % outline.Count()]}};
        double along = 0.0;
        double across = 0.0;
        return ON_Intersect(edge, axis, &along, &across) && along >= -ON_ZERO_TOLERANCE && along <= 1.0 + ON_ZERO_TOLERANCE ? std::min(nearest, edge.PointAt(along).x) : nearest;
    });
    return state.arrowhead_bases.emplace(type, computed).first->second;
}

auto head_at(State& state, const CRhinoDisplayPipeline& pipeline, const Stroke& stroke, unsigned int end, const Look& look) -> std::optional<Head> {
    const ON_Arrowhead::arrow_type type = stroke.heads[end];
    if (type == ON_Arrowhead::arrow_type::None || type == ON_Arrowhead::arrow_type::UserBlock) {
        return std::nullopt;
    }
    const ON_Curve& curve = *stroke.curve;
    const double parameter = curve.Domain()[end];
    const ON_Xform& placed = pipeline.ModelTransform();
    const ON_3dPoint point = placed * curve.PointAt(parameter);
    ON_3dVector along = placed * (end == 0U ? -curve.TangentAt(parameter) : curve.TangentAt(parameter));
    const double stretch = along.Length();
    double pixels = 0.0;
    if (!along.Unitize() || !pipeline.VP().GetWorldToScreenScale(point, &pixels) || pixels <= 0.0) {
        return std::nullopt;
    }
    const double size = look.extent * look.dpi / pixels;
    ON_3dVector across = ON_CrossProduct(pipeline.VP().CameraZ(), along);
    if (!across.Unitize()) {
        across.PerpendicularTo(along);
        across.Unitize();
    }
    return Head{.xform = placed.Inverse() * ON_Xform{point, size * along, size * across, size * ON_CrossProduct(along, across)}, .trim = base_of(state, type) * size / stretch};
}

auto shaft_of(const ON_Curve& curve, const decltype(Shaft::heads)& heads) -> std::optional<ON_Interval> {
    const double start = heads[0] ? heads[0]->trim : 0.0;
    const double end = heads[1] ? heads[1]->trim : 0.0;
    double length = 0.0;
    if ((!heads[0] && !heads[1]) || !curve.GetLength(&length) || length <= start + end) {
        return std::nullopt;
    }
    const std::array<double, 2> fractions{start / length, 1.0 - (end / length)};
    std::array<double, 2> parameters{};
    return curve.GetNormalizedArcLengthPoints(static_cast<int>(fractions.size()), fractions.data(), parameters.data()) ? std::optional{ON_Interval{parameters[0], parameters[1]}} : std::nullopt;
}

// --- [DRAWING]

auto pen_of(const Look& look) -> Pen {
    return Pen{
        .halo = with_opacity(look.halo, look.opacity),
        .width = static_cast<float>(look.width * look.dpi),
        .spread = static_cast<float>(2.0 * look.halo_width * look.dpi),
        .dashed = look.dash_on > 0.0,
    };
}

auto draw_halo(CRhinoDisplayPipeline& pipeline, const Pen& pen, std::invocable auto drawn) -> void {
    if (pen.spread <= 0.0F || !visible(pen.halo)) {
        return;
    }
    const bool tested = pipeline.DepthMode() != DM_ALWAYS_IN_FRONT;
    if (tested) {
        pipeline.PushDepthWriting(false);
    }
    const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopDepthWriting(); }, tested};
    std::invoke(drawn);
}

auto draw_fill(CRhinoDisplayPipeline& pipeline, const ON_Hatch& hatch, ON_Color fill, double opacity, CRhinoCacheHandle& cache) -> void {
    switch (hatch.GetGradientType()) {
    case ON_GradientType::Linear:
    case ON_GradientType::Radial: {
        ON_SimpleArray<ON_ColorStop> stops;
        ON_3dPoint from;
        ON_3dPoint to;
        hatch.GetGradientColors(stops);
        hatch.GetGradientEndPoints(from, to);
        for (ON_ColorStop& stop : stops) {
            stop.m_color = with_opacity(stop.m_color, opacity);
        }
        pipeline.DrawHatch(hatch, 0.0F, stops.Count(), stops.Array(), from, to, hatch.GetGradientType(), static_cast<float>(hatch.GetGradientRepeat()), ON_Color::UnsetColor, &cache);
        return;
    }
    case ON_GradientType::None:
    case ON_GradientType::LinearDisabled:
    case ON_GradientType::RadialDisabled:
        pipeline.DrawHatch(hatch, 0.0F, fill, ON_Color::UnsetColor, &cache);
        return;
    }
}

auto draw_shaft(CRhinoDisplayPipeline& pipeline, Stroke& stroke, const Shaft& shaft, ON_Color color, float width) -> void {
    if (!visible(color)) {
        return;
    }
    if (!shaft.heads[0] && !shaft.heads[1]) {
        pipeline.DrawCurve(*stroke.curve, color, width, &stroke.cache);
    } else if (shaft.span) {
        pipeline.DrawCurve(ON_CurveProxy{stroke.curve.get(), *shaft.span}, color, width, nullptr);
    }
}

auto draw_heads(CRhinoDisplayPipeline& pipeline, const Stroke& stroke, const Shaft& shaft, ON_Color color) -> void {
    for (const auto [head, type] : std::views::zip(shaft.heads, stroke.heads)) {
        if (head && visible(color)) {
            ON_Arrowhead arrowhead;
            arrowhead.SetArrowheadType(type);
            pipeline.DrawAnnotationArrowhead(arrowhead, head->xform, color, nullptr);
        }
    }
}

auto draw_cache(State& state, const Reader& reader, std::uint32_t primitive, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    Primitive_cache& built = reader.cache(primitive);
    const Pen pen = pen_of(look);
    if (const ON_Color fill = with_opacity(look.fill, look.opacity); built.fill && visible(fill)) {
        draw_fill(pipeline, *built.fill, fill, look.opacity, built.filled);
    }
    const std::vector<Shaft> shafts = built.strokes
                                      | std::views::transform([&](const Stroke& stroke) {
                                            const decltype(Shaft::heads) heads{head_at(state, pipeline, stroke, 0U, look), head_at(state, pipeline, stroke, 1U, look)};
                                            return Shaft{.heads = heads, .span = shaft_of(*stroke.curve, heads)};
                                        })
                                      | std::ranges::to<std::vector>();
    std::array<std::span<const ON_Line>, 2> marked{};
    if (pen.dashed || as<rasm_rhino_ruler>(reader.rows().primitives[primitive]).has_value()) {
        const std::vector<std::optional<ON_Interval>> spans = shafts | std::views::transform(&Shaft::span) | std::ranges::to<std::vector>();
        const Marks& marks = marks_of(reader, primitive, look, view, pipeline, spans);
        marked = {marks.lines, pen.dashed ? std::span<const ON_Line>{marks.dashes} : std::span<const ON_Line>{}};
    }
    CRhinoDisplayEngine* const engine = pipeline.Engine();
    const auto ink = [&look](bool inked) { return with_opacity(inked ? look.ink : look.stroke, look.opacity); };
    const auto trace = [&](float width, std::invocable<bool> auto paint) {
        if (const ON_Color color = paint(false); engine != nullptr && visible(color)) {
            for (const std::span<const ON_Line> lines : marked | std::views::filter(std::not_fn(std::ranges::empty))) {
                engine->DrawLinesNoClip(static_cast<int>(lines.size()), lines.data(), color, width);
            }
        }
        for (const auto [stroke, shaft] : std::views::zip(pen.dashed ? std::span<Stroke>{} : std::span{built.strokes}, shafts)) {
            draw_shaft(pipeline, stroke, shaft, paint(stroke.inked), width);
        }
    };
    draw_halo(pipeline, pen, [&] { trace(pen.width + pen.spread, [&pen](bool) { return pen.halo; }); });
    trace(pen.width, ink);
    for (const auto [stroke, shaft] : std::views::zip(built.strokes, shafts)) {
        draw_heads(pipeline, stroke, shaft, ink(stroke.inked));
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
                const std::array<const ON_Mesh*, 1> meshes{mesh.get()};
                const std::array<CRhinoCacheHandle*, 1> caches{&built.filled};
                pipeline.DrawShadedMeshes(meshes.data(), 1, material, caches.data());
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
        [](const auto&) {},
    });
}

}

// --- [PRIMITIVES]

auto draw(List& list, State& state, const Reader& reader, std::uint32_t primitive, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    Primitive_cache& built = reader.cache(primitive);
    list.rows.primitives[primitive].shape.visit(Overloaded{
        [&](const rasm_rhino_geometry_primitive& geometry) {
            draw_cache(state, reader, primitive, look, view, pipeline);
            draw_geometry(pipeline, list.rows.geometries[geometry.geometry], built, look);
        },
        [&](const rasm_rhino_place& point) {
            const std::array<ON_3dPoint, 1> placed{place_of(reader, point)};
            draw(pipeline, placed, look);
        },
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
            if (const CRhinoDisplayEngine* const engine = pipeline.Engine(); engine != nullptr) {
                blit(list, state, image, pipeline, rectangle_of(image_box_of(reader, image, engine->WorldToScreen(true))), look);
            }
        },
        [&](const rasm_rhino_uuid& item) {
            if (const std::optional<const CRhinoObject&> object = object_of(borrowed<const CRhinoDoc>(pipeline.GeometrySource()), item)) {
                const ON_Xform placed = pipeline.ModelTransform();
                const ON_Color stroke = with_opacity(look.stroke, look.opacity);
                pipeline.DrawObject(&*object, &placed, visible(stroke) ? stroke : ON_Color::UnsetColor);
            }
        },
        [&](const auto&) { draw_cache(state, reader, primitive, look, view, pipeline); },
    });
}

auto draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> points, const Look& look) -> void {
    const std::expected<ERhinoPointStyle, Refusal> style = point_styles.decode(look.row.get().point_style);
    const Pen pen = pen_of(look);
    const auto diameter = static_cast<float>(look.extent * look.dpi);
    const auto inner = static_cast<float>(look.inner * look.dpi);
    const ON_Color stroke = with_opacity(look.stroke, look.opacity);
    const ON_Color fill = with_opacity(look.fill, look.opacity);
    const auto count = static_cast<int>(points.size());
    if (!style || points.empty()) {
        return;
    }
    draw_halo(pipeline, pen, [&] {
        pipeline.DrawPoints(count, points.data(), *style, pen.halo, pen.halo, diameter + pen.spread, pen.width + pen.spread, std::max(inner - pen.spread, 0.0F), 0.0F, true, false);
    });
    if (visible(stroke) || visible(fill)) {
        pipeline.DrawPoints(count, points.data(), *style, stroke, fill, diameter, pen.width, inner, 0.0F, true, false);
    }
}

}
