#include "rhino/interactive/scene/primitive_builds.hpp"

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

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
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/projections.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::scene {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto nurbs_of(const ON_Curve& curve) -> std::optional<ON_NurbsCurve> {
    ON_NurbsCurve converted;
    return curve.GetNurbForm(converted) != 0 ? std::optional{std::move(converted)} : std::nullopt;
}

auto stroke_of(std::unique_ptr<ON_Curve> curve, decltype(Stroke::heads) heads = {}, bool inked = false) -> std::optional<Stroke> {
    return values::borrowed(curve.get()).transform([&](const ON_Curve& source) {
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

// --- [SERVICES] ------------------------------------------------------------------------

class Recorder final : public IRhWidgetDrawCache {
public:
    // --- [ATTRIBUTES]

    auto DrawAttr() const -> CRhWidgetDrawAttr override { return attribute_; }

    auto SetDrawAttr(const CRhWidgetDrawAttr& attribute) -> CRhWidgetDrawAttr override { return std::exchange(attribute_, attribute); }

    auto SetPattern(UINT pattern) -> UINT override { return std::exchange(attribute_.m_pattern, pattern); }

    auto SetColor(COLORREF color) -> COLORREF override { return std::exchange(attribute_.m_col, color); }

    auto UseAxisColors() const -> bool override { return false; }

    auto SetUseAxisColors(bool) -> bool override { return false; }

private:
    CRhWidgetDrawAttr attribute_ = [] {
        CRhWidgetDrawAttr seeded;
        seeded.m_col = ON_Color::UnsetColor;
        return seeded;
    }();

public:
    // --- [CURVES]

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

private:
    auto add(std::unique_ptr<ON_Curve> curve, ON_Arrowhead::arrow_type head = ON_Arrowhead::arrow_type::None) -> void {
        strokes_.append_range(stroke_of(std::move(curve), {ON_Arrowhead::arrow_type::None, head}, !ON_Color{attribute_.m_col}.IsUnset()) | std::views::as_rvalue);
    }

    std::vector<Stroke> strokes_;

public:
    // --- [IGNORED]

    auto SetInterestObject(const UUID&) -> void override {}

    auto SnapTo(const CRhinoSnapContext&, CRhinoSnapEvent&, const ON_Xform&) const -> bool override { return false; }

    auto AddObject(CRhWidgetGeometryCustomObjectRef&, const UUID&) -> void override {}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VALUES]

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

// --- [CURVES]

auto curve_through(const std::ranges::sized_range auto& source, int degree, rhino_path_flags flags) -> std::unique_ptr<ON_Curve> {
    const bool closed = magic_enum::enum_flags_test(flags, rhino_path_flags_closed);
    ON_3dPointArray points;
    const int count = values::assign_range(points, source) ? points.Count() : 0;
    const int distinct = closed && count > 1 && points[0] == points[count - 1] ? count - 1 : count;
    const auto linear = [&] -> std::unique_ptr<ON_Curve> {
        const auto finish = [&] {
            points.Append(points[0]);
            return std::make_unique<ON_PolylineCurve>(points);
        };
        return !closed || points[0] == points[count - 1] ? std::make_unique<ON_PolylineCurve>(points) : points.Reserve(static_cast<std::size_t>(count) + 1U) == nullptr ? nullptr : finish();
    };
    const auto nonlinear = [&] -> std::unique_ptr<ON_Curve> {
        const int usable_degree = std::min(degree, closed ? distinct : count - 1);
        const auto control = [&] -> std::unique_ptr<ON_Curve> {
            auto curve = std::make_unique<ON_NurbsCurve>();
            const bool made =
                closed ? curve->CreatePeriodicUniformNurbs(3, usable_degree + 1, distinct, points.Array()) : curve->CreateClampedUniformNurbs(3, usable_degree + 1, count, points.Array());
            return made ? std::unique_ptr<ON_Curve>{std::move(curve)} : nullptr;
        };
        const int interpolated_degree = closed && usable_degree > 3 && usable_degree % 2 == 0 ? usable_degree - 1 : usable_degree;
        return magic_enum::enum_flags_test(flags, rhino_path_flags_interpolated) ? std::unique_ptr<ON_Curve>{RhinoInterpCurve(interpolated_degree, points, nullptr, nullptr, closed ? 3 : 0)}
                                                                                 : control();
    };
    return distinct < 2 ? nullptr : degree <= 1 || (closed && distinct < 3) ? linear() : nonlinear();
}

auto heads_of(rhino_arrow_type start, rhino_arrow_type end) -> decltype(Stroke::heads) {
    return {ON_Arrowhead::ArrowTypeFromUnsigned(static_cast<unsigned int>(start)), ON_Arrowhead::ArrowTypeFromUnsigned(static_cast<unsigned int>(end))};
}

// --- [FILLS]

auto gradient_of(const Reader& reader, rhino_range fill) -> std::optional<Primitive_cache::Gradient> {
    const std::span<const rhino_gradient> stated = slice(reader.rows().gradients, fill);
    const auto decoded = [&reader](const rhino_gradient& gradient) {
        auto stops = values::simple_array_of(slice(reader.rows().stops, gradient.stops),
            [&reader](const rhino_stop& stop) { return ON_ColorStop{color_at(reader, stop.color_components, stop.color), evaluate(reader, stop.position)}; });
        const auto sorted = [&] {
            std::ranges::stable_sort(std::span{*stops}, {}, &ON_ColorStop::m_position);
            return Primitive_cache::Gradient{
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

auto gradient_of(const ON_Hatch& hatch) -> std::optional<Primitive_cache::Gradient> {
    Primitive_cache::Gradient gradient{.type = hatch.GetGradientType(), .stops = {}, .from = ON_3dPoint::UnsetPoint, .to = ON_3dPoint::UnsetPoint, .repeat = hatch.GetGradientRepeat()};
    const auto read = [&] {
        hatch.GetGradientColors(gradient.stops);
        hatch.GetGradientEndPoints(gradient.from, gradient.to);
        const bool ordered = std::ranges::all_of(gradient.stops, ON_IsValid, &ON_ColorStop::m_position) && std::ranges::is_sorted(gradient.stops, {}, &ON_ColorStop::m_position);
        return ordered && gradient.stops.Count() > 0 ? std::optional{std::move(gradient)} : std::nullopt;
    };
    return gradient.type == ON_GradientType::Linear || gradient.type == ON_GradientType::Radial ? read() : std::nullopt;
}

auto fill_of(const ON_Plane& plane, std::span<const Stroke> loops) -> decltype(Primitive_cache::fill) {
    ON_SimpleArray<const ON_Curve*> curves;
    decltype(Primitive_cache::fill) hatch = std::make_unique<ON_Hatch>();
    hatch->SetPlane(plane);
    return values::assign_range(curves, loops | std::views::transform(&Stroke::curve), &decltype(Stroke::curve)::get) && hatch->ReplaceLoops(curves) ? std::move(hatch) : nullptr;
}

// --- [SHAPES]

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
        __builtin_verbose_trap("scene", "shape outside rhino_shape_kind");
    }

private:
    std::reference_wrapper<const rhino_shape> shape_;
};

// --- [BUILDS]

auto outlined(std::optional<Stroke> stroke) -> Primitive_cache {
    ON_Plane plane;
    const bool planar = stroke && stroke->curve->IsClosed() && stroke->curve->IsPlanar(&plane);
    std::vector<Stroke> strokes = gathered(std::move(stroke));
    auto fill = planar ? fill_of(plane, strokes) : nullptr;
    return {.strokes = std::move(strokes), .fill = std::move(fill)};
}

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
        const auto edge = values::borrowed(cursor++);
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
    return reader.rows().geometries[geometry.geometry].visit(values::Overloaded{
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
        [](const values::One_of<std::shared_ptr<const ON_PointCloud>, std::shared_ptr<const ON_TextDot>, std::shared_ptr<const ON_Light>, std::shared_ptr<const ON_NurbsCage>> auto&) static {
            return Primitive_cache{};
        }
    });
}

auto build_sector(const Reader& reader, const rhino_sector& sector) -> Primitive_cache {
    const auto [inner, outer] = std::ranges::minmax({evaluate(reader, sector.inner), evaluate(reader, sector.outer)});
    const double from = evaluate(reader, sector.from);
    const double to = evaluate(reader, sector.to);
    const ON_Plane plane = frame_at(reader, sector.plane, sector.origin);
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
    auto curve = path.places.count > 0U ? curve_through(places_of(reader, path.places), path.degree, path.flags) : curve_through(samples_of(reader, path), path.degree, path.flags);
    return outlined(stroke_of(std::move(curve), heads_of(path.start_arrow, path.end_arrow)));
}

auto cache_of(const Reader& reader, const Primitive& row) -> Primitive_cache {
    return row.shape.visit(values::Overloaded{
        [&](const rhino_geometry_primitive& geometry) { return build_geometry(reader, geometry); },
        [&](const rhino_sector& sector) { return build_sector(reader, sector); },
        [&](const rhino_path& path) { return build_path(reader, path); },
        [&reader](const rhino_ruler& ruler) {
            const auto track = track_of(reader, ruler.rail);
            return Primitive_cache{.strokes = gathered(stroke_of(track ? ruler_curve_of(reader, ruler, *track) : nullptr))};
        },
        [](const rhino_shape& shape) static {
            Recorder recorder;
            return Shape_source{shape}.AddToDrawCache(recorder, std::bit_cast<ON_Xform>(shape.unit), ON_nil_uuid) ? Primitive_cache{.strokes = std::move(recorder).take()} : Primitive_cache{};
        },
        [&](const rhino_place& point) { return Primitive_cache{.anchor = place_of(reader, point)}; },
        [&](const values::One_of<rhino_label, rhino_burst> auto& anchored) { return Primitive_cache{.anchor = place_of(reader, anchored.at)}; },
        [&](const rhino_image& image) { return Primitive_cache{.anchor = place_of(reader, image.at), .image_half = 0.5 * ON_2dVector{evaluate(reader, image.width), evaluate(reader, image.height)}}; },
        [&](const rhino_inset& inset) { return Primitive_cache{.anchor = inset_anchor(reader, inset)}; },
        [](const values::One_of<rhino_uuid, rhino_field, Aperture_marker> auto&) static { return Primitive_cache{}; }
    });
}

auto extent_of(const Reader& reader, std::uint32_t primitive, const Primitive_cache& built) -> ON_BoundingBox {
    const auto stated =
        as<rhino_geometry_primitive>(reader.rows().primitives[primitive])
            .transform([&reader](const rhino_geometry_primitive& geometry) { return reader.rows().geometries[geometry.geometry].visit([](const auto& held) static { return held->BoundingBox(); }); })
            .value_or(built.anchor.IsValid() ? ON_BoundingBox{built.anchor, built.anchor} : ON_BoundingBox::EmptyBoundingBox);
    const auto filled = values::borrowed(built.fill.get()).transform([](const ON_Hatch& hatch) static { return hatch.BoundingBox(); });
    return std::ranges::fold_left(built.strokes | std::views::transform(&Stroke::bounds), united(stated, filled.value_or(ON_BoundingBox::EmptyBoundingBox)), united);
}

}

// --- [PRIMITIVES]

auto ramp_of(const Primitive_cache& built [[clang::lifetimebound]], const Look& look) -> std::optional<const Primitive_cache::Gradient&> {
    const auto shown = [&](const Primitive_cache::Gradient& ramp) {
        const bool radial = ramp.type == ON_GradientType::Radial;
        const bool supported = radial || ramp.type == ON_GradientType::Linear;
        const bool spatial = ramp.from.IsValid() && ramp.to.IsValid() && ON_IsValidPositiveNumber(ramp.from.DistanceTo(ramp.to));
        const bool usable = ramp.stops.Count() == 1 || spatial || (!built.fill && !radial);
        const auto visible_stop = [&](const ON_ColorStop& stop) { return painted(stop.m_color, look.opacity).has_value(); };
        return supported && usable && std::isfinite(static_cast<float>(ramp.repeat)) && std::ranges::any_of(ramp.stops, visible_stop);
    };
    return built.gradient && shown(*built.gradient) ? std::optional<const Primitive_cache::Gradient&>{*built.gradient} : std::nullopt;
}

auto panel_box_of(const rhino_path& path, const Primitive_cache& built, const Look& look, const ON_Xform& device) -> std::optional<ON_BoundingBox> {
    ON_BoundingBox box = built.bounds;
    const bool screen = magic_enum::enum_flags_test(path.flags, rhino_path_flags_screen_rectangle) && !ramp_of(built, look);
    return screen && box.Transform(device) ? valid(box) : std::nullopt;
}

auto fills(const Primitive_cache& built, const Look& look) -> bool { return built.fill && (painted(look.fill, look.opacity) || ramp_of(built, look)); }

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

auto Stroke::lines(ON_Interval span) -> std::span<const ON_Line> {
    const auto rebuild = [&] -> std::span<const ON_Line> {
        const auto chords = [&] {
            return polyline_of(*curve, span)
                .transform([](const ON_PolylineCurve& polyline) static {
                    return std::views::indices(polyline.m_pline.SegmentCount())
                           | std::views::transform([&polyline](int chord) { return polyline.m_pline.Segment(chord); })
                           | std::views::filter(&ON_Line::IsValid)
                           | std::ranges::to<std::vector>();
                })
                .value_or(std::vector<ON_Line>{});
        };
        segments = curve->IsLinear() ? std::vector{ON_Line{curve->PointAt(span.Min()), curve->PointAt(span.Max())}} : chords();
        segmented = span;
        cache.Reset();
        return segments;
    };
    return segmented == span ? std::span<const ON_Line>{segments} : rebuild();
}

auto object_of(std::optional<const CRhinoDoc&> document, const rhino_uuid& id) -> std::optional<const CRhinoObject&> {
    return document.and_then([&id](const CRhinoDoc& found) { return values::borrowed(CRhinoObject::FromId(found.RuntimeSerialNumber(), std::bit_cast<ON_UUID>(id))); });
}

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
    __builtin_verbose_trap("scene", "shape outside rhino_shape_kind");
}

auto Primitive_cache::image_box(const ON_Xform& screen, double dpi) const -> ON_BoundingBox {
    return image_half
        .and_then([&](const ON_2dVector& extent) {
            const ON_2dVector half = dpi * extent;
            return screen_point(screen, anchor).transform([&](const ON_2dPoint& center) { return ON_BoundingBox{center - half, center + half}; });
        })
        .value_or(ON_BoundingBox::EmptyBoundingBox);
}

auto curve_of(const Reader& reader, const rhino_rail& rail) -> std::shared_ptr<const ON_Curve> {
    return rail.places.count != 0U ? std::shared_ptr<const ON_Curve>{curve_through(places_of(reader, rail.places), rail.degree, rail.path_flags)}
                                   : reader.rows().geometries[rail.geometry].visit<std::shared_ptr<const ON_Curve>>(
                                         values::Overloaded{[](const std::shared_ptr<const ON_Curve>& curve) static { return curve; }, [](const auto&) static { return nullptr; }});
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
    return values::borrowed(solid.form.get()).and_then([&](const ON_Brep& source [[clang::lifetimebound]]) -> std::optional<const ON_Brep&> {
        return solid.rendered || std::ranges::any_of(source.m_F, needs_render_mesh) ? meshed(source) : source;
    });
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

}
