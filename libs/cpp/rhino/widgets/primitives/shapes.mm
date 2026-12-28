#include "shapes.hpp"

#import <Metal/Metal.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <simd/packed.h>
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
#include <limits>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/requirements.hpp"
#include "graphics/imaging/pixel_format.h"
#include "graphics/imaging/presentation.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"
#include "insets.hpp"
#include "paints.hpp"
#include "rhino/arguments.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"
#include "rhino/identities.h"
#include "rhino/pixels.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/frames.h"
#include "rhino/viewport/passes.hpp"
#include "rhino/widgets/drawing/passes.hpp"
#include "rhino/widgets/drawing/styles.hpp"
#include "rhino/widgets/drawing/uniforms.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/hosts/scenes.hpp"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hpp"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/motions.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/scalars.hpp"
#include "rhino/widgets/text/labels.hpp"
#include "rhino/widgets/text/lettering.hpp"
#include "rulers.hpp"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::One_of;
using data::outcomes::Overloaded;
using data::outcomes::present;

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

class Recorder final : public IRhWidgetDrawCache {
public:
    auto DrawAttr() const -> CRhWidgetDrawAttr override { return attribute_; }

    auto SetDrawAttr(const CRhWidgetDrawAttr& attribute) -> CRhWidgetDrawAttr override { return std::exchange(attribute_, attribute); }

    auto SetPattern(UINT pattern) -> UINT override { return std::exchange(attribute_.m_pattern, pattern); }

    auto SetColor(COLORREF color) -> COLORREF override { return std::exchange(attribute_.m_col, color); }

    auto UseAxisColors() const -> bool override { return false; }

    auto SetUseAxisColors(bool) -> bool override { return false; }

    auto AddArc(const ON_Arc& arc, const UUID&) -> void override { add(std::make_unique<ON_ArcCurve>(arc)); }

    auto AddCircle(const ON_Circle& circle, const UUID&) -> void override { add(std::make_unique<ON_ArcCurve>(circle)); }

    auto AddEllipse(const ON_Ellipse& ellipse, const UUID&) -> void override {
        auto curve = std::make_unique<ON_NurbsCurve>();
        add(ellipse.GetNurbForm(*curve) != 0 ? std::move(curve) : nullptr);
    }

    auto AddLine(const ON_3dPoint& from, const ON_3dPoint& to, const UUID&) -> void override { add(std::make_unique<ON_LineCurve>(from, to)); }

    auto AddArrow(const ON_3dPoint& from, const ON_3dPoint& to, const UUID&) -> void override { add(std::make_unique<ON_LineCurve>(from, to), ON_Arrowhead::DefaultArrowType()); }

    auto AddDottedLine(const ON_3dPoint& from, const ON_3dPoint& to, const UUID& id) -> void override { AddLine(from, to, id); }

    auto AddClippingPlane(ON_3dPoint corner_a, ON_3dPoint corner_b, ON_3dPoint corner_c, ON_3dPoint corner_d, const UUID&) -> void override {
        ON_3dPointArray corners;
        add(values::assign_range(corners, std::array{corner_a, corner_b, corner_c, corner_d, corner_a}) ? std::make_unique<ON_PolylineCurve>(corners) : nullptr);
    }

    auto take() && -> std::vector<Stroke> { return std::move(strokes_); }

    auto SetInterestObject(const UUID&) -> void override {}

    auto SnapTo(const CRhinoSnapContext&, CRhinoSnapEvent&, const ON_Xform&) const -> bool override { return false; }

    auto AddObject(CRhWidgetGeometryCustomObjectRef&, const UUID&) -> void override {}

private:
    auto add(std::unique_ptr<ON_Curve> curve, ON_Arrowhead::arrow_type head = ON_Arrowhead::arrow_type::None) -> void {
        strokes_.append_range(stroke_of(std::move(curve), {ON_Arrowhead::arrow_type::None, head}, !ON_Color{attribute_.m_col}.IsUnset()) | std::views::as_rvalue);
    }

    CRhWidgetDrawAttr attribute_ = [] {
        CRhWidgetDrawAttr seeded;
        seeded.m_col = ON_Color::UnsetColor;
        return seeded;
    }();
    std::vector<Stroke> strokes_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto normal_of(const rhino_shape& shape) noexcept -> CRhinoWidgetGeometry::eDrawNormal {
    const bool backward = magic_enum::enum_flags_test(shape.flags, rhino_shape_flags_normal_backward);
    return magic_enum::enum_flags_test(shape.flags, rhino_shape_flags_normal_forward) ? (backward ? CRhinoWidgetGeometry::dn_both : CRhinoWidgetGeometry::dn_forward)
                                                                                      : (backward ? CRhinoWidgetGeometry::dn_backward : CRhinoWidgetGeometry::dn_none);
}

class Shape_source final : public CRhinoWidgetGeometry {
public:
    explicit Shape_source(const rhino_shape& shape)
        : shape_{shape} {}

    auto AddToDrawCache(IRhWidgetDrawCache& cache, const ON_Xform& unit, const UUID& id) -> bool override {
        const rhino_shape& shape = shape_;
        const bool capped = magic_enum::enum_flags_test(shape.flags, rhino_shape_flags_capped);
        const auto sweep_of = [&] {
            CSweep sweep;
            sweep.angles = {.dHorzSweepSta = shape.sweep.horizontal.t0, .dHorzSweepEnd = shape.sweep.horizontal.t1, .dVertSweepSta = shape.sweep.vertical.t0, .dVertSweepEnd = shape.sweep.vertical.t1};
            sweep.iNumLat = shape.sweep.latitudes;
            sweep.iNumLon = shape.sweep.longitudes;
            sweep.iHighlightLatMod = shape.sweep.latitude_highlight;
            sweep.iHighlightLonMod = shape.sweep.longitude_highlight;
            return sweep;
        };
        const auto sweep = identical(shape.sweep, rhino_sweep{}) ? std::nullopt : std::optional{sweep_of()};
        switch (shape.kind) {
        case rhino_shape_kind_box:
            AddBoxToDrawCache(cache, unit, id);
            return true;
        case rhino_shape_kind_plane:
            AddPlaneToDrawCache(cache, unit, id, capped, normal_of(shape));
            return true;
        case rhino_shape_kind_ellipsoid:
            AddEllipsoidToDrawCache(cache, unit, id, sweep ? &*sweep : nullptr);
            return true;
        case rhino_shape_kind_cylinder:
            AddCylinderToDrawCache(cache, unit, id, capped, sweep ? &*sweep : nullptr);
            return true;
        }
        __builtin_verbose_trap("drawing", "shape outside rhino_shape_kind");
    }

private:
    std::reference_wrapper<const rhino_shape> shape_;
};

// --- [CURVES]

auto heads_of(rhino_arrow_type start, rhino_arrow_type end) -> decltype(Stroke::heads) {
    return {ON_Arrowhead::ArrowTypeFromUnsigned(static_cast<unsigned int>(start)), ON_Arrowhead::ArrowTypeFromUnsigned(static_cast<unsigned int>(end))};
}

auto gathered(std::same_as<std::optional<Stroke>> auto... strokes) -> std::vector<Stroke> {
    return std::array{std::move(strokes)...} | std::views::join | std::views::as_rvalue | std::ranges::to<std::vector>();
}

auto strokes_of(std::ranges::input_range auto&& curves) -> std::vector<Stroke> {
    return curves
           | std::views::transform([](std::unique_ptr<ON_Curve> curve) static { return stroke_of(std::move(curve)); })
           | std::views::join
           | std::views::as_rvalue
           | std::ranges::to<std::vector>();
}

auto fill_of(const ON_Plane& plane, std::span<const Stroke> loops) -> std::unique_ptr<ON_Hatch, std::default_delete<ON_Object>> {
    ON_SimpleArray<const ON_Curve*> curves;
    std::unique_ptr<ON_Hatch, std::default_delete<ON_Object>> hatch = std::make_unique<ON_Hatch>();
    hatch->SetPlane(plane);
    return values::assign_range(curves, loops | std::views::transform(&Stroke::curve), &decltype(Stroke::curve)::get) && hatch->ReplaceLoops(curves) ? std::move(hatch) : nullptr;
}

auto outlined(std::optional<Stroke> stroke) -> Primitive_cache {
    ON_Plane plane;
    const bool planar = stroke && stroke->curve->IsClosed() && stroke->curve->IsPlanar(&plane);
    std::vector<Stroke> strokes = gathered(std::move(stroke));
    auto fill = planar ? fill_of(plane, strokes) : nullptr;
    return {.strokes = std::move(strokes), .fill = std::move(fill)};
}

auto build_shape(const rhino_shape& shape) -> Primitive_cache {
    Recorder recorder;
    return Shape_source{shape}.AddToDrawCache(recorder, std::bit_cast<ON_Xform>(shape.unit), ON_nil_uuid) ? Primitive_cache{.strokes = std::move(recorder).take()} : Primitive_cache{};
}

}

// --- [BUILDS]

auto snaps_of(const rhino_shape& shape) noexcept -> eRhSnapGeom {
    switch (shape.kind) {
    case rhino_shape_kind_box:
        return sng_box;
    case rhino_shape_kind_plane:
        return normal_of(shape) == CRhinoWidgetGeometry::dn_none ? sng_plane_uv : sng_plane_uvw;
    case rhino_shape_kind_ellipsoid:
        return sng_sphere;
    case rhino_shape_kind_cylinder:
        return sng_cylinder;
    }
    __builtin_verbose_trap("drawing", "shape outside rhino_shape_kind");
}

namespace {

auto needs_render_mesh(const ON_BrepFace& face) -> bool { return face.Mesh(ON::render_mesh) == nullptr; }

auto meshed_form(const ON_Brep& source, const ON_MeshParameters& parameters) -> std::shared_ptr<const ON_Brep> {
    auto form = std::make_shared<ON_Brep>(source);
    ON_SimpleArray<ON_Mesh*> generated;
    const boost::scope::scope_exit release{[&generated] noexcept { std::ranges::for_each(generated, [](ON_Mesh* raw) { const std::unique_ptr<ON_Mesh> owned{raw}; }); }};
    const int faces = form->m_F.Count();
    const bool complete = form->CreateMesh(parameters, generated) == faces && generated.Count() == faces;
    auto missing = std::views::indices(faces) | std::views::filter([&](int index) { return needs_render_mesh(form->m_F[index]); });
    std::ranges::for_each(missing, [&](int index) {
        ON_BrepFace& face = form->m_F[index];
        const std::shared_ptr<const ON_Mesh> mesh{complete && generated[index] != nullptr ? std::exchange(generated[index], nullptr) : face.CreateMesh(parameters)};
        face.SetMesh(ON::render_mesh, mesh);
    });
    return form;
}

}

auto render_form(Solid& solid, CRhinoCacheHandle& filled, std::optional<const CRhinoDoc&> document) -> std::optional<const ON_Brep&> {
    const auto meshed = [&](const ON_Brep& source) -> const ON_Brep& {
        const ON_MeshParameters& parameters = document ? document->Properties().RenderMeshParameters() : ON_MeshParameters::FastRenderMesh;
        const ON_SHA1_Hash key = parameters.GeometrySettingsHash();
        const auto renewed = [&] -> const Render_form& {
            filled.Reset();
            solid.silhouette.reset();
            return solid.rendered.emplace(Render_form{.form = meshed_form(source, parameters), .parameters = key});
        };
        return *(solid.rendered && solid.rendered->parameters == key ? *solid.rendered : renewed()).form;
    };
    return borrowed(solid.form.get()).and_then([&](const ON_Brep& source [[clang::lifetimebound]]) -> std::optional<const ON_Brep&> {
        return solid.rendered || std::ranges::any_of(source.m_F, needs_render_mesh) ? meshed(source) : source;
    });
}

auto object_of(std::optional<const CRhinoDoc&> document, const rhino_uuid& id) -> std::optional<const CRhinoObject&> {
    return document.and_then([&id](const CRhinoDoc& found) { return borrowed(CRhinoObject::FromId(found.RuntimeSerialNumber(), std::bit_cast<ON_UUID>(id))); });
}

// --- [CURVES]

namespace {

auto shows_edge(rhino_geometry_display display, std::invocable auto boundary, std::invocable auto feature) -> bool {
    return display == rhino_geometry_display_boundary ? std::invoke(boundary) : display != rhino_geometry_display_features || std::invoke(feature);
}

auto brep_edges(const ON_Brep& brep, const rhino_geometry_primitive& geometry) -> std::vector<Stroke> {
    const auto shown = [&](const ON_BrepEdge& edge) {
        return shows_edge(geometry.display, [&] { return edge.m_ti.Count() == 1; }, [&] { return !edge.IsSmoothManifoldEdge(geometry.feature_angle); });
    };
    return strokes_of(brep.m_E | std::views::filter(shown) | std::views::transform([](const ON_BrepEdge& edge) static { return std::unique_ptr<ON_Curve>{edge.DuplicateCurve()}; }));
}

auto mesh_edges(const ON_Mesh& mesh, const rhino_geometry_primitive& geometry) -> std::vector<Stroke> {
    const ON_MeshTopology& topology = mesh.Topology();
    const ON_3dPointListRef vertices{&mesh};
    const auto normal_of = [&](const ON_MeshFace& face) {
        ON_3dVector normal = ON_3dVector::ZeroVector;
        return face.ComputeFaceNormal(vertices, normal) && normal.Unitize() ? normal : ON_3dVector::UnsetVector;
    };
    const bool features = geometry.display == rhino_geometry_display_features;
    const auto normals = features ? mesh.m_F | std::views::transform(normal_of) | std::ranges::to<std::vector>() : std::vector<ON_3dVector>{};
    const double cosine = features ? std::cos(geometry.feature_angle) : 0.0;
    const auto exposed = [&](int index) {
        const ON_MeshTopologyEdge& edge = topology.m_tope[index];
        const auto crease = [&] {
            return values::elements_of(edge.m_topfi, 2U)
                .transform([&](std::span<const int> faces) {
                    const auto& first = normals[static_cast<std::size_t>(faces.front())];
                    const auto& last = normals[static_cast<std::size_t>(faces.back())];
                    return !first.IsValid() || !last.IsValid() || ON_DotProduct(first, last) <= cosine;
                })
                .value_or(true);
        };
        return shows_edge(geometry.display, [&] { return edge.m_topf_count == 1; }, [&] { return edge.m_topf_count != 2 || !topology.IsWeldedEdge(index) || crease(); });
    };
    return strokes_of(std::views::indices(topology.TopEdgeCount()) | std::views::filter(exposed) | std::views::transform([&](int index) -> std::unique_ptr<ON_Curve> {
        return std::make_unique<ON_LineCurve>(topology.TopEdgeLine(index));
    }));
}

auto subd_edges(const ON_SubD& subd, rhino_geometry_display display) -> std::vector<Stroke> {
    const auto shown = [display](const ON_SubDEdge& held) {
        return shows_edge(display, [&] { return held.FaceCount() == 1U; }, [&] { return held.FaceCount() != 2U || held.IsCrease() || held.IsSharp(); });
    };
    auto cursor = subd.EdgeIterator();
    std::vector<Stroke> strokes;
    std::ranges::for_each(std::views::indices(subd.EdgeCount()), [&](unsigned int) {
        const auto edge = borrowed(cursor++);
        strokes.append_range(stroke_of(std::unique_ptr<ON_Curve>{edge && shown(*edge) ? edge->EdgeSurfaceCurve(true) : nullptr}) | std::views::as_rvalue);
    });
    return strokes;
}

auto build_geometry(const Reader& reader, const rhino_geometry_primitive& geometry) -> Primitive_cache {
    const auto material = [&] {
        const ON_wString& texture = text_of(reader.rows(), geometry.texture);
        ON_Material finish;
        const bool textured = !texture.IsEmpty() && finish.AddTexture(static_cast<const wchar_t*>(texture), ON_Texture::TYPE::bitmap_texture) >= 0;
        finish.SetDisableLighting(geometry.lighting == rhino_preview_lighting_unlit || (geometry.lighting == rhino_preview_lighting_automatic && textured));
        finish.SetShine(static_cast<double>(geometry.gloss) * ON_Material::MaxShine);
        return CDisplayPipelineMaterial{finish};
    };
    const auto display = geometry.display;
    const bool wires = display == rhino_geometry_display_edges || display == rhino_geometry_display_boundary || display == rhino_geometry_display_features;
    const bool silhouette = display == rhino_geometry_display_silhouette;
    const auto built = [&](std::invocable auto edges, std::invocable auto contour, std::invocable auto surface) {
        const auto solid = [&] { return Primitive_cache{.solid = std::make_unique<Solid>(silhouette ? std::invoke(contour) : std::invoke(surface))}; };
        return wires ? Primitive_cache{.strokes = std::invoke(edges)} : solid();
    };
    const auto with_brep = [&](const std::shared_ptr<const ON_Brep>& form) {
        const auto surface = [&] {
            auto edges = display == rhino_geometry_display_default ? form->m_E | std::views::transform(nurbs_of) | std::views::join | std::ranges::to<std::vector>() : std::vector<ON_NurbsCurve>{};
            return Solid{.form = form, .edges = std::move(edges), .material = material()};
        };
        return form ? built([&] { return brep_edges(*form, geometry); }, [&] { return Solid{.form = form}; }, surface) : Primitive_cache{};
    };
    return reader.rows().geometries[geometry.geometry].visit(Overloaded{
        [&](const std::shared_ptr<const ON_Curve>& curve) {
            auto stroke = stroke_of(std::unique_ptr<ON_Curve>{curve->DuplicateCurve()});
            return wires ? Primitive_cache{.strokes = gathered(std::move(stroke))} : outlined(std::move(stroke));
        },
        [&](const std::shared_ptr<const ON_Hatch>& hatch) {
            decltype(Primitive_cache::fill) copy{wires ? nullptr : hatch->Duplicate()};
            return Primitive_cache{
                .strokes = strokes_of(std::views::indices(hatch->LoopCount()) | std::views::transform([&hatch](int loop) { return std::unique_ptr<ON_Curve>{hatch->LoopCurve3d(loop)}; })),
                .fill = std::move(copy)
            };
        },
        [&](const std::shared_ptr<const ON_Mesh>& mesh) {
            const auto contour = [&] {
                auto object = std::make_unique<CRhinoMeshObject>();
                object->SetMesh(mesh);
                return Solid{.silhouette = std::move(object)};
            };
            return built([&] { return mesh_edges(*mesh, geometry); }, contour, [&] { return Solid{.material = material()}; });
        },
        with_brep,
        [&](const std::shared_ptr<const ON_Surface>& surface) { return with_brep(std::shared_ptr<const ON_Brep>{surface->BrepForm()}); },
        [&](const std::shared_ptr<const ON_SubD>& subd) {
            return built([&] { return subd_edges(*subd, display); },
                [&] { return Solid{.form = std::shared_ptr<const ON_Brep>{subd->BrepForm()}}; },
                [&] { return Solid{.subd = CRhinoSubDDisplay::Create(*subd), .material = material()}; });
        },
        [](const std::shared_ptr<const ON_Annotation>& annotation) {
            decltype(Solid::annotation) copy{annotation->Duplicate()};
            return Primitive_cache{.solid = copy ? std::make_unique<Solid>(Solid{.annotation = std::move(copy)}) : nullptr};
        },
        [](const One_of<std::shared_ptr<const ON_PointCloud>, std::shared_ptr<const ON_TextDot>, std::shared_ptr<const ON_Light>, std::shared_ptr<const ON_NurbsCage>> auto&) static {
            return Primitive_cache{};
        }
    });
}

auto samples_of(const Reader& reader, const rhino_path& path) {
    const std::span<const rhino_scalar> samples = slice(reader.rows().scalars, path.samples);
    const std::span<const rhino_scalar> spans = slice(reader.rows().scalars, path.spans);
    const auto value = [&](const rhino_scalar& scalar) noexcept { return evaluate(reader, scalar); };
    const ON_Interval abscissa{value(spans[0]), value(spans[1])};
    const ON_Interval ordinate{value(spans[2]), value(spans[3])};
    const auto last = static_cast<double>(samples.size() - 1U);
    return std::views::indices(samples.size()) | std::views::transform([&reader, samples, abscissa, ordinate, last](std::size_t index) {
        return ON_3dPoint{abscissa.ParameterAt(static_cast<double>(index) / last), ordinate.ParameterAt(evaluate(reader, samples[index])), 0.0};
    });
}

// --- [BUILDS]

auto build_sector(const Reader& reader, const rhino_sector& sector) -> Primitive_cache {
    const auto [inner, outer] = std::ranges::minmax({evaluate(reader, sector.inner), evaluate(reader, sector.outer)});
    const double from = evaluate(reader, sector.from);
    const double to = evaluate(reader, sector.to);
    const ON_Plane plane = frame_at(reader, sector.origin, sector.xaxis, sector.yaxis);
    const double sweep = std::abs(to - from);
    const bool full = sweep >= ON_2PI || equal(sweep, ON_2PI);
    const double start = std::remainder(from, ON_2PI);
    const double span = full ? ON_2PI : sweep;
    const ON_Interval angles = from <= to ? ON_Interval{start, start + span} : ON_Interval{start - span, start};
    const auto arc_at = [&](double radius) { return std::make_unique<ON_ArcCurve>(ON_Arc{ON_Circle{plane, radius}, angles}); };
    const auto arc = [&] {
        std::unique_ptr<ON_Curve> curve = arc_at(outer);
        const bool directed = from <= to || curve->Reverse();
        return Primitive_cache{.strokes = gathered(stroke_of(directed ? std::move(curve) : nullptr, heads_of(sector.start_arrow, sector.end_arrow)))};
    };
    const auto region = [&] {
        std::unique_ptr<ON_Curve> hub = inner > 0.0 ? arc_at(inner) : nullptr;
        const auto wedge = [&] {
            auto boundary = std::make_unique<ON_PolyCurve>();
            const auto append = [&](std::unique_ptr<ON_Curve> curve) { return boundary->Append(curve.get()) && curve.release() != nullptr; };
            const auto reach = [&](const ON_3dPoint& end) { return append(std::make_unique<ON_LineCurve>(boundary->PointAtEnd(), end)); };
            const bool found = append(arc_at(outer)) && reach(hub ? hub->PointAtEnd() : plane.origin) && (!hub || (hub->Reverse() && append(std::move(hub)))) && reach(boundary->PointAtStart());
            return gathered(stroke_of(found ? std::move(boundary) : nullptr));
        };
        auto loops = full ? gathered(stroke_of(arc_at(outer)), stroke_of(std::move(hub))) : wedge();
        auto hatched = fill_of(plane, loops);
        return Primitive_cache{.strokes = std::move(loops), .fill = std::move(hatched)};
    };
    const bool useful = ON_IsValidPositiveNumber(outer) && ON_IsValid(inner) && ON_IsValid(from) && ON_IsValid(to) && angles.IsIncreasing();
    return !useful ? Primitive_cache{} : equal(outer, inner) ? arc() : region();
}

auto build_path(const Reader& reader, const rhino_path& path) -> Primitive_cache {
    auto curve = path.curve.places.count > 0U ? curve_through(places_of(reader, path.curve.places), path.curve) : curve_through(samples_of(reader, path), path.curve);
    return outlined(stroke_of(std::move(curve), heads_of(path.start_arrow, path.end_arrow)));
}

auto cache_of(const Reader& reader, const Primitive& row) -> Primitive_cache {
    return row.shape.visit(Overloaded{
        [&](const rhino_geometry_primitive& geometry) { return build_geometry(reader, geometry); },
        [&](const rhino_sector& sector) { return build_sector(reader, sector); },
        [&](const rhino_path& path) { return build_path(reader, path); },
        [&reader](const rhino_ruler& ruler) {
            const auto track = track_of(reader, ruler.track);
            return Primitive_cache{.strokes = gathered(stroke_of(track ? ruler_curve_of(reader, ruler, *track) : nullptr))};
        },
        [](const rhino_shape& shape) static { return build_shape(shape); },
        [&](const rhino_place& point) { return Primitive_cache{.anchor = place_of(reader, point)}; },
        [&](const One_of<rhino_label, rhino_burst> auto& anchored) { return Primitive_cache{.anchor = place_of(reader, anchored.at)}; },
        [&](const rhino_image& image) { return Primitive_cache{.anchor = place_of(reader, image.at), .image_half = 0.5 * ON_2dVector{evaluate(reader, image.width), evaluate(reader, image.height)}}; },
        [&](const rhino_inset& inset) {
            const auto places = places_of(reader, inset.anchor);
            return Primitive_cache{.anchor = places.empty() ? place_of(reader, inset.center) : places.front()};
        },
        [](const One_of<rhino_uuid, rhino_field, rhino_picture> auto&) static { return Primitive_cache{}; }
    });
}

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

auto extent_of(const Reader& reader, std::uint32_t primitive, const Primitive_cache& built) -> ON_BoundingBox {
    const auto stated =
        as<rhino_geometry_primitive>(reader.rows().primitives[primitive])
            .transform([&reader](const rhino_geometry_primitive& geometry) { return reader.rows().geometries[geometry.geometry].visit([](const auto& held) static { return held->BoundingBox(); }); })
            .value_or(built.anchor.IsValid() ? ON_BoundingBox{built.anchor, built.anchor} : ON_BoundingBox::EmptyBoundingBox);
    const auto filled = borrowed(built.fill.get()).transform([](const ON_Hatch& hatch) static { return hatch.BoundingBox(); });
    return std::ranges::fold_left(built.strokes | std::views::transform(&Stroke::bounds), united(stated, filled.value_or(ON_BoundingBox::EmptyBoundingBox)), united);
}

}

auto Primitive_cache::image_box(const ON_Xform& screen, double dpi) const -> ON_BoundingBox {
    return image_half
        .and_then([&](const ON_2dVector& extent) {
            const ON_2dVector half = dpi * extent;
            return screen_point(screen, anchor).transform([&](const ON_2dPoint& center) { return ON_BoundingBox{center - half, center + half}; });
        })
        .value_or(ON_BoundingBox::EmptyBoundingBox);
}

auto build(const Reader& reader, std::uint32_t primitive) -> const Primitive_cache& {
    Primitive_cache& held = reader.cache(primitive);
    const Primitive_key key{.defined = reader.list().defined, .values = digest_of(reader, reader.rows().primitives[primitive]), .primitive = primitive};
    const auto rebuilt = [&] -> const Primitive_cache& {
        const Primitive& stated = reader.rows().primitives[primitive];
        Primitive_cache built = cache_of(reader, stated);
        const auto hatch_pattern = [&] {
            ON_HatchLine line;
            line.SetAngleRadians(stated.hatch_angle);
            line.SetOffset(ON_2dVector::YAxis);
            auto pattern = std::make_unique<ON_HatchPattern>();
            pattern->SetFillType(ON_HatchPattern::HatchFillType::Lines);
            pattern->AddHatchLine(line);
            return pattern;
        };
        built.gradient = gradient_of(reader, stated.fill).or_else([&] { return built.fill ? gradient_of(*built.fill) : std::nullopt; });
        built.hatch = built.fill && stated.hatch_pitch > 0.0 ? hatch_pattern() : nullptr;
        built.bounds = extent_of(reader, primitive, built);
        built.marks = std::move(held.marks);
        built.text = std::move(held.text);
        built.capture = as<rhino_inset>(stated) ? std::move(held.capture) : nullptr;
        built.key = key;
        held = std::move(built);
        return held;
    };
    return held.key == key ? held : rebuilt();
}

// --- [FILLS]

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
    const bool screen = path.screen_rectangle && !ramp_of(built, style);
    return screen && box.Transform(device) ? valid(box) : std::nullopt;
}

auto fills(const Primitive_cache& built, const Resolved_style& style) -> bool { return built.fill && (painted(style.fill, style.opacity) || ramp_of(built, style)); }

namespace {

auto point_style(const Resolved_style& resolved, bool visible) -> std::optional<ERhinoPointStyle> {
    const auto style = point_styles.decode(resolved.row.get().point_style);
    return visible && style ? std::optional{*style} : std::nullopt;
}

// --- [DRAWING]

auto draw_layers(CRhinoDisplayPipeline& pipeline, const std::optional<Layer>& halo, const Layer& base, std::invocable<const Layer&> auto draw) -> void {
    std::ranges::for_each(halo, [&](const Layer& layer) { draw_translucent(pipeline, [&] { std::invoke(draw, layer); }); });
    std::invoke(draw, base);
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

auto draw_fill(const Draw_pass& target, Primitive_cache& built, const Primitive& row, std::optional<const Gradient&> ramp, const Resolved_style& style) -> void {
    CRhinoDisplayPipeline& pipeline = target.pipeline;
    const auto graded = ramp && ramp->stops.Count() > 1 ? ramp : std::nullopt;
    const auto plain = ramp.transform([&](const Gradient& paint) { return with_opacity(paint.stops[0].m_color, style.opacity); }).or_else([&] { return painted(style.fill, style.opacity); });
    const auto draw_region = [&] {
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
        const auto solid = [&] { std::ranges::for_each(plain, flat); };
        graded ? gradient(*graded) : solid();
    };
    const auto draw_lines = [&](CRhinoDisplayEngine& engine) {
        const ON_Plane& plane = built.fill->Plane();
        const ON_Xform device = target.view.get().device * pipeline.ModelTransform();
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
        const auto spacing = width > 0.0F ? projected(device, plane.origin).and_then(pitch_at) : std::nullopt;
        std::ranges::for_each(spacing, [&](double pitch) {
            const ON_Hatch& hatch = hatch_at(built, pitch);
            const auto gradient = [&] {
                std::ranges::for_each(pattern_lines(*built.hatch, hatch),
                    [&](const ON_SimpleArray<ON_Line>& lines) { draw_gradient_lines(pipeline, std::span{lines}, width, *graded, faded(graded->stops, style.opacity)); });
            };
            const auto flat = [&] {
                std::ranges::for_each(plain.or_else([&] { return painted(style.stroke, style.opacity); }),
                    [&](const ON_Color& color) { engine.DrawHatch(hatch, built.hatch.get(), width, color, ON_Color::UnsetColor, &built.filled); });
            };
            draw_translucent(pipeline, [&] { graded ? gradient() : flat(); });
        });
    };
    const auto lined = built.hatch ? borrowed(pipeline.Engine()) : std::nullopt;
    lined ? draw_lines(*lined) : draw_region();
}

auto draw_cache(const Draw_pass& target, const Reader& reader, std::uint32_t primitive, const Resolved_style& style) -> void {
    CRhinoDisplayPipeline& pipeline = target.pipeline;
    const View& view = target.view;
    Primitive_cache& built = reader.cache(primitive);
    const Primitive& row = reader.rows().primitives[primitive];
    const auto engine = borrowed(pipeline.Engine());
    const bool comparative = target.shown == viewport::Depth_test::Shown::behind && magic_enum::enum_flags_test(style.row.get().flags, rhino_style_flags_xray);
    const auto halo = halo_of(style);
    const auto ramp = ramp_of(built, style);
    const auto gradient = built.fill ? std::nullopt : ramp;
    const auto tinted = [&](double along, const ON_3dPoint& point, const std::optional<ON_Color>& plain) {
        return gradient.transform([&](const Gradient& held) { return sample_gradient(held, along, point, style.opacity); }).or_else([&] { return plain; });
    };
    const auto first_stop = [&] {
        return gradient.and_then([&](const Gradient& held) {
            auto colors = held.stops | std::views::transform([&](const ON_ColorStop& stop) { return painted(stop.m_color, style.opacity); }) | std::views::join;
            const auto first = colors.begin();
            return first == colors.end() ? std::nullopt : std::optional{*first};
        });
    };
    const Layer base{.spread = 0.0F, .stroke = painted(style.stroke, style.opacity).or_else(first_stop), .accent = painted(style.ink, style.opacity)};
    const auto ruler = as<rhino_ruler>(row);
    const bool grid = ruler && ruler->across.t0 < ruler->across.t1;
    const bool placed = reader.source() == Source::current && reader.evaluation().labels_placed();
    const auto marks = ruler ? std::optional<const Marks&>{placed ? built.marks : marks_of(reader, primitive, view, pipeline)} : std::nullopt;
    const auto ticks = marks && !marks->lines.empty() ? engine : std::nullopt;
    const bool layered = magic_enum::enum_flags_test(style.row.get().flags, rhino_style_flags_add) || gradient || built.strokes.size() > 1U || ticks;
    const auto draw_grid = [&](CRhinoDisplayEngine& held, const Layer& layer) {
        const ON_Xform screen = view.device * pipeline.ModelTransform();
        const auto pointer = reader.pointer();
        const double diagonal = std::hypot(view.port.Width(), view.port.Height());
        const double pitch = std::max(ruler->tick_spacing * style.dpi, 1.0);
        std::ranges::for_each(std::views::zip(marks->lines, marks->major), [&](const auto& tick) {
            const auto& [line, major] = tick;
            const double radius = (major ? ruler->major_reach : ruler->minor_reach) * style.dpi;
            const float width = pixel_length(style, major ? style.width : ruler->minor_width) + layer.spread;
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
                (pointer && radius > 0.0) ? fade_line() : held.DrawLinesNoClip(1, &line, color, width);
            });
        });
    };
    const auto draw_layer = [&](const Layer& layer) {
        const auto shaded = layer.spread == 0.0F ? gradient : std::nullopt;
        const auto draw_ticks = [&](CRhinoDisplayEngine& held) {
            const float thickness = pixel_length(style, style.width) + layer.spread;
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
                draw_outline(target, stroke, ink, style);
            });
        };
        const auto draw_paths = [&] {
            std::ranges::for_each(ticks, draw_ticks);
            std::ranges::for_each(built.strokes, draw_stroke_layer);
        };
        const auto draw_lattice = [&] { std::ranges::for_each(ticks, [&](CRhinoDisplayEngine& held) { draw_grid(held, layer); }); };
        grid ? draw_lattice() : draw_paths();
    };
    const auto region = !comparative ? borrowed(built.fill.get()) : std::nullopt;
    std::ranges::for_each(region, [&](const ON_Hatch&) { draw_fill(target, built, row, ramp, style); });
    const auto filled_marks = comparative ? std::nullopt : marks;
    std::ranges::for_each(filled_marks | std::views::transform([](const Marks& held) static { return std::span{held.cells}; }) | std::views::join, [&](const Ruler_cell& cell) {
        const ON_3dPoint center = 0.25 * (cell.corners[0] + cell.corners[1] + cell.corners[2] + cell.corners[3]);
        std::ranges::for_each(tinted(cell.along, center, base.stroke), [&](const ON_Color& color) {
            const auto paint = [&] { pipeline.DrawPolygon(cell.corners.data(), static_cast<int>(cell.corners.size()), color, true); };
            color.Alpha() > 0 ? draw_translucent(pipeline, paint) : paint();
        });
    });
    draw_layers(pipeline, layered ? halo : std::nullopt, base, draw_layer);
    std::ranges::for_each(
        built.strokes, [&](Stroke& stroke) { draw_heads(target, stroke, style, [&](double end, const ON_3dPoint& point) { return tinted(end, point, stroke.inked ? base.accent : base.stroke); }); });
}

auto draw_geometry(const Draw_pass& target, const Reader& reader, const rhino_geometry_primitive& row, std::uint32_t primitive, const Resolved_style& style) -> void {
    CRhinoDisplayPipeline& pipeline = target.pipeline;
    const Geometry& geometry = reader.rows().geometries[row.geometry];
    Primitive_cache& built = reader.cache(primitive);
    const ON_Color fill = with_opacity(style.fill, style.opacity);
    const ON_Color stroke = with_opacity(style.stroke, style.opacity);
    const ON_Color ink = with_opacity(style.ink, style.opacity);
    const auto outline = style.width > 0.0 ? painted(style.stroke, style.opacity) : std::nullopt;
    const auto solid = borrowed(built.solid.get());
    const auto draw_silhouette = [&](Solid& held, const ON_Color& color) {
        const auto form = render_form(held, built.filled, document_of(reader.evaluation().view));
        const auto created = [&held](const ON_Brep& source) {
            auto object = std::make_unique<CRhinoBrepObject>();
            object->SetBrep(std::make_unique<ON_Brep>(source).release());
            held.silhouette = std::move(object);
            return borrowed(held.silhouette.get());
        };
        const auto silhouette = held.silhouette ? borrowed(held.silhouette.get()) : form.and_then(created);
        std::ranges::for_each(silhouette, [&](const CRhinoObject& object) {
            auto lengths = style.dash.pixels<double>(1.0);
            auto spans = lengths | std::ranges::to<std::vector>();
            std::partial_sum(spans.begin(), spans.end(), spans.begin());
            const double cycle = spans.empty() ? 0.0 : spans.back();
            const auto rasterized = [&] {
                constexpr unsigned int width = std::numeric_limits<UINT>::digits;
                const auto period = static_cast<unsigned int>(std::clamp(std::round(cycle * style.dpi), 2.0, static_cast<double>(width)));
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
            draw_layers(pipeline, halo_of(style), Layer{.spread = 0.0F, .stroke = color, .accent = color}, [&](const Layer& layer) {
                pipeline.DrawSilhouette(&object, pixel_length(style, style.width) + layer.spread, *layer.stroke, pattern);
            });
        });
    };
    const bool faces = row.display == rhino_geometry_display_faces;
    const bool patterned = faces && solid && visible(fill) && row.pattern;
    const auto attached = [&](const List& list) {
        return target.scene.get().lists.find(list.handle).transform([&list](const std::shared_ptr<List>& current) { return current.get() == &list; }).value_or(false);
    };
    const bool submitted = (patterned ? target.live : std::nullopt)
                               .transform([&](const List& list) {
                                   return attached(list) && draw_translucent(pipeline, [&] {
                                       return list.registration.ask(&rhino_display_callbacks::paint, reader.list().defined, primitive, values::argb_of(fill), &pipeline).has_value();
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
            borrowed(held.form.get()), [&](const ON_Brep& form) { std::ranges::for_each(wires, [&](const ON_Color& wire) { pipeline.DrawBrep(&form, wire, 1, false, &held.wires); }); });
    };
    const auto colored = [&](std::invocable auto drawn) {
        pipeline.PushObjectColor(stroke);
        const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopObjectColor(); }};
        std::invoke(drawn);
    };
    const auto draw_model = [&] {
        geometry.visit(Overloaded{
            [&](const std::shared_ptr<const ON_PointCloud>& cloud) {
                std::ranges::for_each(
                    point_style(style, outline.has_value()), [&](ERhinoPointStyle shape) { pipeline.DrawPointCloud(*cloud, pixel_length(style, style.extent), shape, stroke, &built.filled); });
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
                    const float thickness = pixel_length(style, style.width > 0.0 ? style.width : 1.0);
                    std::ranges::for_each(painted(style.ink, style.opacity),
                        [&](const ON_Color& written) { return viewport::draw_annotation(pipeline, *held.annotation, {.argb = values::argb_of(written)}, thickness, built.filled); });
                });
            },
            [&](const std::shared_ptr<const ON_TextDot>& dot) { pipeline.DrawDot(*dot, fill, ink, stroke, &built.filled); },
            [&](const std::shared_ptr<const ON_Light>& light) { pipeline.DrawLight(*light, stroke); },
            [&](const std::shared_ptr<const ON_NurbsCage>& cage) { colored([&] { pipeline.DrawNurbsCage(*cage); }); },
            [&]<One_of<ON_Brep, ON_Surface> Built>(const std::shared_ptr<const Built>&) { std::ranges::for_each(solid, draw_form); },
            []<One_of<ON_Curve, ON_Hatch> Built>(const std::shared_ptr<const Built>&) {}
        });
    };
    const auto draw_edges = [&] {
        const int bias = pipeline.ZBiasMode();
        pipeline.SetZBiasMode(ZBM_TOWARDS_CAMERA);
        const boost::scope::scope_exit restored{[&pipeline, bias] noexcept { pipeline.SetZBiasMode(bias); }};
        std::ranges::for_each(outline, [&](const ON_Color& color) {
            const Ink pen{.color = color, .spread = 0.0F, .halo = halo_of(style)};
            std::ranges::for_each(built.strokes, [&](Stroke& edge) { draw_outline(target, edge, pen, style); });
        });
    };
    const auto silhouette = [&] { std::ranges::for_each(solid, [&](Solid& held) { std::ranges::for_each(outline, [&](const ON_Color& color) { draw_silhouette(held, color); }); }); };
    const bool standard = row.display == rhino_geometry_display_default;
    const bool cached = standard && (!built.strokes.empty() || built.fill);
    cached ? draw_cache(target, reader, primitive, style) : standard || faces ? draw_model() : row.display == rhino_geometry_display_silhouette ? silhouette() : draw_edges();
}

}

auto bounds_of(const Reader& reader, std::uint32_t primitive) -> ON_BoundingBox {
    constexpr auto at = [](const ON_3dPoint& point) static { return ON_BoundingBox{point, point}; };
    return reader.rows().primitives[primitive].shape.visit(Overloaded{
        [](const rhino_picture& picture) static {
            ON_BoundingBox sheet{ON_3dPoint::Origin, ON_3dPoint{1.0, 1.0, 0.0}};
            return !lies_flat(picture) && sheet.Transform(sheet_of(picture)) ? sheet : ON_BoundingBox::EmptyBoundingBox;
        },
        [&](const rhino_field& field) { return std::ranges::fold_left(corners_of(field) | std::views::transform(at), ON_BoundingBox::EmptyBoundingBox, united); },
        [&](const rhino_uuid& item) {
            return object_of(document_of(reader.evaluation().view), item).transform([](const CRhinoObject& object) static { return object.BoundingBox(); }).value_or(ON_BoundingBox::EmptyBoundingBox);
        },
        [&](const One_of<rhino_geometry_primitive, rhino_place, rhino_sector, rhino_path, rhino_ruler, rhino_shape, rhino_label, rhino_image, rhino_burst, rhino_inset> auto&) {
            return reader.cache(primitive).bounds;
        }
    });
}

namespace {

auto part_bounds(const Reader& reader) -> ON_BoundingBox {
    const Placement& placement = reader.placement();
    const Part_facts& facts = reader.rows().facts[reader.part()];
    const Evaluation& evaluation = reader.evaluation();
    const auto bounds_at = [&](const ON_Xform& transform, std::uint32_t primitive) {
        ON_BoundingBox placed = bounds_of(reader, primitive);
        const auto padded = [&] {
            const Primitive& stated = reader.rows().primitives[primitive];
            const auto style = as<rhino_ruler>(stated).transform([](const rhino_ruler& ruler) static { return std::uint32_t{ruler.label_style}; }).or_else([&] {
                return is_shape<rhino_label>(stated) ? std::optional{std::uint32_t{reader.row().style}} : std::nullopt;
            });
            double pixels = 0.0;
            const double extent = style && evaluation.view.viewport && evaluation.view.viewport->GetWorldToScreenScale(placed.Center(), &pixels) && pixels > 0.0
                                      ? resolved_style_of(reader, *style, placement.state, evaluation.at).font_size * evaluation.dpi / pixels
                                      : 0.0;
            const ON_3dVector reach{extent, extent, extent};
            return ON_BoundingBox{placed.m_min - reach, placed.m_max + reach};
        };
        return placed.IsValid() && placed.Transform(transform) ? padded() : ON_BoundingBox::EmptyBoundingBox;
    };
    return std::ranges::fold_left(std::views::indices(facts.pinned ? 0U : placement.copies), ON_BoundingBox::EmptyBoundingBox, [&](const ON_BoundingBox& joined, std::uint32_t copy) {
        return std::ranges::fold_left(facts.primitives_on(copy) | std::views::transform(std::bind_front(bounds_at, placement.frame.placed(copy))), joined, united);
    });
}

auto measure_bounds(const List_snapshot& list, Evaluation& evaluation, std::ranges::input_range auto&& parts) -> ON_BoundingBox {
    const auto measured = [&] {
        auto boxes = parts | std::views::transform([&](std::uint32_t part) { return part_bounds(Reader{list, evaluation, part}); });
        return std::ranges::fold_left(boxes, ON_BoundingBox::EmptyBoundingBox, united);
    };
    return list.rows->referencing ? measured() : evaluation.bounds ? *evaluation.bounds : evaluation.bounds.emplace(measured());
}

auto list_bounds(const List_snapshot& list, Evaluation& evaluation) -> ON_BoundingBox {
    auto visible = indices_of(list.rows->parts) | std::views::filter([&](std::uint32_t part) { return evaluation.placements[part].shown > 0.0 && !list.marked[part].hidden; });
    return magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_hidden) ? ON_BoundingBox::EmptyBoundingBox : measure_bounds(list, evaluation, visible);
}

}

auto bounds_of(List& list, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox {
    const std::optional<const CRhinoDisplayPipeline&> pipeline = viewport.and_then([](const CRhinoViewport& held) { return borrowed<const CRhinoDisplayPipeline>(held.DisplayPipeline()); });
    return !viewport                                          ? list.read(now, [&] { return list_bounds(list, viewless(list, now)); })
           : pipeline && pipeline->GetRhinoVP() == &*viewport ? bounds_of(list, *pipeline, now)
                                                              : ON_BoundingBox::EmptyBoundingBox;
}

auto bounds_of(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> ON_BoundingBox {
    return list.read(now, [&] {
        return prepare_frame(list, pipeline, now, true)
            .transform([&](Evaluation& evaluation) {
                const ON_BoundingBox current = list_bounds(list, evaluation);
                const auto departed = [&](Departure& departure) {
                    return departure.shown_in(evaluation.view)
                        .transform([&departure](Evaluation& held) { return measure_bounds(*held.published, held, departure.parts); })
                        .value_or(ON_BoundingBox::EmptyBoundingBox);
                };
                return evaluation.complete ? current : std::ranges::fold_left(list.departures | std::views::transform(departed), current, united);
            })
            .value_or(ON_BoundingBox::EmptyBoundingBox);
    });
}

auto span_of(List& list, const CRhinoViewport& viewport, std::uint32_t part, Clock::time_point now) -> std::optional<double> {
    return list.read(now, [&] {
        return (part < list.rows->parts.size() ? shown_in(list, viewport) : std::nullopt).and_then([&](Evaluation& evaluation) -> std::optional<double> {
            const auto snapshot = list.shown(evaluation);
            const ON_BoundingBox box = screen_box_of(Reader{*snapshot, evaluation, part});
            const double extent = box.IsValid() ? std::max(box.m_max.x - box.m_min.x, box.m_max.y - box.m_min.y) / evaluation.dpi : 0.0;
            return extent > 0.0 ? std::optional{extent} : std::nullopt;
        });
    });
}

namespace {

auto clipped_field(std::span<const ON_2dPoint> outline, const ON_Xform& model, const ON_Plane& plane, std::span<const ON_PlaneEquation> planes) -> std::vector<ON_2dPoint> {
    const auto clip = [&](const std::vector<ON_2dPoint>& polygon, const ON_PlaneEquation& boundary) {
        const auto distance = [&](const ON_2dPoint& at) { return boundary.ValueAt(model * plane.PointAt(at.x, at.y)); };
        const auto cut = [&](const ON_2dPoint& from, const ON_2dPoint& to) {
            const double start = distance(from);
            const double finish = distance(to);
            const auto crossing = [&] { return from + (start / (start - finish)) * (to - from); };
            const bool enters = start > 0.0 && finish < 0.0;
            const bool exits = start < 0.0 && finish > 0.0;
            return std::array{enters || exits ? std::optional{crossing()} : std::nullopt, finish <= 0.0 ? std::optional{to} : std::nullopt};
        };
        const auto edges = [&] {
            return std::views::concat(std::views::single(polygon.back()), polygon) | std::views::pairwise_transform(cut) | std::views::join | std::views::join | std::ranges::to<std::vector>();
        };
        return polygon.empty() ? polygon : edges();
    };
    return std::ranges::fold_left(planes, std::vector<ON_2dPoint>{std::from_range, outline}, clip);
}

auto draw_field(const Draw_pass& target, const Reader& reader, const rhino_field& field, const Resolved_style& style) -> std::expected<void, values::Rhino_error> {
    const CRhinoDisplayPipeline& pipeline = target.pipeline;
    const View& view = target.view;
    const ON_Plane plane = *values::plane_of(field.plane);
    const ON_Xform model = pipeline.ModelTransform();
    const std::array outline{ON_2dPoint{field.left, field.bottom}, ON_2dPoint{field.right, field.bottom}, ON_2dPoint{field.right, field.top}, ON_2dPoint{field.left, field.top}};
    const auto clipping = clip_planes(pipeline);
    const auto footprint = clipped_field(outline, model, plane, std::span{clipping});
    const auto shade = [&](Shaders& shaders, const viewport::Pass& pass) {
        const auto encode = [&](const ON_Xform& projection) {
            const auto scalars = slice(reader.rows().scalars, field.scalars)
                                 | std::views::transform([&](const rhino_scalar& scalar) { return static_cast<float>(evaluate(reader, scalar)); })
                                 | std::ranges::to<std::vector>();
            const auto hand = reader.pointer().and_then([&](const ON_2dPoint& at) {
                ON_Line ray;
                ON_Plane surface = plane;
                double parameter{};
                const bool hit = view.viewport && surface.Transform(model) && view.viewport->GetFrustumLine(at.x, at.y, ray) && ON_Intersect(ray, surface, &parameter);
                return hit ? std::optional{ray.PointAt(parameter)} : std::nullopt;
            });
            const simd_float4 pointer =
                hand.transform([](const ON_3dPoint& point) static { return simd_float4{static_cast<float>(point.x), static_cast<float>(point.y), static_cast<float>(point.z), 1.0F}; })
                    .value_or(simd_float4{});
            const simd_float4 tint = rgba(with_opacity(style.fill, style.opacity));
            const auto corner = [&](const ON_2dPoint& at) {
                const ON_3dPoint world = model * plane.PointAt(at.x, at.y);
                return rhino_widget_surface_corner{.clip = clipped(projection * ON_4dPoint{world}), .world = packed(world), .plane = {static_cast<float>(at.x), static_cast<float>(at.y)}};
            };
            const auto fan = [first = corner(footprint.front()), &corner](const ON_2dPoint& from, const ON_2dPoint& to) { return std::array{first, corner(from), corner(to)}; };
            const auto vertices = footprint | std::views::drop(1U) | std::views::pairwise_transform(fan) | std::views::join | std::ranges::to<std::vector>();
            return shaders.pipelines()
                .bind(pass, shaders.surface((__bridge id<MTLFunction>)field.program), {.shown = target.shown})
                .and_then([&] { return scalars.empty() ? all<values::Rhino_error>() : viewport::bind_bytes(pass.encoder, std::as_bytes(std::span{scalars}), MTLRenderStageFragment, 1U); })
                .and_then([&] {
                    [pass.encoder setFragmentBytes:&pointer length:sizeof(pointer) atIndex:0U];
                    [pass.encoder setFragmentBytes:&tint length:sizeof(tint) atIndex:2U];
                    return draw_surface(pass.encoder, MTLPrimitiveTypeTriangle, vertices);
                });
        };
        return present(pass.projection(), values::Rhino_error::invalid).and_then(encode);
    };
    return footprint.size() < 3U ? all<values::Rhino_error>() : draw_shaded(target, shade);
}

auto draw_burst(const Draw_pass& target, const Reader& reader, const rhino_burst& burst, const ON_3dPoint& at, const Resolved_style& style) -> std::expected<void, values::Rhino_error> {
    const auto& starts = reader.list().bursts;
    const auto start = starts.find({reader.part(), burst.seed});
    const auto& frame = reader.evaluation().frame;
    const auto progress =
        start != starts.end() && !reader.evaluation().complete && frame && burst.count > 0U ? std::optional{static_cast<float>(Clock::elapsed(start->second, frame->at) / burst.span)} : std::nullopt;
    const auto scatter = [&](float elapsed) {
        const ON_3dPoint world = target.pipeline.get().ModelTransform() * at;
        const simd_float4 color = rgba(with_opacity(style.stroke, style.opacity * (1.0 - double{elapsed})));
        const double diameter = 2.0 * std::max(style.extent, style.width) * style.dpi;
        return draw_shaded(target, [&](Shaders& shaders, const viewport::Pass& pass) {
            const auto& port = pass.metadata.get().viewport_port;
            const auto encode = [&](const ON_3dPoint& center) {
                return shaders.pipelines().bind(pass, shaders.burst()).transform([&] {
                    const rhino_widget_burst_uniforms uniforms{
                        .color = color,
                        .center = {static_cast<float>(center.x), static_cast<float>(center.y)},
                        .extent = {static_cast<float>(diameter / port.width), static_cast<float>(diameter / port.height)},
                        .seed = burst.seed,
                        .progress = elapsed,
                        .point_size = static_cast<float>(style.dpi),
                        .swelling = 3.0F,
                        .solid = 0.3F
                    };
                    [pass.encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
                    [pass.encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
                    [pass.encoder drawPrimitives:MTLPrimitiveTypePoint vertexStart:0U vertexCount:burst.count];
                });
            };
            return present(port.width > 0 && port.height > 0 ? pass.projection() : std::nullopt, values::Rhino_error::invalid).and_then([&](const ON_Xform& projection) {
                return projected(projection, world).transform(encode).value_or(all<values::Rhino_error>());
            });
        });
    };
    return progress.and_then([](float elapsed) static { return elapsed >= 0.0F && elapsed < 1.0F ? std::optional{elapsed} : std::nullopt; }).transform(scatter).value_or(all<values::Rhino_error>());
}

}

// --- [PICTURES]

auto sheet_of(const rhino_picture& picture) -> ON_Xform {
    const ON_Plane camera = *values::plane_of(picture.camera);
    const auto at = [&](double across, double up) { return camera.PointAt(across, up, -picture.depth); };
    const ON_3dPoint corner = at(picture.across.t0, picture.up.t1);
    return ON_Xform{corner, at(picture.across.t1, picture.up.t1) - corner, at(picture.across.t0, picture.up.t0) - corner, camera.zaxis};
}

auto ask_picture(const Reader& reader, std::uint32_t primitive, const List& live, CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, const ON_BoundingBox& area)
    -> std::optional<rhino_picture_frame> {
    const rhino_picture_request request{
        .frame = &pass.frame.get(),
        .pass = &pass.metadata.get(),
        .pipeline = &pipeline,
        .area = std::bit_cast<rhino_bounding_box>(area),
        .definition = reader.list().defined,
        .primitive = primitive,
        .reserved = 0U
    };
    rhino_picture_frame frame{};
    return live.registration.ask(&rhino_display_callbacks::picture, &request, &frame) && frame.texture != nullptr ? std::optional{frame} : std::nullopt;
}

auto leave_out_picture(const Reader& reader, std::uint32_t primitive, const List& live, CRhinoDisplayPipeline& pipeline) -> void {
    const rhino_picture_request request{
        .frame = nullptr,
        .pass = nullptr,
        .pipeline = &pipeline,
        .area = std::bit_cast<rhino_bounding_box>(ON_BoundingBox::EmptyBoundingBox),
        .definition = reader.list().defined,
        .primitive = primitive,
        .reserved = 0U
    };
    rhino_picture_frame unread{};
    live.registration.notify(&rhino_display_callbacks::picture, &request, &unread);
}

namespace {

auto area_of(const rhino_picture& picture, const ON_Xform& screen, const ON_BoundingBox& port) -> std::optional<ON_BoundingBox> {
    const auto projected = [&] {
        const auto include = [placed = screen * sheet_of(picture)](const std::optional<ON_BoundingBox>& box, const ON_3dPoint& corner) {
            return box.and_then(
                [&](const ON_BoundingBox& held) { return screen_point(placed, corner).transform([&](const ON_2dPoint& at) { return united(held, ON_BoundingBox{ON_3dPoint{at}, ON_3dPoint{at}}); }); });
        };
        const std::array corners{ON_3dPoint{0.0, 0.0, 0.0}, ON_3dPoint{1.0, 0.0, 0.0}, ON_3dPoint{1.0, 1.0, 0.0}, ON_3dPoint{0.0, 1.0, 0.0}};
        return std::ranges::fold_left(corners, std::optional{ON_BoundingBox::EmptyBoundingBox}, include);
    };
    const auto fitted = [&] {
        const ON_3dVector room = port.Diagonal();
        const double scale = std::min(room.x / picture.width, room.y / picture.height);
        const ON_3dVector half{0.5 * scale * picture.width, 0.5 * scale * picture.height, 0.0};
        return ON_BoundingBox{port.Center() - half, port.Center() + half};
    };
    switch (picture.projection) {
    case rhino_picture_projection_matched:
        return projected();
    case rhino_picture_projection_screen:
        return fitted();
    case rhino_picture_projection_standing:
    case rhino_picture_projection_worn:
        return port;
    }
    __builtin_verbose_trap("drawing", "projection outside rhino_picture_projection");
}

auto source_of(const rhino_picture& picture, const ON_Xform& screen, const ON_BoundingBox& area) -> ON_Xform {
    const auto within = [&area] {
        const ON_3dVector size = area.Diagonal();
        return ON_Xform::DiagonalTransformation(1.0 / size.x, 1.0 / size.y, 1.0) * ON_Xform::TranslationTransformation(-area.m_min.x, -area.m_min.y, 0.0);
    };
    const auto across_sheet = [&] {
        const ON_Xform sheet = screen * sheet_of(picture);
        const auto& [across, down, depth, w] = sheet.m_xform;
        return ON_Xform{across[0], across[1], 0.0, across[3], down[0], down[1], 0.0, down[3], 0.0, 0.0, 1.0, 0.0, w[0], w[1], 0.0, w[3]}.Inverse();
    };
    return lies_flat(picture) ? within() : across_sheet();
}

auto is_among(MTLPixelFormat format, std::same_as<MTLPixelFormat> auto... formats) -> bool { return ((format == formats) || ...); }

auto color_of(const rhino_picture_frame& frame, MTLPixelFormat source, MTLPixelFormat target) -> imaging_present_color {
    const auto encoding = [](MTLPixelFormat format, shading_color_primaries primaries, bool linear) static {
        const bool decoded = linear || imaging_pixel_format_layout(format, MTLBlitOptionNone).srgb;
        return shading_color_pixel{.encoding = {.primaries = primaries, .transfer = decoded ? shading_color_transfer_linear : shading_color_transfer_srgb}, .alpha = shading_color_alpha_premultiplied};
    };
    const bool wide = frame.primaries == rhino_picture_primaries_display_p3;
    const auto converted = [&] {
        return imaging_present_color{
            .source = encoding(source, wide ? shading_color_primaries_display_p3 : shading_color_primaries_rec709, frame.linear),
            .destination = encoding(target, shading_color_primaries_rec709, false),
            .source_peak = frame.headroom,
            .destination_peak = frame.headroom > 1.0F ? 1.0F : 0.0F,
            .levels = is_among(target, MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm)       ? 255.0F
                      : is_among(target, MTLPixelFormatRGB10A2Unorm, MTLPixelFormatBGR10A2Unorm) ? 1023.0F
                                                                                                 : 0.0F,
            .frame = 0U
        };
    };
    return frame.primaries == rhino_picture_primaries_target ? imaging_present_color{} : converted();
}

auto packed(const ON_Xform& to_clip) -> packed_float4x4 {
    const auto column = [&to_clip](const ON_4dPoint& axis) {
        const simd_float4 at = clipped(to_clip * axis);
        return packed_float4{at.x, at.y, at.z, at.w};
    };
    return {.rows = {column({1.0, 0.0, 0.0, 0.0}), column({0.0, 1.0, 0.0, 0.0}), column({0.0, 0.0, 1.0, 0.0}), column({0.0, 0.0, 0.0, 1.0})}};
}

auto sections_of(const CRhinoDisplayPipeline& pipeline, const ON_Xform& world_to_clip) -> std::vector<simd_float4> {
    const auto turned = [clip_to_world = world_to_clip.Inverse()](const ON_PlaneEquation& plane) {
        const ON_4dPoint held = ON_4dPoint{plane.x, plane.y, plane.z, plane.d} * clip_to_world;
        const double most = held.MaximumCoordinate();
        return simd_float4{static_cast<float>(held.x / most), static_cast<float>(held.y / most), static_cast<float>(-2.0 * held.z / most), static_cast<float>((held.z + held.w) / most)};
    };
    const auto planes = clip_planes(pipeline);
    return planes | std::views::transform(turned) | std::ranges::to<std::vector>();
}

auto lens_of(const rhino_picture& picture, double meters) -> shading_camera_lens {
    const double scale = picture.parallel ? meters : 1.0 / picture.depth;
    const ON_Interval across{picture.across.t0, picture.across.t1};
    const ON_Interval up{picture.up.t0, picture.up.t1};
    return {
        .kind = picture.parallel ? shading_camera_projection_orthographic : shading_camera_projection_rectilinear,
        .width = 1U,
        .height = 1U,
        .center = {static_cast<float>(across.Mid() * scale), static_cast<float>(up.Mid() * scale)},
        .size = {static_cast<float>(across.Length() * scale), static_cast<float>(up.Length() * scale)},
        .factor = 0.0F,
        .sweep = 0.0F,
        .panini = {},
        .distortion = {}
    };
}

auto projected_uniforms(const rhino_picture& picture, double meters, const ON_Xform& model_to_clip, bool worn, const imaging_present_uniforms& presentation) -> imaging_present_projected_uniforms {
    const ON_Plane camera = *values::plane_of(picture.camera);
    const ON_Xform placed = ON_Xform{camera.origin, camera.xaxis, camera.yaxis, camera.zaxis} * ON_Xform::DiagonalTransformation(1.0 / meters);
    return {
        .world_to_clip = packed(model_to_clip * placed),
        .camera = {.view_to_world = {.rows = {{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 1.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {0.0F, 0.0F, 0.0F, 1.0F}}}, .lens = lens_of(picture, meters)},
        .sheet_depth = static_cast<float>(picture.depth * meters),
        .silhouette_threshold = static_cast<float>(picture.largest_jump),
        .columns = worn ? picture.columns : 1U,
        .rows = worn ? picture.rows : 1U,
        .worn = worn ? 1U : 0U,
        .presentation = presentation
    };
}

auto draw_picture(const Draw_pass& target, const Reader& reader, const rhino_picture& picture, std::uint32_t primitive, const Resolved_style& style) -> std::expected<void, values::Rhino_error> {
    CRhinoDisplayPipeline& pipeline = target.pipeline;
    const View& view = target.view;
    const List& live = *target.live;
    const ON_Xform model = pipeline.ModelTransform();
    const ON_Xform screen = view.device * model;
    const ON_BoundingBox port = room_of(view);
    const bool flat = lies_flat(picture);
    const auto snapped = [snaps = flat && picture.snaps_to_pixels](double at, double pixels = 1.0) { return snaps ? std::nearbyint(at * pixels) / pixels : at; };
    const auto aligned = [&](const ON_BoundingBox& box) {
        return ON_BoundingBox{ON_3dPoint{snapped(box.m_min.x), snapped(box.m_min.y), 0.0}, ON_3dPoint{snapped(box.m_max.x), snapped(box.m_max.y), 0.0}};
    };
    const ON_BoundingBox area = area_of(picture, screen, port).transform(aligned).value_or(ON_BoundingBox::EmptyBoundingBox);
    const ON_3dVector size = area.Diagonal();
    const ON_Interval across{snapped(picture.crop_across.t0, size.x), snapped(picture.crop_across.t1, size.x)};
    const ON_Interval down{snapped(picture.crop_down.t0, size.y), snapped(picture.crop_down.t1, size.y)};
    const auto cropped = [&] {
        const auto at = [&](int end) { return area.m_min + ON_3dVector{across[end] * size.x, down[end] * size.y, 0.0}; };
        return ON_BoundingBox{at(0), at(1)};
    };
    std::optional<ON_Xform>& pictured = reader.cache(primitive).pictured;
    pictured.reset();
    const auto encode = [&](Shaders& shaders, const viewport::Pass& pass, const rhino_picture_frame& given) {
        const id<MTLTexture> texture = (__bridge id<MTLTexture>)given.texture;
        const id<MTLTexture> depth = picture.projection == rhino_picture_projection_worn ? (__bridge id<MTLTexture>)given.depth : nil;
        const bool unfiltered = !pass.encoder.device.supports32BitFloatFiltering && is_among(texture.pixelFormat, MTLPixelFormatR32Float, MTLPixelFormatRG32Float, MTLPixelFormatRGBA32Float);
        const float share = picture.projection == rhino_picture_projection_worn && depth == nil ? picture.fallback_opacity : 1.0F;
        const auto submit = [&](const auto& placed, NSUInteger slot, NSUInteger count, const imaging_present_uniforms& uniforms, std::span<const simd_float4> sections) {
            return shaders.pipelines()
                .bind(pass, shaders.picture(flat, !sections.empty()), {.shown = target.shown})
                .and_then([&] { return viewport::bind_bytes(pass.encoder, std::as_bytes(std::span{&placed, 1UZ}), MTLRenderStageVertex, slot); })
                .and_then([&] { return viewport::bind_bytes(pass.encoder, std::as_bytes(std::span{&uniforms, 1UZ}), MTLRenderStageFragment, 0U); })
                .and_then([&] { return sections.empty() ? all<values::Rhino_error>() : viewport::bind_bytes(pass.encoder, std::as_bytes(sections), MTLRenderStageFragment, 1U); })
                .transform([&] {
                    [pass.encoder setVertexTexture:depth != nil ? depth : texture atIndex:0U];
                    [pass.encoder setFragmentTexture:texture atIndex:0U];
                    [pass.encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0U vertexCount:count];
                    pictured = depth == nil ? std::optional{source_of(picture, screen, area)} : std::nullopt;
                });
        };
        const auto uniforms_with = [&](std::span<const simd_float4> sections) {
            return imaging_present_uniforms{
                .opacity = static_cast<float>(style.opacity) * picture.opacity * share,
                .flipped = 0U,
                .software_linear = unfiltered ? 1U : 0U,
                .sections = static_cast<std::uint32_t>(sections.size()),
                .half_plane =
                    {.start = {static_cast<float>(picture.edge_from.x), static_cast<float>(picture.edge_from.y)},
                        .end = {static_cast<float>(picture.edge_to.x), static_cast<float>(picture.edge_to.y)}},
                .clip = {static_cast<float>(across[0]), static_cast<float>(down[0]), static_cast<float>(across[1]), static_cast<float>(down[1])},
                .color = color_of(given, texture.pixelFormat, pass.format.colors[0])
            };
        };
        const auto lay = [&] {
            const simd_float2 first = clipped(view, ON_2dPoint{area.m_min});
            const simd_float2 last = clipped(view, ON_2dPoint{area.m_max});
            return submit(simd_float4{first.x, first.y, last.x, last.y}, 1U, 6U, uniforms_with({}), {});
        };
        const auto stand = [&](const ON_Xform& world_to_clip) {
            const auto sections = sections_of(pipeline, world_to_clip);
            const double meters = ON::UnitScale(reader.evaluation().refreshed->lettering.formatting.units, ON::LengthUnitSystem::Meters);
            const auto placed = projected_uniforms(picture, meters, world_to_clip * model, depth != nil, uniforms_with(sections));
            return submit(placed, 0U, NSUInteger{6U} * placed.columns * placed.rows, placed.presentation, sections);
        };
        return flat ? lay() : present(pass.projection(), values::Rhino_error::invalid).and_then(stand);
    };
    const auto shade = [&](Shaders& shaders, const viewport::Pass& pass) {
        return ask_picture(reader, primitive, live, pipeline, pass, area)
            .transform([&](const rhino_picture_frame& given) { return encode(shaders, pass, given); })
            .value_or(all<values::Rhino_error>());
    };
    const auto leave_out = [&] {
        leave_out_picture(reader, primitive, live, pipeline);
        return all<values::Rhino_error>();
    };
    const bool seen = picture.opacity > 0.0F && area.IsValid() && size.x > 0.0 && size.y > 0.0 && across.IsIncreasing() && down.IsIncreasing() && !port.IsDisjoint(flat ? cropped() : port);
    return seen ? draw_shaded(target, shade) : leave_out();
}

}

auto draw(const Draw_pass& target, const Reader& reader, std::uint32_t primitive, std::uint32_t copy, const Resolved_style& style) -> std::expected<void, values::Rhino_error> {
    CRhinoDisplayPipeline& pipeline = target.pipeline;
    const View& view = target.view;
    Primitive_cache& built = reader.cache(primitive);
    return reader.rows().primitives[primitive].shape.visit(Overloaded{
        [&](const rhino_geometry_primitive& geometry) {
            draw_geometry(target, reader, geometry, primitive, style);
            return all<values::Rhino_error>();
        },
        [&](const rhino_label&) {
            const auto siblings = reader.rows().facts[reader.part()].primitives_on(copy);
            const bool backed = std::ranges::any_of(siblings, [&](std::uint32_t sibling) { return fills(reader.cache(sibling), style); });
            std::ranges::for_each(reader.accepted(primitive, Claim::label, copy), [&](const Candidate& candidate) {
                Run& run = *built.text->run;
                const ON_BoundingBox& box = candidate.anchor.box;
                const auto led = candidate.origin.and_then(
                    [&](const ON_2dPoint& origin) { return box.MinimumDistanceTo(ON_3dPoint{origin}) > style.row.get().gap * style.dpi ? painted(style.ink, 0.55 * style.opacity) : std::nullopt; });
                std::ranges::for_each(led, [&](const ON_Color& color) {
                    const ON_2fPoint from{*candidate.origin};
                    const ON_2fPoint to{ON_2dPoint{box.ClosestPoint(ON_3dPoint{*candidate.origin})}};
                    pipeline.Draw2dLine(from.x, from.y, to.x, to.y, color, static_cast<float>(style.dpi), RhinoDashStyle::Solid, false);
                });
                backed ? write(pipeline, run, candidate.anchor, style) : label(pipeline, run, candidate.anchor, style, reader.list().interaction.focused == reader.part(), reader.rows());
            });
            return all<values::Rhino_error>();
        },
        [&](const rhino_field& field) { return draw_field(target, reader, field, style); },
        [&](const rhino_burst& burst) { return draw_burst(target, reader, burst, built.anchor, style); },
        [&](const rhino_inset& inset) {
            return reader.accepted(primitive, Claim::inset, copy).transform([&](const Candidate& held) { return draw_inset(target, reader, inset, held, style); }).value_or(all<values::Rhino_error>());
        },
        [&](const rhino_image& image) {
            blit(reader.rows(), image, pipeline, rectangle_of(built.image_box(view.device * pipeline.ModelTransform(), style.dpi)), style);
            return all<values::Rhino_error>();
        },
        [&](const rhino_uuid& item) {
            std::ranges::for_each(object_of(document_of(view), item), [&](const CRhinoObject& object) {
                const ON_Xform placed = pipeline.ModelTransform();
                pipeline.DrawObject(&object, &placed, painted(style.stroke, style.opacity).value_or(ON_Color::UnsetColor));
            });
            return all<values::Rhino_error>();
        },
        [&](const rhino_picture& picture) { return target.live ? draw_picture(target, reader, picture, primitive, style) : all<values::Rhino_error>(); },
        [](const rhino_place&) static -> std::expected<void, values::Rhino_error> { __builtin_verbose_trap("drawing", "points draw in batches"); },
        [&](const rhino_path& path) {
            const auto panel = panel_box_of(path, built, style, view.device * pipeline.ModelTransform());
            panel ? draw_panel(pipeline, rectangle_of(*panel), style, reader.rows()) : draw_cache(target, reader, primitive, style);
            return all<values::Rhino_error>();
        },
        [&](const One_of<rhino_sector, rhino_ruler, rhino_shape> auto&) {
            draw_cache(target, reader, primitive, style);
            return all<values::Rhino_error>();
        }
    });
}

auto draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> points, const Resolved_style& style) -> void {
    const ON_Color clear{0, 0, 0, 255};
    const auto paint = [&](const Layer& layer) {
        const auto draw_points = [&](ERhinoPointStyle shape) {
            pipeline.DrawPoints(static_cast<int>(points.size()),
                points.data(),
                shape,
                layer.stroke.value_or(clear),
                layer.accent.value_or(clear),
                pixel_length(style, style.extent) + layer.spread,
                pixel_length(style, style.width) + layer.spread,
                std::max(pixel_length(style, style.inner) - layer.spread, 0.0F),
                style.row.get().point_rotation,
                true,
                false);
        };
        std::ranges::for_each(point_style(style, layer.stroke || layer.accent), draw_points);
    };
    draw_layers(pipeline, halo_of(style), {.spread = 0.0F, .stroke = painted(style.stroke, style.opacity), .accent = painted(style.fill, style.opacity)}, paint);
}

}
