#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/pen.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/interactive/scene/screen.hpp"

// Rhino's SDK forward-declares the pen. RhCommon owns its construction and destruction.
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

auto shaft_of(State& state, const CRhinoDisplayPipeline& pipeline, Stroke& stroke, const View& view, double extent) -> std::optional<const Shaft&> {
    const auto cached = [&] -> const Shaft& {
        const ON_Xform& model = pipeline.ModelTransform();
        const std::array size{extent};
        const auto rebuilt = [&] {
            const std::array heads{head_at(state, pipeline, stroke, 0U, extent), head_at(state, pipeline, stroke, 1U, extent)};
            const auto trim = [&](std::size_t end) { return (heads[end].value_or(ON_Xform::ZeroTransformation) * ON_3dVector{base_of(state, stroke.heads[end]).value_or(0.0), 0.0, 0.0}).Length(); };
            const double start = trim(0U);
            const double end = trim(1U);
            const double length = *stroke.length;
            ON_Interval span;
            const bool trimmed = (heads[0] || heads[1]) && start + end < length
                                 && stroke.curve->GetNormalizedArcLengthPoints(static_cast<int>(std::size(span.m_t)), std::array{start / length, 1.0 - (end / length)}.data(), std::data(span.m_t));
            return Shaft{.model = model, .projection = view.projection, .extent = size, .heads = heads, .span = trimmed ? std::optional{span} : std::nullopt};
        };
        return stroke.shaft && stroke.shaft->model == model && stroke.shaft->projection == view.projection && stroke.shaft->extent == size ? *stroke.shaft : stroke.shaft.emplace(rebuilt());
    };
    return stroke.length ? std::optional<const Shaft&>{cached()} : std::nullopt;
}

// --- [DRAWING]

auto argb_of(const ON_Color& color) noexcept -> std::int32_t {
    const auto channel = [](int value, unsigned int shift) { return static_cast<std::uint32_t>(value) << shift; };
    return std::bit_cast<std::int32_t>(channel(255 - color.Alpha(), 24U) | channel(color.Red(), 16U) | channel(color.Green(), 8U) | channel(color.Blue(), 0U));
}

auto pen_for(std::vector<Pen>& pens, const Pen_key& key) -> std::expected<std::reference_wrapper<const CRhinoDisplayPen>, Refusal> {
    const auto found = std::ranges::find(pens, key, &Pen::key);
    if (found != pens.end()) {
        return std::cref(*found->native);
    }
    if (create_native_pen == nullptr || destroy_native_pen == nullptr) {
        return std::unexpected{Refusal::unsupported};
    }
    const bool dashed = key.pattern[0] > 0.0F && key.pattern[1] > 0.0F;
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
    if (!pen) {
        return std::unexpected{Refusal::out_of_memory};
    }
    constexpr std::size_t variants = 4U;
    if (pens.size() == variants) {
        pens.erase(pens.begin());
    }
    return std::cref(*pens.emplace_back(Pen{.key = key, .native = std::move(pen)}).native);
}

auto draw_halo(CRhinoDisplayPipeline& pipeline, const Look& look, std::invocable<float, ON_Color, ON_Color> auto drawn) -> std::invoke_result_t<decltype(drawn)&, float, ON_Color, ON_Color> {
    using Result = std::invoke_result_t<decltype(drawn)&, float, ON_Color, ON_Color>;
    const ON_Color halo = with_opacity(look.halo, look.opacity);
    const auto spread = static_cast<float>(2.0 * look.halo_width * look.dpi);
    const bool painted = spread > 0.0F && visible(halo);
    if (!painted) {
        return Result{};
    }
    pipeline.PushDepthWriting(false);
    const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopDepthWriting(); }};
    return std::invoke(drawn, spread, halo, halo);
}

auto draw_fill(CRhinoDisplayPipeline& pipeline, const ON_Hatch& hatch, ON_Color fill, double opacity, CRhinoCacheHandle& cache) -> void {
    const ON_GradientType type = hatch.GetGradientType();
    const auto gradient = [&](ON_GradientType displaced) {
        ON_SimpleArray<ON_ColorStop> stops;
        ON_3dPoint from;
        ON_3dPoint to;
        hatch.GetGradientColors(stops);
        hatch.GetGradientEndPoints(from, to);
        std::ranges::transform(stops, stops.begin(), [opacity](const ON_ColorStop& stop) { return ON_ColorStop{with_opacity(stop.m_color, opacity), stop.m_position}; });
        pipeline.DrawHatch(hatch, 0.0F, stops.Count(), stops.Array(), from, to, displaced, static_cast<float>(hatch.GetGradientRepeat()), ON_Color::UnsetColor, &cache);
    };
    const auto flat = [&] { pipeline.DrawHatch(hatch, 0.0F, fill, ON_Color::UnsetColor, &cache); };
    type == ON_GradientType::Linear || type == ON_GradientType::Radial ? gradient(type) : flat();
}

auto draw_shaft(CRhinoDisplayPipeline& pipeline, Stroke& stroke, const std::optional<const Shaft&>& shaft, const Pen_key& pen, ON_Color color) -> std::expected<void, Refusal> {
    const auto native = [&](const ON_Curve& curve, CRhinoCacheHandle* cache) -> std::expected<void, Refusal> {
        const bool styled = (pen.pattern[0] > 0.0F && pen.pattern[1] > 0.0F) || pen.halo_thickness > 0.0F;
        const auto engine = styled ? borrowed(pipeline.Engine()) : std::nullopt;
        if (engine) {
            return pen_for(stroke.pens, pen).transform([&](const CRhinoDisplayPen& held) { engine->DrawCurve(curve, held, cache); });
        }
        pipeline.DrawCurve(curve, color, pen.thickness, cache);
        return {};
    };
    const bool shortened = shaft && (shaft->heads[0] || shaft->heads[1]);
    if (!visible(color)) {
        return {};
    }
    if (shaft && shaft->span) {
        return native(ON_CurveProxy{stroke.curve.get(), *shaft->span}, nullptr);
    }
    const auto curve = shortened ? std::nullopt : borrowed(stroke.curve.get());
    return curve ? native(*curve, &stroke.cache) : std::expected<void, Refusal>{};
}

auto draw_heads(CRhinoDisplayPipeline& pipeline, Stroke& stroke, const Shaft& shaft, ON_Color color) -> void {
    std::ranges::for_each(std::views::indices(visible(color) ? shaft.heads.size() : 0U), [&](std::size_t end) {
        std::ranges::for_each(shaft.heads[end], [&](const ON_Xform& head) {
            ON_Arrowhead arrowhead;
            arrowhead.SetArrowheadType(stroke.heads[end]);
            pipeline.DrawAnnotationArrowhead(arrowhead, head, color, &stroke.head_caches[end]);
        });
    });
}

auto draw_cache(State& state, const Reader& reader, std::uint32_t primitive, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> std::expected<void, Refusal> {
    Primitive_cache& built = reader.cache(primitive);
    const ON_Color plain = with_opacity(look.stroke, look.opacity);
    const ON_Color ink = with_opacity(look.ink, look.opacity);
    const ON_Color fill = with_opacity(look.fill, look.opacity);
    const ON_Color halo = with_opacity(look.halo, look.opacity);
    std::ranges::for_each(visible(fill) ? borrowed(built.fill ? &*built.fill : nullptr) : std::nullopt, [&](const ON_Hatch& hatch) { draw_fill(pipeline, hatch, fill, look.opacity, built.filled); });
    const bool ruled = as<rasm_rhino_ruler>(reader.rows().primitives[primitive]).has_value();
    const std::span<const ON_Line> ticks = ruled ? std::span{marks_of(reader, primitive, view, pipeline).lines} : std::span<const ON_Line>{};
    const bool shared_halo = built.strokes.size() > 1U || !ticks.empty();
    const auto trace = [&](float spread, ON_Color stroked, ON_Color inked) {
        const float width = static_cast<float>(look.width * look.dpi) + spread;
        const auto engine = !ticks.empty() && visible(stroked) ? borrowed(pipeline.Engine()) : std::nullopt;
        std::ranges::for_each(engine, [&](CRhinoDisplayEngine& held) { held.DrawLinesNoClip(static_cast<int>(ticks.size()), ticks.data(), stroked, width); });
        const auto draw_stroke = [&](Stroke& stroke) {
            const ON_Color color = stroke.inked ? inked : stroked;
            const auto shaft = shaft_of(state, pipeline, stroke, view, look.extent * look.dpi);
            const Pen_key pen{
                .color = argb_of(color),
                .halo = argb_of(halo),
                .pattern = {static_cast<float>(look.dash_on * look.dpi), static_cast<float>(look.dash_off * look.dpi)},
                .thickness = width,
                .halo_thickness = !shared_halo && visible(halo) ? static_cast<float>(2.0 * look.halo_width * look.dpi) : 0.0F,
            };
            return draw_shaft(pipeline, stroke, shaft, pen, color);
        };
        return std::ranges::fold_left(
            built.strokes, std::expected<void, Refusal>{}, [&](std::expected<void, Refusal> prior, Stroke& stroke) { return prior.and_then(std::bind_front(draw_stroke, std::ref(stroke))); });
    };
    const auto outlined = shared_halo ? draw_halo(pipeline, look, trace) : std::expected<void, Refusal>{};
    return outlined.and_then([&] { return trace(0.0F, plain, ink); }).transform([&] {
        std::ranges::for_each(
            built.strokes, [&](Stroke& stroke) { std::ranges::for_each(stroke.shaft, [&](const Shaft& shaft) { draw_heads(pipeline, stroke, shaft, stroke.inked ? ink : plain); }); });
    });
}

auto draw_geometry(CRhinoDisplayPipeline& pipeline, const Geometry& geometry, Primitive_cache& built, const Look& look) -> void {
    const ON_Color fill = with_opacity(look.fill, look.opacity);
    const ON_Color stroke = with_opacity(look.stroke, look.opacity);
    const ON_Color ink = with_opacity(look.ink, look.opacity);
    const bool textured = built.material && built.material->m_FrontMaterial.m_textures.Count() > 0;
    const bool shades = built.material && visible(fill) && (!textured || pipeline.ModelTransform().IsSimilarity() != 0);
    const auto material = shades ? borrowed(&*built.material) : std::nullopt;
    std::ranges::for_each(material, [&](CDisplayPipelineMaterial& prepared) {
        prepared.m_FrontMaterial.SetDiffuse(textured ? ON_Color::White : ON_Color{fill.Red(), fill.Green(), fill.Blue()});
        prepared.m_FrontMaterial.SetTransparency(fill.FractionAlpha());
    });
    const auto brep = borrowed(built.form.get());
    std::ranges::for_each(shades ? brep : std::nullopt, [&](const ON_Brep& form) { pipeline.DrawShadedBrep(&form, &*material, &built.filled); });
    std::ranges::for_each(visible(stroke) ? brep : std::nullopt, [&](const ON_Brep& form) { pipeline.DrawBrep(&form, stroke, 1, false, &built.wires); });
    const auto colored = [&](std::invocable auto drawn) {
        pipeline.PushObjectColor(stroke);
        const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopObjectColor(); }};
        std::invoke(drawn);
    };
    geometry.visit(Overloaded{
        [&](const std::shared_ptr<const ON_PointCloud>& cloud) {
            const auto style = visible(stroke) ? point_styles.decode(look.row.get().point_style) : std::expected<ERhinoPointStyle, Refusal>{std::unexpect, Refusal::declined};
            const auto _ = style.transform([&](ERhinoPointStyle shape) { pipeline.DrawPointCloud(*cloud, static_cast<float>(look.extent * look.dpi), shape, stroke, &built.wires); });
        },
        [&](const std::shared_ptr<const ON_Mesh>& mesh) {
            std::ranges::for_each(
                material, [&](const CDisplayPipelineMaterial& prepared) { pipeline.DrawShadedMeshes(std::array{mesh.get()}.data(), 1, &prepared, std::array{&built.filled}.data()); });
            std::ranges::for_each(visible(stroke) ? borrowed(mesh.get()) : std::nullopt, [&](const ON_Mesh& wires) { pipeline.DrawWireframeMesh(wires, stroke, &built.wires); });
        },
        [&](const std::shared_ptr<const ON_SubD>&) {
            CRhinoSubDDisplayAttributes attributes;
            attributes.m_bDrawEdges = visible(stroke);
            attributes.m_bDrawSurface = shades;
            attributes.SetMaterialOverride(material ? &*material : nullptr);
            colored([&] { pipeline.DrawSubD(built.subd, attributes); });
        },
        [&](const std::shared_ptr<const ON_Annotation>&) {
            std::ranges::for_each(visible(ink) ? borrowed(built.annotation.get()) : std::nullopt, [&](ON_Annotation& mark) { pipeline.DrawAnnotation(mark, ink, nullptr, &built.filled); });
        },
        [&](const std::shared_ptr<const ON_TextDot>& dot) { pipeline.DrawDot(*dot, fill, ink, stroke, &built.filled); },
        [&](const std::shared_ptr<const ON_Light>& light) { pipeline.DrawLight(*light, stroke); },
        [&](const std::shared_ptr<const ON_NurbsCage>& cage) { colored([&] { pipeline.DrawNurbsCage(*cage); }); },
        []<One_of<ON_Curve, ON_Hatch, ON_Brep, ON_Surface, ON_Viewport> Built>(const std::shared_ptr<const Built>&) {},
    });
}

}

// --- [PRIMITIVES]

auto draw(List& list, State& state, const Reader& reader, std::uint32_t primitive, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> std::expected<void, Refusal> {
    Primitive_cache& built = reader.cache(primitive);
    return list.rows->primitives[primitive].shape.visit<std::expected<void, Refusal>>(Overloaded{
        [&](const rasm_rhino_geometry_primitive& geometry) {
            return draw_cache(state, reader, primitive, look, view, pipeline).transform([&] { draw_geometry(pipeline, list.rows->geometries[geometry.geometry], built, look); });
        },
        [&](const rasm_rhino_label&) {
            const bool backed = std::ranges::any_of(indices_of(reader.row().primitives), [&reader](std::uint32_t sibling) { return reader.cache(sibling).fill.has_value(); });
            std::ranges::for_each(accepted_labels(reader, primitive), [&](const Candidate& candidate) {
                const Run& run = built.runs[candidate.run];
                backed ? write(pipeline, run, candidate.anchor.at, candidate.anchor.angle, look) : label(pipeline, run, candidate.anchor, look, list.interaction.focused == reader.part());
            });
            return std::expected<void, Refusal>{};
        },
        [&](const rasm_rhino_image& image) {
            std::ranges::for_each(borrowed(pipeline.Engine()),
                [&](const CRhinoDisplayEngine& engine) { blit(list, *state.viewport, image, pipeline, rectangle_of(image_box_of(reader, image, engine.WorldToScreen(true))), look); });
            return std::expected<void, Refusal>{};
        },
        [&](const rasm_rhino_uuid& item) {
            std::ranges::for_each(object_of(borrowed<const CRhinoDoc>(pipeline.GeometrySource()), item), [&](const CRhinoObject& object) {
                const ON_Xform placed = pipeline.ModelTransform();
                const ON_Color stroke = with_opacity(look.stroke, look.opacity);
                pipeline.DrawObject(&object, &placed, visible(stroke) ? stroke : ON_Color::UnsetColor);
            });
            return std::expected<void, Refusal>{};
        },
        [&](const rasm_rhino_place& point) {
            draw(pipeline, std::array{place_of(reader, point)}, look);
            return std::expected<void, Refusal>{};
        },
        [&](const One_of<rasm_rhino_sector, rasm_rhino_path, rasm_rhino_ruler, rasm_rhino_shape> auto&) { return draw_cache(state, reader, primitive, look, view, pipeline); },
    });
}

auto draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> points, const Look& look) -> void {
    const std::expected<ERhinoPointStyle, Refusal> style = point_styles.decode(look.row.get().point_style);
    const auto diameter = static_cast<float>(look.extent * look.dpi);
    const auto width = static_cast<float>(look.width * look.dpi);
    const auto inner = static_cast<float>(look.inner * look.dpi);
    const auto paint = [&](float spread, ON_Color stroke, ON_Color fill) {
        const auto _ = require(visible(stroke) || visible(fill), Refusal::declined).and_then([&] { return style; }).transform([&](ERhinoPointStyle shape) {
            pipeline.DrawPoints(static_cast<int>(points.size()), points.data(), shape, stroke, fill, diameter + spread, width + spread, std::max(inner - spread, 0.0F), 0.0F, true, false);
        });
    };
    draw_halo(pipeline, look, paint);
    paint(0.0F, with_opacity(look.stroke, look.opacity), with_opacity(look.fill, look.opacity));
}

}
