#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <numbers>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/pen.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/interactive/scene/screen.hpp"

extern "C" __attribute__((weak_import)) auto create_native_pen(std::int32_t color,
    std::int32_t halo,
    ON::LineCapStyle cap,
    ON::LineJoinStyle join,
    int pattern_count,
    const float* _Nonnull pattern,
    float offset,
    float scale,
    bool by_segment,
    bool autoscale,
    bool world_lengths,
    int thickness_space,
    float thickness,
    float taper_position,
    float taper_thickness,
    float end_thickness,
    float halo_thickness) -> CRhinoDisplayPen* _Nullable asm("_CRhinoDisplayPen_New");

extern "C" __attribute__((weak_import)) auto destroy_native_pen(CRhinoDisplayPen* _Nonnull pen) noexcept -> void asm("_CRhinoDisplayPen_Delete");

namespace rasm::rhino::scene {

auto Release_pen::operator()(CRhinoDisplayPen* pen) const noexcept -> void { destroy_native_pen(pen); }

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t pen_limit = 256U;

// --- [MODELS] --------------------------------------------------------------------------

struct Halo {
    ON_Color color;
    float spread;
};

struct Vertex {
    ON_3dPoint local;
    ON_3dPoint screen;
    double depth;
};

struct Head {
    ON_Xform transform;
    double trim;
};

struct Projected_chord {
    ON_Line depth;
    ON_Line screen;
    double length;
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

auto head_at(State& state, const CRhinoDisplayPipeline& pipeline, const Stroke& stroke, unsigned int end, double extent) -> std::optional<Head> {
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

auto shaft_of(State& state, const CRhinoDisplayPipeline& pipeline, Stroke& stroke, const View& view, double extent) -> std::optional<const Shaft&> {
    const auto cached = [&] -> const Shaft& {
        const std::uint64_t digest = mixed(mixed(view.projection, pipeline.ModelTransform()), extent);
        const auto rebuilt = [&] {
            const auto headed = [&](unsigned int end) { return ON_IsValidPositiveNumber(extent) ? head_at(state, pipeline, stroke, end, extent) : std::nullopt; };
            const std::array ends{headed(0U), headed(1U)};
            const auto trims = std::array{ends[0] ? ends[0]->trim : 0.0, ends[1] ? ends[1]->trim : 0.0};
            const auto placed = [](const Head& head) static { return head.transform; };
            const double length = *stroke.length;
            ON_Interval span;
            const bool headless = !ends[0] && !ends[1];
            const bool trimmed =
                trims[0] + trims[1] < length
                && stroke.curve->GetNormalizedArcLengthPoints(static_cast<int>(std::size(span.m_t)), std::array{trims[0] / length, 1.0 - (trims[1] / length)}.data(), std::data(span.m_t));
            return Shaft{
                .digest = digest,
                .heads = {ends[0].transform(placed), ends[1].transform(placed)},
                .span = headless  ? std::optional{stroke.curve->Domain()}
                        : trimmed ? std::optional{span}
                                  : std::nullopt,
            };
        };
        return stroke.shaft && stroke.shaft->digest == digest ? *stroke.shaft : stroke.shaft.emplace(rebuilt());
    };
    return stroke.length && ON_IsValidPositiveNumber(*stroke.length) ? std::optional<const Shaft&>{cached()} : std::nullopt;
}

// --- [DRAWING]

auto pen_for(State& state, const Pen_key& key) -> std::optional<const CRhinoDisplayPen&> {
    const auto found = state.pens.find(key);
    const auto acquire = [&] {
        const bool dashed = key.dashed();
        std::unique_ptr<CRhinoDisplayPen, Release_pen> pen{create_native_pen(key.color,
            key.halo,
            dashed ? ON::LineCapStyle::Flat : ON::LineCapStyle::Round,
            ON::LineJoinStyle::Round,
            dashed ? static_cast<int>(key.pattern.size()) : 0,
            key.pattern.data(),
            0.0F,
            1.0F,
            false,
            false,
            false,
            ON::screen_cs,
            key.thickness,
            0.5F,
            -1.0F,
            -1.0F,
            key.halo_thickness)};
        const auto remember = [&] {
            std::erase_if(state.pens, [full = state.pens.size() >= pen_limit](const auto&) { return full; });
            return borrowed<const CRhinoDisplayPen>(state.pens.emplace(key, std::move(pen)).first->second.get());
        };
        return pen ? remember() : std::nullopt;
    };
    const bool supported = create_native_pen != nullptr && destroy_native_pen != nullptr;
    return found != state.pens.end() ? borrowed<const CRhinoDisplayPen>(found->second.get()) : supported ? contain(std::nullopt, acquire) : std::nullopt;
}

auto without_depth_writes(CRhinoDisplayPipeline& pipeline, std::invocable auto draw) -> void {
    pipeline.PushDepthWriting(false);
    const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopDepthWriting(); }};
    std::invoke(draw);
}

auto halo_of(const Look& look) -> std::optional<Halo> {
    const auto spread = static_cast<float>(2.0 * look.halo_width * look.dpi);
    return painted(look.halo, spread > 0.0F ? look.opacity : 0.0).transform([spread](const ON_Color& color) { return Halo{.color = color, .spread = spread}; });
}

auto draw_halo(CRhinoDisplayPipeline& pipeline, const std::optional<Halo>& halo, std::invocable<float, std::optional<ON_Color>, std::optional<ON_Color>> auto drawn) -> void {
    std::ranges::for_each(halo, [&](const Halo& held) { without_depth_writes(pipeline, [&] { std::invoke(drawn, held.spread, std::optional{held.color}, std::optional{held.color}); }); });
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

auto tessellate_dashes(const ON_Curve& curve, const ON_Xform& screen, const View& view, double near, const Pen_key& pen, double margin) -> std::vector<ON_Line> {
    const ON_Interval domain = curve.Domain();
    const ON_Xform local = screen.Inverse();
    const auto pixel = [&](double fraction) {
        const ON_3dPoint point = curve.PointAt(domain.ParameterAt(fraction));
        return point.DistanceTo(local * ((screen * point) + ON_3dVector::XAxis));
    };
    const double tolerance = 0.25 * std::ranges::min(std::array{0.0, 0.5, 1.0} | std::views::transform(pixel));
    ON_PolylineCurve polyline;
    const bool converted = RhinoConvertCurveToPolyline(curve, 0, 0, std::numbers::pi / 90.0, 0.0, 0.0, tolerance, 0.0, 0.0, polyline, true);
    const auto on = static_cast<double>(pen.pattern[0]);
    const double period = on + static_cast<double>(pen.pattern[1]);
    const ON_BoundingBox raster{
        ON_3dPoint{static_cast<double>(view.port.left), static_cast<double>(view.port.top), 0.0}, ON_3dPoint{static_cast<double>(view.port.right), static_cast<double>(view.port.bottom), 0.0}};
    const auto place = [&](const ON_3dPoint& point) { return Vertex{.local = point, .screen = screen * point, .depth = (screen * ON_4dPoint{point}).w}; };
    const auto project = [&](const Vertex& from, const Vertex& to) -> std::optional<Projected_chord> {
        const auto segment = [&] {
            const auto clipped = [&] { return screen * ON_Line{from.local, to.local}.PointAt((near - from.depth) / (to.depth - from.depth)); };
            const ON_Line depth{from.depth < near ? clipped() : from.screen, to.depth < near ? clipped() : to.screen};
            const ON_Line flat{ON_2dPoint{depth.from}, ON_2dPoint{depth.to}};
            const double length = flat.Length();
            return ON_IsValidPositiveNumber(length) ? std::optional{Projected_chord{.depth = depth, .screen = flat, .length = length}} : std::nullopt;
        };
        return from.depth > near || to.depth > near ? segment() : std::nullopt;
    };
    const auto vertices = (converted ? std::span{polyline.m_pline} : std::span<ON_3dPoint>{}) | std::views::transform(place) | std::ranges::to<std::vector>();
    const auto chords = vertices | std::views::pairwise_transform(project) | std::views::join | std::ranges::to<std::vector>();
    std::vector<double> phases(chords.size());
    std::transform_exclusive_scan(
        chords.begin(), chords.end(), phases.begin(), 0.0, [period](double phase, double length) { return std::fmod(phase + length, period); }, std::mem_fn(&Projected_chord::length));
    const auto dashes_of = [&](const Projected_chord& chord, double phase) {
        ON_Interval shown;
        const bool seen = ON_Intersect(raster, chord.screen, margin, &shown) && shown.Intersection(ON_Interval::ZeroToOne) && shown.IsIncreasing();
        const double start = shown.Min() * chord.length;
        const double end = shown.Max() * chord.length;
        const double offset = std::fmod(phase + start, period);
        const auto count = seen ? static_cast<unsigned int>(std::min(std::ceil((end - start + offset) / period), 0x1p16)) : 0U;
        return std::views::indices(count) | std::views::transform([&local, &chord, start, end, offset, on, period](unsigned int index) {
            const double begin = start - offset + (index * period);
            const ON_Interval dash{std::max(start, begin), std::min(end, begin + on)};
            return dash.IsIncreasing() ? std::optional{ON_Line{local * chord.depth.PointAt(dash.Min() / chord.length), local * chord.depth.PointAt(dash.Max() / chord.length)}} : std::nullopt;
        }) | std::views::join;
    };
    return std::views::zip_transform(dashes_of, chords, phases) | std::views::join | std::ranges::to<std::vector>();
}

auto dash_lines(Stroke& stroke, const ON_Curve& curve, const CRhinoDisplayPipeline& pipeline, const View& view, const Pen_key& pen, double margin) -> std::optional<std::span<const ON_Line>> {
    const ON_Xform screen = view.device * pipeline.ModelTransform();
    const std::uint64_t digest = mixed(mixed(mixed(mixed(0U, screen), curve.Domain()), pen.pattern), margin);
    const auto tessellate = [&] {
        const double near = pipeline.VP().IsPerspectiveProjection() ? pipeline.VP().FrustumNear() : 0.0;
        return Dashes{.digest = digest, .lines = tessellate_dashes(curve, screen, view, near, pen, margin)};
    };
    const Dashes& dashes = stroke.dashes && stroke.dashes->digest == digest ? *stroke.dashes : stroke.dashes.emplace(tessellate());
    return filled(std::span{dashes.lines});
}

auto draw_stroke_curve(State& state,
    CRhinoDisplayPipeline& pipeline,
    Stroke& stroke,
    const ON_Curve& curve,
    std::optional<CRhinoCacheHandle&> handle,
    const View& view,
    const Pen_key& pen,
    ON_Color color,
    const std::optional<Halo>& halo,
    double margin) -> void {
    const auto engine = borrowed(pipeline.Engine());
    auto* const cache = handle ? &*handle : nullptr;
    const auto styled = engine && (pen.dashed() || pen.halo_thickness > 0.0F) ? pen_for(state, pen) : std::nullopt;
    const auto paint = [&] {
        const bool dashed = engine && pen.dashed();
        const auto lines = dashed ? dash_lines(stroke, curve, pipeline, view, pen, margin) : std::nullopt;
        const auto layer = [&](ON_Color layer_color, float width) {
            const auto paint_dashes = [&] {
                std::ranges::for_each(lines, [&](std::span<const ON_Line> shown) { engine->DrawLinesNoClip(static_cast<int>(shown.size()), shown.data(), layer_color, width); });
            };
            dashed ? paint_dashes() : pipeline.DrawCurve(curve, layer_color, width, cache);
        };
        std::ranges::for_each(halo, [&](const Halo& held) { without_depth_writes(pipeline, [&] { layer(held.color, pen.thickness + held.spread); }); });
        layer(color, pen.thickness);
    };
    styled ? engine->DrawCurve(curve, *styled, cache) : paint();
}

auto draw_shaft(State& state,
    CRhinoDisplayPipeline& pipeline,
    Stroke& stroke,
    std::optional<const Shaft&> shaft,
    const View& view,
    const Pen_key& pen,
    ON_Color color,
    const std::optional<Halo>& halo,
    double margin) -> void {
    const ON_Interval domain = stroke.curve->Domain();
    const auto native = [&](const ON_Curve& curve, std::optional<CRhinoCacheHandle&> cache) { draw_stroke_curve(state, pipeline, stroke, curve, cache, view, pen, color, halo, margin); };
    std::ranges::for_each(shaft ? shaft->span : std::optional{domain},
        [&](const ON_Interval& span) { span == domain ? native(*stroke.curve, stroke.cache) : native(ON_CurveProxy{stroke.curve.get(), span}, std::nullopt); });
}

auto draw_heads(CRhinoDisplayPipeline& pipeline, Stroke& stroke, const Shaft& shaft, ON_Color color) -> void {
    std::ranges::for_each(std::views::indices(shaft.heads.size()), [&](std::size_t end) {
        std::ranges::for_each(shaft.heads[end], [&](const ON_Xform& head) {
            ON_Arrowhead arrowhead;
            arrowhead.SetArrowheadType(stroke.heads[end]);
            pipeline.DrawAnnotationArrowhead(arrowhead, head, color, &stroke.head_caches[end]);
        });
    });
}

auto draw_cache(State& state, const Reader& reader, std::uint32_t primitive, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    Primitive_cache& built = reader.cache(primitive);
    const auto plain = painted(look.stroke, look.opacity);
    const auto ink = painted(look.ink, look.opacity);
    const auto halo = halo_of(look);
    const auto ticks = as<rasm_rhino_ruler>(reader.rows().primitives[primitive]).and_then([&](const rasm_rhino_ruler&) {
        return filled(std::span<const ON_Line>{marks_of(reader, primitive, view, pipeline).lines});
    });
    const bool shares_halo = built.strokes.size() > 1U || ticks;
    const auto alone = shares_halo ? std::nullopt : halo;
    const double margin = (0.5 * look.width + look.halo_width) * look.dpi;
    const auto trace = [&](float spread, const std::optional<ON_Color>& stroked, const std::optional<ON_Color>& inked) {
        const float thickness = static_cast<float>(look.width * look.dpi) + spread;
        const auto tick = [&](const ON_Color& color) {
            std::ranges::for_each(ticks, [&](std::span<const ON_Line> lines) {
                std::ranges::for_each(borrowed(pipeline.Engine()), [&](CRhinoDisplayEngine& engine) { engine.DrawLinesNoClip(static_cast<int>(lines.size()), lines.data(), color, thickness); });
            });
        };
        const auto draw_stroke = [&](Stroke& stroke) {
            std::ranges::for_each(stroke.inked ? inked : stroked, [&](const ON_Color& color) {
                const Pen_key pen{
                    .color = std::bit_cast<std::int32_t>(argb_of(color)),
                    .halo = alone ? std::bit_cast<std::int32_t>(argb_of(alone->color)) : 0,
                    .pattern = {static_cast<float>(look.dash_on * look.dpi), static_cast<float>(look.dash_off * look.dpi)},
                    .thickness = thickness,
                    .halo_thickness = alone ? alone->spread : 0.0F,
                };
                draw_shaft(state, pipeline, stroke, shaft_of(state, pipeline, stroke, view, look.extent * look.dpi), view, pen, color, alone, margin);
            });
        };
        std::ranges::for_each(stroked, tick);
        std::ranges::for_each(built.strokes, draw_stroke);
    };
    const auto draw_ends = [&](Stroke& stroke) {
        std::ranges::for_each(stroke.inked ? ink : plain, [&](const ON_Color& color) { std::ranges::for_each(stroke.shaft, [&](const Shaft& shaft) { draw_heads(pipeline, stroke, shaft, color); }); });
    };
    std::ranges::for_each(painted(look.fill, look.opacity),
        [&](const ON_Color& fill) { std::ranges::for_each(borrowed(built.fill.get()), [&](const ON_Hatch& hatch) { draw_fill(pipeline, hatch, fill, look.opacity, built.filled); }); });
    draw_halo(pipeline, shares_halo ? halo : std::nullopt, trace);
    trace(0.0F, plain, ink);
    std::ranges::for_each(built.strokes, draw_ends);
}

auto draw_geometry(CRhinoDisplayPipeline& pipeline, const Reader& reader, const Geometry& geometry, Primitive_cache& built, const Look& look) -> void {
    const ON_Color fill = with_opacity(look.fill, look.opacity);
    const ON_Color stroke = with_opacity(look.stroke, look.opacity);
    const ON_Color ink = with_opacity(look.ink, look.opacity);
    const auto outline = painted(look.stroke, look.opacity);
    const auto solid = borrowed(built.solid.get());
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
            borrowed(held.form.get()), [&](const ON_Brep& form) { std::ranges::for_each(outline, [&](const ON_Color& wire) { pipeline.DrawBrep(&form, wire, 1, false, &held.wires); }); });
    };
    const auto colored = [&](std::invocable auto drawn) {
        pipeline.PushObjectColor(stroke);
        const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopObjectColor(); }};
        std::invoke(drawn);
    };
    geometry.visit(Overloaded{
        [&](const std::shared_ptr<const ON_PointCloud>& cloud) {
            const auto _ = require(outline.has_value(), Refusal::declined).and_then([&] { return point_styles.decode(look.row.get().point_style); }).transform([&](ERhinoPointStyle shape) {
                pipeline.DrawPointCloud(*cloud, static_cast<float>(look.extent * look.dpi), shape, stroke, &built.filled);
            });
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
        [&]<One_of<ON_Brep, ON_Surface> Built>(const std::shared_ptr<const Built>&) { std::ranges::for_each(solid, draw_form); },
        []<One_of<ON_Curve, ON_Hatch, ON_Viewport> Built>(const std::shared_ptr<const Built>&) {},
    });
}

}

// --- [PRIMITIVES]

auto draw(List& list, State& state, const Reader& reader, std::uint32_t primitive, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    Primitive_cache& built = reader.cache(primitive);
    list.rows->primitives[primitive].shape.visit(Overloaded{
        [&](const rasm_rhino_geometry_primitive& geometry) {
            draw_cache(state, reader, primitive, look, view, pipeline);
            draw_geometry(pipeline, reader, list.rows->geometries[geometry.geometry], built, look);
        },
        [&](const rasm_rhino_label&) {
            const bool backed = std::ranges::any_of(indices_of(reader.row().primitives), [&reader](std::uint32_t sibling) { return reader.cache(sibling).fill != nullptr; });
            std::ranges::for_each(accepted_labels(reader, primitive), [&](const Candidate& candidate) {
                const Run& run = built.runs[candidate.run];
                backed ? write(pipeline, run, candidate.anchor.at, candidate.anchor.angle, look) : label(pipeline, run, candidate.anchor, look, list.interaction.focused == reader.part());
            });
        },
        [&](const rasm_rhino_image& image) {
            std::ranges::for_each(borrowed(pipeline.Engine()),
                [&](const CRhinoDisplayEngine& engine) { blit(list, *state.viewport, image, pipeline, rectangle_of(image_box_of(reader, image, engine.WorldToScreen(true))), look); });
        },
        [&](const rasm_rhino_uuid& item) {
            std::ranges::for_each(object_of(borrowed<const CRhinoDoc>(pipeline.GeometrySource()), item), [&](const CRhinoObject& object) {
                const ON_Xform placed = pipeline.ModelTransform();
                pipeline.DrawObject(&object, &placed, painted(look.stroke, look.opacity).value_or(ON_Color::UnsetColor));
            });
        },
        [&](const rasm_rhino_place& point) { draw(pipeline, std::array{place_of(reader, point)}, look); },
        [&](const One_of<rasm_rhino_sector, rasm_rhino_path, rasm_rhino_ruler, rasm_rhino_shape> auto&) { draw_cache(state, reader, primitive, look, view, pipeline); },
    });
}

auto draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> points, const Look& look) -> void {
    const std::expected<ERhinoPointStyle, Refusal> style = point_styles.decode(look.row.get().point_style);
    const auto diameter = static_cast<float>(look.extent * look.dpi);
    const auto width = static_cast<float>(look.width * look.dpi);
    const auto inner = static_cast<float>(look.inner * look.dpi);
    const ON_Color clear{0, 0, 0, 255};
    const auto paint = [&](float spread, const std::optional<ON_Color>& stroke, const std::optional<ON_Color>& fill) {
        const auto _ = require(stroke || fill, Refusal::declined).and_then([&] { return style; }).transform([&](ERhinoPointStyle shape) {
            pipeline.DrawPoints(static_cast<int>(points.size()),
                points.data(),
                shape,
                stroke.value_or(clear),
                fill.value_or(clear),
                diameter + spread,
                width + spread,
                std::max(inner - spread, 0.0F),
                0.0F,
                true,
                false);
        });
    };
    draw_halo(pipeline, halo_of(look), paint);
    paint(0.0F, painted(look.stroke, look.opacity), painted(look.fill, look.opacity));
}

}
